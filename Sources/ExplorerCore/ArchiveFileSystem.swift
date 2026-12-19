// SPDX-License-Identifier: Apache-2.0
import Foundation

/// A ZIP seen as a file system, for the same transfers as a server (`RemoteTransferService`).
///
/// Changes are only planned, in memory, until `commit` writes the ZIP anew in one go: an operation
/// of a thousand files rewrites it once, and one that fails or is stopped changes nothing.
public actor ArchiveFileSystem: RemoteFileSystem {
    /// More than `ArchiveService` takes for a whole extraction: here only what is asked for is read.
    public static let limits = ArchiveService.Limits(entries: 100_000, totalBytes: 1 << 40, fileBytes: 1 << 40)
    public nonisolated let capabilities = RemoteCapabilities.all
    public nonisolated var isArchive: Bool { true }
    public nonisolated let quarantine: FileQuarantine?

    private enum Origin {
        /// Already in the ZIP, under this name.
        case entry(String)
        /// A folder the ZIP only implies, by what is in it.
        case implied
        case local(URL)
        case newFolder
    }
    private struct Node {
        var origin: Origin
        var isDirectory: Bool
        var isLink = false
        var size: Int64 = 0
        var modified: Date?
        var permissions: UInt32?
    }
    /// Copies taken out of the ZIP ahead of the downloads; gone with the file system.
    private final class Staging: Sendable {
        let folder: URL
        init() throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("MyExplorer-Zip-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        deinit { try? FileManager.default.removeItem(at: folder) }
    }

    private let archive: URL
    private let service: ArchiveService
    nonisolated let read: ArchiveService.Stamp
    private let journal: ArchiveJournal?
    /// By path inside the ZIP, without slashes at the ends.
    private var nodes: [String: Node] = [:]
    private var children: [String: Set<String>] = [:]
    /// The names as the disk compares them, so that "a.txt" finds "A.txt".
    private var folded: [String: String] = [:]
    private var changed = false
    private var staging: Staging?
    private var prepared: [String: URL] = [:]

    public init(archive: URL, limits: ArchiveService.Limits = ArchiveFileSystem.limits, journal: ArchiveJournal? = nil) async throws {
        let service = ArchiveService(limits: limits)
        let index = try await service.index(of: archive)
        self.archive = archive; self.service = service; self.journal = journal; read = index.stamp
        quarantine = FileQuarantine(file: archive)
        var nodes: [String: Node] = [:], children: [String: Set<String>] = [:], folded: [String: String] = [:]
        for item in index.entries {
            var path = item.path
            // A file where another entry needs a folder: nothing here could be written back whole.
            if let present = nodes[path], !(present.isDirectory && item.isDirectory) { throw ArchiveFailure(.unsafeEntry) }
            nodes[path] = Node(origin: .entry(path), isDirectory: item.isDirectory, isLink: item.isLink, size: item.size,
                               modified: item.modified, permissions: item.permissions)
            while !path.isEmpty {
                if folded[ArchiveNaming.key(path)] == nil { folded[ArchiveNaming.key(path)] = path }
                let parent = Self.parent(path)
                let known = children[parent]?.contains(path) == true
                children[parent, default: []].insert(path)
                if !parent.isEmpty {
                    if let above = nodes[parent] { guard above.isDirectory else { throw ArchiveFailure(.unsafeEntry) } }
                    else { nodes[parent] = Node(origin: .implied, isDirectory: true) }
                }
                if known { break }
                path = parent
            }
        }
        self.nodes = nodes; self.children = children; self.folded = folded
    }

    // MARK: Reading

    private static func parent(_ path: String) -> String { path.lastIndex(of: "/").map { String(path[..<$0]) } ?? "" }
    private static func name(_ path: String) -> String { path.lastIndex(of: "/").map { String(path[path.index(after: $0)...]) } ?? path }
    /// The path the ZIP has for `path`, exactly or but for the case.
    private func find(_ path: String) -> String? {
        let path = path.split(separator: "/").joined(separator: "/")
        return nodes[path] != nil ? path : folded[ArchiveNaming.key(path)]
    }
    private func missing() -> CocoaError { CocoaError(.fileReadNoSuchFile) }
    private func item(_ path: String, _ node: Node) -> RemoteItem {
        RemoteItem(name: Self.name(path), isDirectory: node.isDirectory, isSymbolicLink: node.isLink,
                   size: node.isDirectory ? nil : node.size, modified: node.modified, permissions: node.permissions)
    }

    public func home() -> String { "/" }
    public func list(_ path: String) throws -> [RemoteItem] {
        let folder: String
        if path.allSatisfy({ $0 == "/" }) { folder = "" }
        else {
            guard let found = find(path), nodes[found]?.isDirectory == true else { throw missing() }
            folder = found
        }
        return (children[folder] ?? []).compactMap { child in nodes[child].map { item(child, $0) } }
    }
    public func item(at path: String) throws -> RemoteItem {
        guard let item = itemIfPresent(at: path) else { throw missing() }
        return item
    }
    public func itemIfPresent(at path: String) -> RemoteItem? {
        if path.allSatisfy({ $0 == "/" }) { return RemoteItem(name: archive.lastPathComponent, isDirectory: true) }
        return find(path).flatMap { found in nodes[found].map { item(found, $0) } }
    }

    /// Takes the files out in one reading of the ZIP: asked one by one, each would be looked for
    /// from the start.
    public func prepareDownloads(_ paths: [String]) async throws {
        let staging = try staging ?? Staging()
        self.staging = staging
        var wanted: [String: URL] = [:]
        for path in paths {
            guard let found = find(path), prepared[found] == nil, case .entry(let name)? = nodes[found]?.origin else { continue }
            let copy = staging.folder.appendingPathComponent(UUID().uuidString)
            wanted[name] = copy; prepared[found] = copy
        }
        guard !wanted.isEmpty else { return }
        try await service.copyOut(wanted, of: archive, read: read)
    }

    public func download(_ path: String, to destination: URL, progress: RemoteProgress?) async throws {
        guard let found = find(path), let node = nodes[found], !node.isDirectory, !node.isLink else { throw missing() }
        if prepared[found] == nil { try await prepareDownloads([found]) }
        guard let copy = prepared.removeValue(forKey: found) else { throw missing() }
        try FileManager.default.moveItem(at: copy, to: destination)
        progress?(node.size, node.size)
    }

    // MARK: Changes, planned

    private func put(_ path: String, _ node: Node) {
        nodes[path] = node
        children[Self.parent(path), default: []].insert(path)
        folded[ArchiveNaming.key(path)] = path
        changed = true
    }
    private func subtree(_ path: String) -> [String] { [path] + (children[path] ?? []).flatMap(subtree) }
    private func drop(_ path: String) {
        for item in subtree(path) {
            nodes[item] = nil; children[item] = nil
            if folded[ArchiveNaming.key(item)] == item { folded[ArchiveNaming.key(item)] = nil }
        }
        children[Self.parent(path)]?.remove(path)
        changed = true
    }
    /// Where a new item goes: its folder as the ZIP names it, and the name given.
    private func target(_ path: String) throws -> String {
        let path = path.split(separator: "/").joined(separator: "/"), parent = Self.parent(path)
        guard !path.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        try service.checkName(path)
        guard !parent.isEmpty else { return path }
        guard let folder = find(parent), nodes[folder]?.isDirectory == true else { throw missing() }
        return folder + "/" + Self.name(path)
    }

    public func upload(_ source: URL, to path: String, replacing: Bool, progress: RemoteProgress?) throws {
        let path = try target(path)
        if let present = find(path) {
            guard replacing else { throw CocoaError(.fileWriteFileExists) }
            drop(present)
        }
        let size = (try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.int64Value ?? 0
        put(path, Node(origin: .local(source), isDirectory: false, size: size))
    }
    public func makeFolder(_ path: String) throws {
        let path = try target(path)
        guard find(path) == nil else { throw CocoaError(.fileWriteFileExists) }
        put(path, Node(origin: .newFolder, isDirectory: true, modified: Date()))
    }
    public func setModified(_ path: String, _ date: Date) {
        // A file's date comes with the file itself; only a new folder is written without one.
        guard let found = find(path), case .newFolder? = nodes[found]?.origin else { return }
        nodes[found]?.modified = date
    }
    public func rename(_ path: String, to destination: String, replacing: Bool) throws {
        guard let source = find(path) else { throw missing() }
        let target = try target(destination)
        guard !(target + "/").hasPrefix(source + "/") || target == source else { throw CocoaError(.fileWriteInvalidFileName) }
        if let present = find(target), present != source {
            guard replacing else { throw CocoaError(.fileWriteFileExists) }
            drop(present)
        }
        let moved = subtree(source).compactMap { item in nodes[item].map { (item, $0) } }
        drop(source)
        for (item, node) in moved { put(target + item.dropFirst(source.count), node) }
    }
    public func delete(_ path: String, recursive: Bool) throws {
        guard let found = find(path) else { throw missing() }
        guard recursive || children[found]?.isEmpty ?? true else { throw CocoaError(.fileWriteUnknown) }
        drop(found)
    }
    public func close() {}

    /// The place itself, or the nearest folder above it still in the ZIP. Nil when the ZIP cannot be read.
    public static func nearestFolder(to location: ArchiveLocation) async -> URL? {
        guard let files = try? await ArchiveFileSystem(archive: location.archive) else { return nil }
        var parts = location.key.split(separator: "/").map(String.init)
        while !parts.isEmpty, await files.itemIfPresent(at: "/" + parts.joined(separator: "/"))?.isDirectory != true { parts.removeLast() }
        return ArchiveLocation(archive: location.archive, key: parts.isEmpty ? "" : parts.joined(separator: "/") + "/").url
    }

    /// Writes the planned changes; with none, the ZIP is not touched. Whether it wrote.
    @discardableResult
    public func commit(progress: RemoteProgress?) async throws -> Bool {
        guard changed else { return false }
        var plan = ArchiveService.Rewrite()
        for (path, node) in nodes.sorted(by: { $0.key < $1.key }) {
            switch node.origin {
            case .entry(let name): plan.kept[name] = path
            case .local(let url): plan.files.append((url, path))
            case .newFolder: plan.folders.append((path, node.modified))
            // Emptied, the folder would go with the last item in it.
            case .implied: if children[path]?.isEmpty ?? true { plan.folders.append((path, node.modified)) }
            }
        }
        plan.totalBytes = nodes.values.reduce(0) { $0 + $1.size }
        try await service.rewrite(archive, read: read, plan: plan, journal: journal, progress: progress)
        changed = false
        return true
    }
}
