// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Why a transfer with a remote file system (SFTP) stopped, and what it had done by then.
public struct RemoteTransferFailure: Error, Sendable {
    public enum Reason: Sendable, Equatable {
        case cancelled, conflict, limitExceeded, unsupported
        /// Everything else was done; these links were left out (never followed into folders).
        case skippedLinks
        case failed
    }
    public let reason: Reason
    /// The underlying error (the server's), for the message.
    public let underlying: (any Error)?
    /// The items published at the top level before it stopped.
    public let completed: [URL]
    /// Names of the links left out, relative to what was copied.
    public let skipped: [String]
    public let completedItems: Int
    public init(_ reason: Reason, underlying: (any Error)? = nil, completed: [URL] = [], skipped: [String] = [], completedItems: Int = 0) {
        self.reason = reason; self.underlying = underlying; self.completed = completed; self.skipped = skipped
        self.completedItems = completedItems
    }
    /// The former ZIP could not be put back in its place: where it is.
    public var recovery: LocalTransferFailure? {
        (underlying as? LocalTransferFailure).flatMap { $0.recoveryLocations.isEmpty ? nil : $0 }
    }
}

/// Copies between this Mac and a remote file system, moves within one connection, makes folders,
/// renames and deletes, through the connection's session. Folders are made before their files and
/// merged when they exist; conflicts are asked of `resolveConflict` as for the clouds. Links are
/// never followed into folders: a local link is left out, a remote link to a file is copied as the
/// file, a remote link to a folder is left out. Dates of files and folders are kept.
///
/// The inside of a ZIP of this Mac (`ArchiveLocation`) takes part as a server does. Its changes are
/// written together when the operation ends; one that fails or is stopped changes nothing in it.
public struct RemoteTransferService: Sendable {
    public typealias SessionFactory = @Sendable (UUID) async throws -> RemoteSessions.Session
    private let session: SessionFactory
    static let itemLimit = 100_000, depthLimit = 64

    public init(session: @escaping SessionFactory) { self.session = session }
    private var journal: ArchiveJournal?
    private var remainder: TransferRemainder?
    private var stamps: ArchiveStamps?
    /// The same transfers, refusing a ZIP that is no longer as `stamps` knows it.
    func checking(_ stamps: ArchiveStamps) -> RemoteTransferService { var copy = self; copy.stamps = stamps; return copy }
    /// The same transfers, noting in `remainder` what was skipped or left out.
    func leaving(_ remainder: TransferRemainder) -> RemoteTransferService { var copy = self; copy.remainder = remainder; return copy }
    /// The same transfers, noting in `journal` the ZIPs they write, for Undo.
    public func recording(_ journal: ArchiveJournal) -> RemoteTransferService { var copy = self; copy.journal = journal; return copy }

    // MARK: Plan

    struct Node: Sendable {
        var name: String
        var isDirectory: Bool
        var isLink = false
        var size: Int64 = 0
        var modified: Date?
        var local: URL?
        var remotePath: String?
        var children: [Node] = []
        var items: Int { 1 + children.reduce(0) { $0 + $1.items } }
        var bytes: Int64 { (isDirectory ? 0 : size) + children.reduce(0) { $0 + $1.bytes } }
    }

    final class Context: @unchecked Sendable {
        let resolver: @Sendable (StorageConflict) async -> StorageConflictChoice
        let progress: (@Sendable (StorageTransferProgress) -> Void)?
        let totalItems: Int, totalBytes: Int64
        var remainder: TransferRemainder?
        private let lock = NSLock()
        private var items = 0, bytes: Int64 = 0, skipped: [String] = []
        init(resolver: @escaping @Sendable (StorageConflict) async -> StorageConflictChoice,
             progress: (@Sendable (StorageTransferProgress) -> Void)?, totalItems: Int, totalBytes: Int64) {
            self.resolver = resolver; self.progress = progress; self.totalItems = totalItems; self.totalBytes = totalBytes
        }
        var completedItems: Int { lock.withLock { items } }
        var skippedNames: [String] { lock.withLock { skipped } }
        func skip(_ name: String) { remainder?.leave(name); lock.withLock { skipped.append(name) } }
        func report(source: URL?, destination: URL?, extraBytes: Int64 = 0, finishedItem: Bool, fileBytes: Int64 = 0) {
            let snapshot: (Int, Int64) = lock.withLock {
                if finishedItem { items += 1; bytes += fileBytes }
                return (items, bytes + extraBytes)
            }
            progress?(StorageTransferProgress(completedItems: snapshot.0, totalItems: totalItems, currentSource: source,
                                              currentDestination: destination, bytesCompleted: snapshot.1, totalBytes: totalBytes))
        }
    }

