// SPDX-License-Identifier: Apache-2.0
import CryptoKit
import Darwin
import Foundation

/// A file of a ZIP opened in another app: the copy that app edits, and what it takes to put the
/// changes back without overwriting what someone else put in the ZIP meanwhile.
public struct ArchiveOpenedCopy: Identifiable, Sendable {
    public let id = UUID()
    /// Follows the ZIP, the file and the folders above it when they are renamed here.
    public private(set) var place: URL
    public let file: URL
    /// The contents the copy and the ZIP had in common last, and the ZIP they were read from.
    private var content: Data
    private var archive: ArchiveService.Stamp?
    /// The copy as it was when last compared, or when its changes were declined.
    private var seen: ItemFingerprint

    /// Takes the file out to `file`, for another app to open.
    public static func open(_ place: URL, to file: URL, progress: RemoteProgress? = nil) async throws -> ArchiveOpenedCopy {
        guard let location = ArchiveLocation.parse(place) else { throw ArchiveFailure(.invalidSelection) }
        let files = try await ArchiveFileSystem(archive: location.archive)
        try await files.download(location.key, to: file, progress: progress)
        let (content, seen) = try await Self.read(file)
        return ArchiveOpenedCopy(place: place, file: file, content: content, archive: files.read, seen: seen)
    }

    private init(place: URL, file: URL, content: Data, archive: ArchiveService.Stamp, seen: ItemFingerprint) {
        self.place = place; self.file = file; self.content = content; self.archive = archive; self.seen = seen
    }

    public mutating func renamed(_ item: URL, to name: String) {
        let old = item.explorerIdentity, own = place.explorerIdentity
        let above = ArchiveLocation.parse(item) == nil ? ArchiveLocation.parse(place)?.archive.explorerIdentity ?? "" : own
        let folder = old.hasSuffix("/") ? old : old + "/"
        guard above == old || above.hasPrefix(folder) else { return }
        // A renamed place comes back as a folder; this one is a file.
        guard let moved = ArchiveLocation.parse(place.explorerRenaming(item, to: name)) else { return }
        place = ArchiveLocation(archive: moved.archive, key: moved.key.split(separator: "/").joined(separator: "/")).url
    }

    // MARK: Changes

    private static func digest(_ file: URL) throws -> Data {
        let descriptor = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return Data(hash.finalize())
    }
    private static func isFile(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }
    /// Off the caller's thread; an app may be writing the file, which is then read again.
    private static func read(_ file: URL) async throws -> (Data, ItemFingerprint) {
        for attempt in 0..<5 {
            if attempt > 0 { try await Task.sleep(for: .milliseconds(200)) }
            let found: (Data, ItemFingerprint)? = try await Task.detached(priority: .userInitiated) {
                let before = try ItemFingerprint(file), content = try digest(file)
                return try ItemFingerprint(file) == before ? (content, before) : nil
            }.value
            if let found { return found }
        }
        throw LocalTransferFailure(.changed)
    }

    /// Whether the copy has contents the ZIP does not, not yet declined. A copy saved without a
    /// change, or no longer there, has none.
    public mutating func hasChanges() async -> Bool {
        let file = file
        guard Self.isFile(file), let now = try? await Task.detached(operation: { try ItemFingerprint(file) }).value, now != seen else { return false }
        guard let (content, mark) = try? await Self.read(file) else { return true }
        if content == self.content { seen = mark; return false }
        return true
    }
    /// Takes what `other`, a value of the same copy, found out; the place, which may have changed since, stays.
    public mutating func learn(from other: ArchiveOpenedCopy) {
        if other.id == id, other.content == content { seen = other.seen }
    }
    /// Not asked again until the file is saved again.
    public mutating func decline() {
        if let now = try? ItemFingerprint(file) { seen = now }
    }
    /// Whether opening the place again would give this very copy: neither side changed.
    public func isCurrent() async -> Bool {
        guard Self.isFile(file), let location = ArchiveLocation.parse(place), let now = try? await Self.read(file), now.0 == content,
              let files = try? await ArchiveFileSystem(archive: location.archive),
              await files.itemIfPresent(at: location.key)?.isDirectory == false else { return false }
        return (try? await holdsOurs(files, location.key)) == true
    }

    /// Whether the ZIP no longer has the place: the file was moved, renamed or deleted, or that was undone.
    public func isMissing() async -> Bool {
        guard let location = ArchiveLocation.parse(place), let files = try? await ArchiveFileSystem(archive: location.archive) else { return false }
        return await files.itemIfPresent(at: location.key) == nil
    }

    /// Whether the file in the ZIP is still the one the copy was made from.
    private func holdsOurs(_ files: ArchiveFileSystem, _ key: String) async throws -> Bool {
        if files.read == archive { return true }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MyExplorer-Zip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appendingPathComponent("entry")
        try await files.download(key, to: copy, progress: nil)
        return try await Self.read(copy).0 == content
    }

    // MARK: Back into the ZIP

    /// Writes the copy into the ZIP. If the file there is no longer the one that was opened,
    /// `resolveConflict` chooses; false when it left the ZIP alone. A file the ZIP no longer has
    /// (`isMissing`) is put there again only with `adding`, and while its folder is there.
    public mutating func writeBack(journal: ArchiveJournal? = nil, adding: Bool = false, resolveConflict: @Sendable (StorageConflict) async -> StorageConflictChoice) async throws -> Bool {
        guard let location = ArchiveLocation.parse(place), Self.isFile(file) else { throw ArchiveFailure(.invalidSelection) }
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("MyExplorer-Zip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        // What goes in is a copy taken while nobody was writing: the app may save again at any time.
        let file = file, still = staging.appendingPathComponent("file")
        var taken: (content: Data, mark: ItemFingerprint)?
        for attempt in 0..<5 where taken == nil {
            if attempt > 0 { try await Task.sleep(for: .milliseconds(200)) }
            let (content, mark) = try await Self.read(file)
            taken = try await Task.detached(priority: .userInitiated) {
                try? FileManager.default.removeItem(at: still)
                try FileManager.default.copyItem(at: file, to: still)
                return try Self.digest(still) == content ? (content, mark) : nil
            }.value
        }
        guard let taken else { throw LocalTransferFailure(.changed) }

        let files = try await ArchiveFileSystem(archive: location.archive, journal: journal)
        var key = location.key
        if let present = await files.itemIfPresent(at: key) {
            guard !present.isDirectory, !present.isSymbolicLink else { throw RemoteTransferFailure(.conflict) }
            if try await !holdsOurs(files, key) {
                switch await resolveConflict(StorageConflict(source: file, destination: place, isDirectory: false)) {
                case .replace: break
                case .keepBoth:
                    let name = place.lastPathComponent, folder = key.lastIndex(of: "/").map { String(key[...$0]) } ?? ""
                    var index = 2
                    repeat {
                        key = folder + RemoteTransferService.alternative(name, index: index, directory: false); index += 1
                    } while await files.itemIfPresent(at: key) != nil
                case .skip:
                    seen = taken.mark
                    return false
                // Not decided: still to be offered.
                case .cancel: throw CancellationError()
                }
                try Task.checkCancellation()
            }
        } else if !adding { throw CocoaError(.fileNoSuchFile) }
        try await files.upload(still, to: key, replacing: true, progress: nil)
        try await files.commit(progress: nil)
        place = ArchiveLocation(archive: location.archive, key: key).url
        content = taken.content; seen = taken.mark
        archive = ArchiveChange.stamp(location.archive)
        return true
    }
}
