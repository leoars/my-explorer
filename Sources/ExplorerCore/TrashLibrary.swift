// SPDX-License-Identifier: Apache-2.0
import Foundation
import Darwin
import CRemovefile
import CryptoKit

public struct TrashEntry: Sendable {
    public let location: URL
    public let original: URL?
    public var name: String { original?.lastPathComponent ?? location.lastPathComponent }
    fileprivate let parent: TrashIdentity
    fileprivate let identity: TrashIdentity
    fileprivate let origin: TrashRestoreOrigin?
    /// In the Trash of an open protected folder, whose volume takes another device number each
    /// time it is mounted: what was noted there is told apart without that number.
    fileprivate var remountable = false
}

public struct TrashInventory: Sendable {
    public let entries: [TrashEntry]
    public let readableRoots: [URL]
    /// Includes directories where enumeration was denied, even if exact receipts still work.
    public let unreadable: [URL]
}

public actor TrashLibrary {
    public static let shared = TrashLibrary(
        directory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MyExplorer/TrashOrigins", isDirectory: true),
        roots: systemRoots)
    private let directory: URL
    private let roots: @Sendable () -> [URL]

    init(directory: URL, roots: @escaping @Sendable () -> [URL]) {
        self.directory = directory
        self.roots = roots
    }

    /// Where the receipts of one protected folder's Trash are kept, inside that Trash.
    static let protectedReceipts = ".myexplorer-origins"

    // Ask Foundation for this user's Trash on each local volume. Never create a Trash while browsing.
    private static func systemRoots() -> [URL] {
        let fm = FileManager.default
        let home = RealHome.url
        var result = [home.appendingPathComponent(".Trash", isDirectory: true)]
        let volumes = fm.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsLocalKey], options: [.skipHiddenVolumes]) ?? []
        for volume in volumes where volume.path != "/" {
            guard (try? volume.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true,
                  let root = try? fm.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: volume, create: false) else { continue }
            result.append(root)
        }
        return result + protectedRoots()
    }

    /// An open protected folder is a volume kept out of the Finder's sight, with a Trash of its
    /// own: what is deleted inside it stays there, encrypted, and shows while the folder is open.
    static func protectedRoots() -> [URL] {
        SecureFolderMounts.shared.open.compactMap { mount in
            guard let root = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: mount.mountPoint, create: false),
                  SecureFolderMounts.shared.mount(enclosing: root) != nil else { return nil }
            return root
        }
    }

    /// The folder of receipts for a Trash that is inside an open protected folder: the names
    /// of what was deleted there are never written outside it.
    private nonisolated static func protectedReceipts(inTrash root: URL) -> URL? {
        SecureFolderMounts.shared.mount(enclosing: root) == nil ? nil : root.appendingPathComponent(protectedReceipts, isDirectory: true)
    }

    private nonisolated func receiptFile(_ location: URL) -> URL {
        let digest = SHA256.hash(data: Data(location.standardizedFileURL.path.utf8))
        let folder = Self.protectedReceipts(inTrash: location.deletingLastPathComponent()) ?? directory
        return folder.appendingPathComponent(digest.map { String(format: "%02x", $0) }.joined() + ".json")
    }

    /// Each receipt is a file of its own, so items going to the Trash together write theirs at once.
    nonisolated func record(_ item: TrashedItem) throws {
        let file = receiptFile(item.location)
        // Something from inside a protected folder that left its volume: its name is not noted.
        guard !SecureFolderService.isInsideOpenFolder(item.origin.url) || SecureFolderService.isInsideOpenFolder(file) else { return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(item).write(to: file, options: .atomic)
    }

    public func inventory() throws -> TrashInventory {
        let fm = FileManager.default
        var receipts: [(file: URL, trash: String?)]
        do { receipts = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).map { ($0, nil) } }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { receipts = [] }
        let trashes = roots()
        for root in trashes {
            guard let folder = Self.protectedReceipts(inTrash: root) else { continue }
            // A receipt kept in a protected folder's Trash speaks only of that Trash.
            receipts += ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).map { ($0, root.standardizedFileURL.path) }
        }
        var known: [String: TrashedItem] = [:]
        for (file, trash) in receipts where file.pathExtension == "json" {
            try Task.checkCancellation()
            if let data = try? Data(contentsOf: file), let item = try? JSONDecoder().decode(TrashedItem.self, from: data),
               item.location.isFileURL, item.origin.url.isFileURL, file.lastPathComponent == receiptFile(item.location).lastPathComponent,
               trash == nil || item.location.deletingLastPathComponent().standardizedFileURL.path == trash {
                known[item.location.standardizedFileURL.path] = item
            }
        }
        var entries: [TrashEntry] = [], unreadable: [URL] = [], readableRoots: [URL] = []
        var seen: Set<String> = []
        for root in trashes {
            try Task.checkCancellation()
            let path = root.standardizedFileURL.path
            guard seen.insert(path).inserted else { continue }
            let remountable = Self.protectedReceipts(inTrash: root) != nil
            var parentInfo = stat()
            guard lstat(root.path, &parentInfo) == 0 else {
                if errno != ENOENT { unreadable.append(root) }
                continue
            }
            guard parentInfo.st_mode & S_IFMT == S_IFDIR, parentInfo.st_uid == getuid() else { unreadable.append(root); continue }
            let receiptsHere = known.values.filter { $0.location.deletingLastPathComponent().standardizedFileURL.path == path }
            let urls: [URL]
            do {
                urls = try fm.contentsOfDirectory(atPath: path).map { root.appendingPathComponent($0) }
                readableRoots.append(root)
                let present = Set(urls.map { $0.standardizedFileURL.path })
                for item in receiptsHere where !present.contains(item.location.standardizedFileURL.path) {
                    // Receipts are written while items reach the Trash: a newer one for a reused
                    // name may have replaced this stale one since the folder was read.
                    let file = receiptFile(item.location)
                    if let data = try? Data(contentsOf: file), let current = try? JSONDecoder().decode(TrashedItem.self, from: data),
                       current.origin.item != item.origin.item { continue }
                    try? fm.removeItem(at: file)
                }
            } catch {
                unreadable.append(root)
                urls = receiptsHere.map(\.location)
            }
            for url in urls where ![".DS_Store", ".localized", Self.protectedReceipts].contains(url.lastPathComponent) {
                try Task.checkCancellation()
                var info = stat()
                guard lstat(url.path, &info) == 0 else {
                    if errno != ENOENT && !unreadable.contains(root) { unreadable.append(root) }
                    continue
                }
                let identity = TrashIdentity(info)
                let item = known[url.standardizedFileURL.path]
                let origin = item.flatMap { $0.origin.item.matches(identity, acrossMounts: remountable) ? $0.origin : nil }
                entries.append(.init(location: url, original: origin?.url, parent: TrashIdentity(parentInfo), identity: identity,
                                     origin: origin, remountable: remountable))
            }
        }
        return TrashInventory(entries: entries.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
                              readableRoots: readableRoots, unreadable: unreadable)
    }

    private func validate(_ entry: TrashEntry) throws {
        let root = entry.location.deletingLastPathComponent().standardizedFileURL.path
        guard roots().contains(where: { $0.standardizedFileURL.path == root }) else { throw LocalTransferFailure(.trashUnavailable) }
        var parent = stat(), item = stat()
        guard lstat(root, &parent) == 0, TrashIdentity(parent) == entry.parent,
              lstat(entry.location.path, &item) == 0, TrashIdentity(item) == entry.identity else {
            throw LocalTransferFailure(.trashUnavailable)
        }
    }

    public func restore(_ entry: TrashEntry, into directory: URL?, keepBoth: Bool) throws -> URL {
        try validate(entry)
        guard let targetFolder = directory ?? entry.original?.deletingLastPathComponent() else {
            throw LocalTransferFailure(.invalidDestination)
        }
        try DirectoryReader.validateLocalURL(targetFolder)
        let folder = targetFolder.resolvingSymlinksInPath().standardizedFileURL
        guard DirectoryReader.enclosingVault(folder) == nil, !LocalTransferRecovery.isProtected(folder),
              !roots().contains(where: { folder.path == $0.path || folder.path.hasPrefix($0.path + "/") }),
              !folder.path.hasPrefix(entry.location.path + "/") else { throw LocalTransferFailure(.invalidDestination) }
        let parent = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw LocalTransferFailure(.invalidDestination) }
        defer { close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0,
              directory != nil || entry.origin?.parent.matches(TrashIdentity(info), acrossMounts: entry.remountable) == true else {
            throw LocalTransferFailure(.changed)
        }
        let proposed = folder.appendingPathComponent(entry.name)
        let target = keepBoth ? try LocalTransferService.restoredName(proposed, directory: entry.identity.type == S_IFDIR) : proposed
        try Task.checkCancellation()
        if renameatx_np(AT_FDCWD, entry.location.path, parent, target.lastPathComponent, UInt32(RENAME_EXCL)) != 0 {
            guard errno == EXDEV else { throw LocalTransferFailure(errno == EEXIST || errno == ENOTEMPTY ? .conflict : .io) }
            try LocalTransferService.restoreAcrossVolumes(source: entry.location, target: target, parent: parent) {
                try self.erase(entry)
            }
        }
        try? FileManager.default.removeItem(at: receiptFile(entry.location))
        return target
    }

    public func erase(_ entry: TrashEntry) throws {
        try Task.checkCancellation()
        try validate(entry)
        let parent = open(entry.location.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw LocalTransferFailure(.io) }
        defer { close(parent) }
        var parentInfo = stat(), itemInfo = stat()
        let name = entry.location.lastPathComponent
        guard fstat(parent, &parentInfo) == 0, TrashIdentity(parentInfo) == entry.parent,
              fstatat(parent, name, &itemInfo, AT_SYMLINK_NOFOLLOW) == 0, TrashIdentity(itemInfo) == entry.identity else {
            throw LocalTransferFailure(.changed)
        }
        // Recursive mode never follows symbolic links or crosses mount points without an explicit flag.
        guard explorer_remove_tree_at(parent, name) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try? FileManager.default.removeItem(at: receiptFile(entry.location))
    }
}