    static func checkedName(_ name: String) throws -> String {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            throw RemoteTransferFailure(.unsupported)
        }
        return name
    }

    static func localNode(_ url: URL, depth: Int, count: inout Int) throws -> Node {
        try Task.checkCancellation()
        count += 1
        guard count <= itemLimit, depth <= depthLimit else { throw RemoteTransferFailure(.limitExceeded) }
        var info = Darwin.stat()
        guard lstat(url.path, &info) == 0 else { throw RemoteTransferFailure(.failed, underlying: CocoaError(.fileReadNoSuchFile)) }
        let name = try checkedName(url.lastPathComponent)
        let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            let names = try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
            var node = Node(name: name, isDirectory: true, modified: modified, local: url)
            node.children = try names.map { try localNode(url.appendingPathComponent($0), depth: depth + 1, count: &count) }
            return node
        case S_IFREG:
            return Node(name: name, isDirectory: false, size: Int64(info.st_size), modified: modified, local: url)
        default:
            // A link (or a device, a socket): left out, never followed.
            return Node(name: name, isDirectory: false, isLink: true, local: url)
        }
    }

    static func remoteNode(_ item: RemoteItem, path: String, fileSystem: any RemoteFileSystem, depth: Int, count: inout Int) async throws -> Node {
        try Task.checkCancellation()
        count += 1
        guard count <= itemLimit, depth <= depthLimit else { throw RemoteTransferFailure(.limitExceeded) }
        let name = try checkedName(item.name)
        // A link to a folder is not followed (it could lead back up); a link to a file is the file.
        // In a ZIP no link is followed.
        if item.isSymbolicLink && (item.isDirectory || fileSystem.isArchive) { return Node(name: name, isDirectory: item.isDirectory, isLink: true, remotePath: path) }
        var node = Node(name: name, isDirectory: item.isDirectory, size: item.size ?? 0, modified: item.modified, remotePath: path)
        if item.isDirectory {
            for child in try await fileSystem.list(path).sorted(by: { $0.name < $1.name }) {
                node.children.append(try await remoteNode(child, path: try RemotePath.join(path, child.name),
                                                          fileSystem: fileSystem, depth: depth + 1, count: &count))
            }
        }
        return node
    }

    static func alternative(_ name: String, index: Int, directory: Bool) -> String {
        if !directory, let dot = name.lastIndex(of: "."), dot != name.startIndex {
            return String(name[..<dot]) + " (\(index))" + String(name[dot...])
        }
        return name + " (\(index))"
    }

    /// The ZIPs one operation works on: each opened once, and written once at the end.
    private final class Archives: @unchecked Sendable {
        private let lock = NSLock()
        private var open: [String: ArchiveFileSystem] = [:]
        private let journal: ArchiveJournal?
        private let stamps: ArchiveStamps?
        init(journal: ArchiveJournal?, stamps: ArchiveStamps?) { self.journal = journal; self.stamps = stamps }
        func fileSystem(_ archive: URL) async throws -> ArchiveFileSystem {
            if let known = lock.withLock({ open[archive.path] }) { return known }
            let opened = try await ArchiveFileSystem(archive: archive, journal: journal)
            try stamps?.check(archive, opened.read)
            lock.withLock { open[archive.path] = opened }
            return opened
        }
        func commit(progress: RemoteProgress? = nil) async throws {
            for (path, fileSystem) in lock.withLock({ open }) {
                let archive = URL(fileURLWithPath: path)
                if try await fileSystem.commit(progress: progress), let now = ArchiveChange.stamp(archive) { stamps?.wrote(archive, now) }
            }
        }
    }

    /// A location: whose file system it is on, and its path there.
    private struct Place: Sendable {
        /// The connection, or the ZIP.
        let id: String
        let fileSystem: any RemoteFileSystem
        let path: String
        let locate: @Sendable (_ path: String, _ isDirectory: Bool) -> URL?
    }
    private func place(_ url: URL, _ archives: Archives) async throws -> Place {
        if let inside = ArchiveLocation.parse(url) {
            return Place(id: inside.archive.path, fileSystem: try await archives.fileSystem(inside.archive),
                         path: try SFTPPaths.absolute(key: inside.key, root: "/")) { path, isDirectory in
                SFTPPaths.key(absolute: path, root: "/", isDirectory: isDirectory).map { ArchiveLocation(archive: inside.archive, key: $0).url }
            }
        }
        guard let location = RemoteLocation.parse(url) else { throw RemoteTransferFailure(.unsupported) }
        let session = try await session(location.connectionID)
        return Place(id: location.connectionID.uuidString, fileSystem: session.fileSystem,
                     path: try SFTPPaths.absolute(key: location.key, root: session.root)) { path, isDirectory in
            SFTPPaths.key(absolute: path, root: session.root, isDirectory: isDirectory)
                .map { RemoteLocation.url(connectionID: location.connectionID, key: $0) }
        }
    }

    private static func wrap(_ error: Error, context: Context?, completed: [URL]) -> RemoteTransferFailure {
        if let failure = error as? RemoteTransferFailure {
            return RemoteTransferFailure(failure.reason, underlying: failure.underlying, completed: completed,
                                         skipped: context?.skippedNames ?? [], completedItems: context?.completedItems ?? 0)
        }
        let cancelled = error is CancellationError || Task.isCancelled || String(describing: error) == "cancelled"
            || (error as? ArchiveFailure)?.reason == .cancelled
        return RemoteTransferFailure(cancelled ? .cancelled : .failed, underlying: error, completed: completed,
                                     skipped: context?.skippedNames ?? [], completedItems: context?.completedItems ?? 0)
    }

    // MARK: Copy

    /// From this Mac to a remote folder, or from a remote file system to a folder of this Mac; into
    /// a ZIP, from a ZIP too (the same one included).
    public func copy(_ sources: [URL], to destination: URL,
                     resolveConflict: @escaping @Sendable (StorageConflict) async -> StorageConflictChoice,
                     progress: (@Sendable (StorageTransferProgress) -> Void)? = nil) async throws -> [URL] {
        if ArchiveLocation.parse(destination) != nil, !sources.isEmpty, sources.allSatisfy({ ArchiveLocation.parse($0) != nil }) {
            return try await copyBetweenArchives(sources, to: destination, resolveConflict: resolveConflict, progress: progress)
        }
        var completed: [URL] = []
        var context: Context?
        let archives = Archives(journal: journal, stamps: stamps)
        do {
            if !destination.isFileURL, sources.allSatisfy(\.isFileURL) {
                let target = try await place(destination, archives)
                var count = 0
                let nodes = try sources.map { try Self.localNode($0, depth: 0, count: &count) }
                let run = Context(resolver: resolveConflict, progress: progress, totalItems: nodes.reduce(0) { $0 + $1.items },
                                  totalBytes: nodes.reduce(0) { $0 + $1.bytes })
                run.remainder = remainder
                context = run
                let locate: @Sendable (String, Bool) -> URL = { path, directory in
                    target.locate(path, directory) ?? URL(fileURLWithPath: path)
                }
                for node in nodes {
                    if let path = try await upload(node, into: target.path, fileSystem: target.fileSystem, context: run, relative: "", locate: locate),
                       let url = target.locate(path, node.isDirectory) {
                        completed.append(url)
                    }
                }
                let items = run.totalItems
                try await archives.commit { done, total in
                    progress?(StorageTransferProgress(completedItems: items, totalItems: items, currentSource: nil, currentDestination: destination,
                                                      bytesCompleted: done, totalBytes: total))
                }
            } else if destination.isFileURL, !sources.isEmpty, sources.allSatisfy({ !$0.isFileURL }) {
                var nodes: [(Node, any RemoteFileSystem)] = []
                var count = 0
                for source in sources {
                    let origin = try await place(source, archives)
                    let fs = origin.fileSystem
                    guard let item = try await fs.itemIfPresent(at: origin.path) else {
                        throw RemoteTransferFailure(.failed, underlying: CocoaError(.fileReadNoSuchFile))
                    }
                    // A link to a file at the top is the file it points to.
                    let followed = item.isSymbolicLink && !item.isDirectory ? try await fs.item(at: origin.path) : item
                    nodes.append((try await Self.remoteNode(followed, path: origin.path, fileSystem: fs, depth: 0, count: &count), fs))
                }
                let run = Context(resolver: resolveConflict, progress: progress, totalItems: nodes.reduce(0) { $0 + $1.0.items },
                                  totalBytes: nodes.reduce(0) { $0 + $1.0.bytes })
                run.remainder = remainder
                context = run
                func files(_ node: Node) -> [String] {
                    node.isLink ? [] : node.isDirectory ? node.children.flatMap(files) : [node.remotePath].compactMap { $0 }
                }
                for (_, group) in Dictionary(grouping: nodes, by: { ObjectIdentifier($0.1 as AnyObject) }) {
                    try await group[0].1.prepareDownloads(group.flatMap { files($0.0) })
                }
                for (node, fs) in nodes {
                    if let url = try await download(node, into: destination, fileSystem: fs, context: run, relative: "") { completed.append(url) }
                }
            } else {
                throw RemoteTransferFailure(.unsupported)
            }
        } catch {
            // Nothing planned for a ZIP was written.
            if ArchiveLocation.parse(destination) != nil { throw Self.wrap(error, context: nil, completed: []) }
            throw Self.wrap(error, context: context, completed: completed)
        }
        if let context, !context.skippedNames.isEmpty {
            throw RemoteTransferFailure(.skippedLinks, completed: completed, skipped: context.skippedNames, completedItems: context.completedItems)
        }
        return completed
    }

    /// Through a folder of the app's own: taken out of one ZIP, then put into the other.
    private func copyBetweenArchives(_ sources: [URL], to destination: URL,
                                     resolveConflict: @escaping @Sendable (StorageConflict) async -> StorageConflictChoice,
                                     progress: (@Sendable (StorageTransferProgress) -> Void)?) async throws -> [URL] {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("MyExplorer-Zip-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        // Items of one name, from different folders, do not meet on the way.
        let unique = Set(sources.map { ArchiveNaming.key($0.lastPathComponent) }).count == sources.count
        var taken: [URL] = [], skipped: [String] = []
        for (index, group) in (unique ? [sources] : sources.map { [$0] }).enumerated() {
            let folder = staging.appendingPathComponent(String(index), isDirectory: true)
            do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
            catch { throw Self.wrap(error, context: nil, completed: []) }
            do { taken += try await copy(group, to: folder, resolveConflict: { _ in .cancel }, progress: progress) }
            catch let failure as RemoteTransferFailure where failure.reason == .skippedLinks {
                taken += failure.completed; skipped += failure.skipped
            } catch { throw Self.wrap(error, context: nil, completed: []) }
        }
        let result = taken.isEmpty ? [] : try await copy(taken, to: destination, resolveConflict: resolveConflict, progress: progress)
        if !skipped.isEmpty { throw RemoteTransferFailure(.skippedLinks, completed: result, skipped: skipped, completedItems: result.count) }
        return result
    }

    private func upload(_ node: Node, into folder: String, fileSystem fs: any RemoteFileSystem, context: Context, relative: String,
                        locate: @escaping @Sendable (String, Bool) -> URL) async throws -> String? {
        try Task.checkCancellation()
        let shown = relative.isEmpty ? node.name : relative + "/" + node.name
        if node.isLink { context.skip(shown); return nil }
        guard let local = node.local else { throw RemoteTransferFailure(.unsupported) }
        var target = try RemotePath.join(folder, node.name)
        var existing = try await fs.itemIfPresent(at: target)
        if let present = existing {
            switch await context.resolver(StorageConflict(source: local, destination: locate(target, present.isDirectory), isDirectory: node.isDirectory)) {
            case .cancel: throw RemoteTransferFailure(.cancelled)
            case .skip: context.remainder?.leave(shown); return nil
            case .replace:
                // A folder over a folder is merged; anything else is replaced whole.
                if present.isDirectory != node.isDirectory || present.isSymbolicLink {
                    try await fs.delete(target, recursive: true)
                    existing = nil
                }
            case .keepBoth:
                var found = false
                for index in 2...10_000 {
                    try Task.checkCancellation()
                    target = try RemotePath.join(folder, Self.alternative(node.name, index: index, directory: node.isDirectory))
                    if try await fs.itemIfPresent(at: target) == nil { found = true; break }
                }
                guard found else { throw RemoteTransferFailure(.limitExceeded) }
                existing = nil
            }
        }
        if node.isDirectory {
            if existing == nil { try await fs.makeFolder(target) }
            context.report(source: local, destination: nil, finishedItem: true)
            for child in node.children {
                _ = try await upload(child, into: target, fileSystem: fs, context: context, relative: shown, locate: locate)
            }
        } else {
            let finished = context
            try await fs.upload(local, to: target, replacing: existing != nil) { done, _ in
                finished.report(source: local, destination: nil, extraBytes: done, finishedItem: false)
            }
            context.report(source: local, destination: nil, finishedItem: true, fileBytes: node.size)
        }
        if let modified = node.modified { try? await fs.setModified(target, modified) }
        return target
    }

    private func download(_ node: Node, into folder: URL, fileSystem fs: any RemoteFileSystem, context: Context, relative: String) async throws -> URL? {
        try Task.checkCancellation()
        let shown = relative.isEmpty ? node.name : relative + "/" + node.name
        if node.isLink { context.skip(shown); return nil }
        guard let path = node.remotePath else { throw RemoteTransferFailure(.unsupported) }
        let manager = FileManager.default
        var destination = folder.appendingPathComponent(node.name, isDirectory: node.isDirectory)
        var info = Darwin.stat()
        var existing = lstat(destination.path, &info) == 0
        var replacing = false
        if existing {
            let existingIsDirectory = info.st_mode & S_IFMT == S_IFDIR
            switch await context.resolver(StorageConflict(source: URL(string: "sftp:" + path) ?? destination, destination: destination, isDirectory: node.isDirectory)) {
            case .cancel: throw RemoteTransferFailure(.cancelled)
            case .skip: context.remainder?.leave(shown); return nil
            case .replace:
                if existingIsDirectory != node.isDirectory {
                    // Of another kind: the old one goes to the Trash, never deleted for good.
                    try manager.trashItem(at: destination, resultingItemURL: nil)
                    existing = false
                } else { replacing = !node.isDirectory }
            case .keepBoth:
                var found = false
                for index in 2...10_000 {
                    destination = folder.appendingPathComponent(Self.alternative(node.name, index: index, directory: node.isDirectory), isDirectory: node.isDirectory)
                    if lstat(destination.path, &info) != 0 { found = true; break }
                }
                guard found else { throw RemoteTransferFailure(.limitExceeded) }
                existing = false
            }
        }
        if node.isDirectory {
            if !existing {
                try manager.createDirectory(at: destination, withIntermediateDirectories: false)
                try fs.quarantine?.mark(destination)
            }
            context.report(source: nil, destination: destination, finishedItem: true)
            for child in node.children {
                _ = try await download(child, into: destination, fileSystem: fs, context: context, relative: shown)
            }
        } else {
            // Downloaded beside it under a hidden name, then put in place whole.
            let staging = folder.appendingPathComponent(".my-explorer-transfer-\(UUID().uuidString)", isDirectory: true)
            try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? manager.removeItem(at: staging) }
            let payload = staging.appendingPathComponent("payload")
            let finished = context, shownDestination = destination
            try await fs.download(path, to: payload) { done, _ in
                finished.report(source: nil, destination: shownDestination, extraBytes: done, finishedItem: false)
            }
            try Task.checkCancellation()
            if let modified = node.modified { try? manager.setAttributes([.modificationDate: modified], ofItemAtPath: payload.path) }
            let published = renamex_np(payload.path, destination.path, replacing ? 0 : UInt32(RENAME_EXCL))
            guard published == 0 else {
                throw RemoteTransferFailure(errno == EEXIST ? .conflict : .failed, underlying: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
            }
            context.report(source: nil, destination: destination, finishedItem: true, fileBytes: node.size)
        }
        if node.isDirectory, let modified = node.modified { try? manager.setAttributes([.modificationDate: modified], ofItemAtPath: destination.path) }
        return destination
    }

    // MARK: On the server

    /// Moves within one connection: a rename on the server, nothing copied.
    public func move(_ sources: [URL], to destination: URL,
                     resolveConflict: @escaping @Sendable (StorageConflict) async -> StorageConflictChoice) async throws -> [URL] {
        var completed: [URL] = []
        let archives = Archives(journal: journal, stamps: stamps)
        do {
            let target = try await place(destination, archives)
            for source in sources {
                try Task.checkCancellation()
                let origin = try await place(source, archives)
                guard origin.id == target.id else { throw RemoteTransferFailure(.unsupported) }
                let fs = target.fileSystem
                guard let item = try await fs.itemIfPresent(at: origin.path) else { throw RemoteTransferFailure(.failed, underlying: CocoaError(.fileNoSuchFile)) }
                let name = RemotePath.name(origin.path)
                // Into itself, or where it already is: refused or nothing to do.
                guard target.path != origin.path, !(target.path + "/").hasPrefix(origin.path + "/") else { throw RemoteTransferFailure(.unsupported) }
                if RemotePath.parent(origin.path) == target.path { continue }
                var path = try RemotePath.join(target.path, name)
                var replacing = false
                if try await fs.itemIfPresent(at: path) != nil {
                    let shownTarget = target.locate(path, item.isDirectory) ?? source
                    switch await resolveConflict(StorageConflict(source: source, destination: shownTarget, isDirectory: item.isDirectory)) {
                    case .cancel: throw RemoteTransferFailure(.cancelled)
                    case .skip: continue
                    case .replace: replacing = true
                    case .keepBoth:
                        var found = false
                        for index in 2...10_000 {
                            path = try RemotePath.join(target.path, Self.alternative(name, index: index, directory: item.isDirectory))
                            if try await fs.itemIfPresent(at: path) == nil { found = true; break }
                        }
                        guard found else { throw RemoteTransferFailure(.limitExceeded) }
                    }
                }
                try await fs.rename(origin.path, to: path, replacing: replacing)
                if let url = target.locate(path, item.isDirectory) { completed.append(url) }
            }
            try await archives.commit()
        } catch {
            throw Self.wrap(error, context: nil, completed: ArchiveLocation.parse(destination) == nil ? completed : [])
        }
        return completed
    }

    /// A new folder with the first free name ("New Folder", "New Folder (2)"…).
    public func makeFolder(in folder: URL, named base: String) async throws -> URL {
        let archives = Archives(journal: journal, stamps: stamps)
        let target = try await place(folder, archives)
        let fs = target.fileSystem
        for index in 1...10_000 {
            let name = index == 1 ? base : Self.alternative(base, index: index, directory: true)
            let path = try RemotePath.join(target.path, name)
            guard try await fs.itemIfPresent(at: path) == nil else { continue }
            try await fs.makeFolder(path)
            try await archives.commit()
            guard let url = target.locate(path, true) else { throw RemoteTransferFailure(.unsupported) }
            return url
        }
        throw RemoteTransferFailure(.limitExceeded)
    }

    /// Renames in place; a name in use is a conflict, never replaced.
    public func rename(_ url: URL, to name: String) async throws -> URL {
        let archives = Archives(journal: journal, stamps: stamps)
        let origin = try await place(url, archives)
        let fs = origin.fileSystem
        let path = try RemotePath.join(RemotePath.parent(origin.path), try Self.checkedName(name))
        guard path != origin.path else { return url }
        guard let item = try await fs.itemIfPresent(at: origin.path) else { throw RemoteTransferFailure(.failed, underlying: CocoaError(.fileNoSuchFile)) }
        // In a ZIP another case is the same name: only the case may be what changes.
        if try await fs.itemIfPresent(at: path) != nil, !(fs.isArchive && ArchiveNaming.key(path) == ArchiveNaming.key(origin.path)) {
            throw RemoteTransferFailure(.conflict)
        }
        try await fs.rename(origin.path, to: path, replacing: false)
        try await archives.commit()
        guard let renamed = origin.locate(path, item.isDirectory) else { throw RemoteTransferFailure(.unsupported) }
        return renamed
    }

    /// Deletes for good (there is no Trash on a server): what is inside first, then the folder.
    /// `progress` gets the items deleted and the total; a stop keeps what was not reached.
    public func delete(_ urls: [URL], progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> Int {
        var plan: [(any RemoteFileSystem, Node)] = []
        var done = 0
        let archives = Archives(journal: journal, stamps: stamps)
        do {
            var count = 0
            for url in urls {
                let origin = try await place(url, archives)
                let fs = origin.fileSystem
                guard let item = try await fs.itemIfPresent(at: origin.path) else { continue }
                // A link is deleted itself, never what it points to.
                let node = item.isSymbolicLink ? Node(name: item.name, isDirectory: false, isLink: true, remotePath: origin.path)
                    : try await Self.remoteNode(item, path: origin.path, fileSystem: fs, depth: 0, count: &count)
                plan.append((fs, node))
            }
            let total = plan.reduce(0) { $0 + $1.1.items }
            func remove(_ node: Node, _ fs: any RemoteFileSystem) async throws {
                try Task.checkCancellation()
                for child in node.children { try await remove(child, fs) }
                guard let path = node.remotePath else { return }
                try await fs.delete(path, recursive: false)
                done += 1
                progress?(done, total)
            }
            for (fs, node) in plan { try await remove(node, fs) }
            try await archives.commit()
            return done
        } catch {
            let wrapped = Self.wrap(error, context: nil, completed: [])
            throw RemoteTransferFailure(wrapped.reason, underlying: wrapped.underlying,
                                        completedItems: urls.contains { ArchiveLocation.parse($0) != nil } ? 0 : done)
        }
    }
}
