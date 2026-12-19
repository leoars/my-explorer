// SPDX-License-Identifier: Apache-2.0
import Darwin
import Foundation

/// What was left where it was, by the name of the item given: the operation skipped it, or
/// something in it. An item with something left behind is not taken away by a move.
final class TransferRemainder: @unchecked Sendable {
    private let lock = NSLock()
    private var names = Set<String>()
    func leave(_ path: String) {
        guard let first = path.split(separator: "/").first else { return }
        _ = lock.withLock { names.insert(ArchiveNaming.key(String(first))) }
    }
    func holds(_ name: String) -> Bool { lock.withLock { names.contains(ArchiveNaming.key(name)) } }
}

/// The ZIPs a move read, as it read them: what it takes away later must still be what it copied.
final class ArchiveStamps: @unchecked Sendable {
    private let lock = NSLock()
    private var known: [String: ArchiveService.Stamp] = [:]
    func check(_ archive: URL, _ now: ArchiveService.Stamp) throws {
        let same = lock.withLock { () -> Bool in
            defer { if known[archive.path] == nil { known[archive.path] = now } }
            return known[archive.path].map { $0 == now } ?? true
        }
        guard same else { throw ArchiveFailure(.io, detail: "The ZIP changed meanwhile") }
    }
    /// Written by the move itself.
    func wrote(_ archive: URL, _ now: ArchiveService.Stamp) { lock.withLock { known[archive.path] = now } }
}

/// Which of the items of a move are still in their place, for the clipboard of a cut.
public final class MoveReport: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [URL]
    public init(_ sources: [URL]) { items = sources }
    public var remaining: [URL] { lock.withLock { items } }
    func gone(_ sources: [URL]) { lock.withLock { items.removeAll(where: sources.contains) } }
}

/// Everything about a file or a folder that tells it changed: identity, size and dates of it and of
/// all that is inside.
struct ItemFingerprint: Equatable, Sendable {
    private struct Mark: Equatable { let device: Int32, inode: UInt64, size: Int64, seconds: Int, nanoseconds: Int, mode: mode_t }
    private var marks: [String: Mark] = [:]

    init(_ url: URL) throws { try walk(url, "", 0) }
    private mutating func walk(_ url: URL, _ relative: String, _ depth: Int) throws {
        try Task.checkCancellation()
        guard depth <= RemoteTransferService.depthLimit, marks.count < RemoteTransferService.itemLimit else { throw LocalTransferFailure(.limitExceeded) }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw LocalTransferFailure(.changed) }
        marks[relative] = Mark(device: info.st_dev, inode: info.st_ino, size: info.st_size, seconds: info.st_mtimespec.tv_sec,
                               nanoseconds: info.st_mtimespec.tv_nsec, mode: info.st_mode)
        guard info.st_mode & S_IFMT == S_IFDIR else { return }
        for name in try FileManager.default.contentsOfDirectory(atPath: url.path) {
            try walk(url.appendingPathComponent(name), relative + "/" + name, depth + 1)
        }
    }
}

/// Copies and moves between the inside of a ZIP and the disk, or another ZIP, with Undo. What is
/// moved leaves its place only after it is whole in the new one; what was skipped stays.
public struct ArchiveTransfers: Sendable {
    let remote: RemoteTransferService
    let local: LocalTransferService
    var trash: any StorageTrash = SystemStorageTrash()
    var library: TrashLibrary? = nil
    public typealias Resolver = @Sendable (StorageConflict) async -> StorageConflictChoice
    public typealias Progress = @Sendable (StorageTransferProgress) -> Void

    public init(remote: RemoteTransferService, local: LocalTransferService, library: TrashLibrary? = nil) {
        self.remote = remote; self.local = local; self.library = library
    }

    /// Runs `work`; links it left out are an error only once the rest is done.
    private func noting(_ work: () async throws -> [URL]) async throws -> ([URL], RemoteTransferFailure?) {
        do { return (try await work(), nil) }
        catch let failure as RemoteTransferFailure where failure.reason == .skippedLinks { return (failure.completed, failure) }
    }

    // MARK: Out of a ZIP

    /// The files come out to a folder of the app's own, and go from there to `folder` as any copy
    /// on this Mac does: conflicts, replaced files and Undo included.
    public func copyOut(_ sources: [URL], to folder: URL, move: Bool, report: MoveReport? = nil, resolveConflict: @escaping Resolver,
                        progress: Progress? = nil, control: LocalTransferControl = LocalTransferControl()) async throws -> [URL] {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("MyExplorer-Zip-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        // Items of one name, from different folders, do not meet on the way.
        var rounds: [[URL]] = []
        for source in sources {
            let key = ArchiveNaming.key(source.lastPathComponent)
            if let free = rounds.firstIndex(where: { round in !round.contains { ArchiveNaming.key($0.lastPathComponent) == key } }) { rounds[free].append(source) }
            else { rounds.append([source]) }
        }
        let stamps = ArchiveStamps()
        var taken: [URL] = [], whole: [URL] = [], skipped: [String] = [], remainders: [TransferRemainder] = []
        for (index, round) in rounds.enumerated() {
            let place = staging.appendingPathComponent(String(index), isDirectory: true)
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let remainder = TransferRemainder()
            let (done, links) = try await noting { try await remote.leaving(remainder).checking(stamps).copy(round, to: place, resolveConflict: { _ in .cancel }, progress: progress) }
            taken += done; skipped += links?.skipped ?? []; remainders.append(remainder)
        }
        var result: [URL] = []
        let group = UUID(), notes = remainders, all = taken.map(\.lastPathComponent)
        if !taken.isEmpty {
            result = try await local.transfer(sources: taken, to: folder, move: false, resolveConflict: { conflict in
                let choice = await resolveConflict(conflict)
                if choice == .skip {
                    // "…/<staging>/<round>/<item>/…", whichever way the temporary folder is written.
                    let parts = conflict.source.pathComponents
                    if let start = parts.lastIndex(of: staging.lastPathComponent), parts.indices.contains(start + 2),
                       let round = Int(parts[start + 1]), notes.indices.contains(round) { notes[round].leave(parts[start + 2]) }
                    else { for note in notes { for name in all { note.leave(name) } } }
                }
                return choice
            }, progress: progress, control: control, group: group)
        }
        if move {
            for (index, round) in rounds.enumerated() { whole += round.filter { !notes[index].holds($0.lastPathComponent) } }
            try await removeFromArchives(whole, stamps, group: group, report: report, completed: result)
        }
        if !skipped.isEmpty { throw RemoteTransferFailure(.skippedLinks, completed: result, skipped: skipped, completedItems: result.count) }
        return result
    }

    private func removeFromArchives(_ sources: [URL], _ stamps: ArchiveStamps, group: UUID, report: MoveReport?, completed: [URL]) async throws {
        guard !sources.isEmpty else { return }
        let journal = ArchiveJournal()
        do {
            _ = try await remote.recording(journal).checking(stamps).delete(sources)
            await local.record(journal, kind: .move, group: group)
            report?.gone(sources)
        } catch {
            // Copied and still in the ZIP: Undo takes the copies back.
            await local.record(journal, kind: .move, group: group)
            if completed.isEmpty || (error as? RemoteTransferFailure)?.recovery != nil { throw error }
            throw LocalTransferFailure(Task.isCancelled ? .cancelled : .io, completed: completed)
        }
    }

    // MARK: Into a ZIP

    /// From this Mac into a ZIP. The originals go to the Trash: a ZIP does not keep everything a
    /// file has (tags, extended attributes), and Undo brings them back.
    public func moveIn(_ sources: [URL], to place: URL, report: MoveReport? = nil, resolveConflict: @escaping Resolver,
                       progress: Progress? = nil) async throws -> [URL] {
        // Refused before anything is written: what could not leave its folder afterwards.
        for source in sources {
            if FinderMetadata.isLockedOnlyByPerson(source) { throw LocalTransferFailure(.locked) }
            guard access(source.deletingLastPathComponent().path, W_OK) == 0 else { throw StorageDeletionFailure(.permissionDenied) }
        }
        let before = try await Task.detached(priority: .userInitiated) { try sources.map { try ItemFingerprint($0) } }.value
        let journal = ArchiveJournal(), remainder = TransferRemainder(), group = UUID()
        let (completed, links) = try await noting {
            try await remote.recording(journal).leaving(remainder).copy(sources, to: place, resolveConflict: resolveConflict, progress: progress)
        }
        await local.record(journal, kind: .move, group: group)
        var failure: LocalTransferFailure.Reason?, gone: [URL] = []
        for (source, known) in zip(sources, before) where !remainder.holds(source.lastPathComponent) {
            // Chosen together with the folder that holds it, which is already gone.
            if gone.contains(where: { source.path.hasPrefix($0.path + "/") }) { gone.append(source); report?.gone([source]); continue }
            do {
                // Written to while it was being copied: the ZIP may hold only part of it.
                guard try await Task.detached(priority: .userInitiated, operation: { try ItemFingerprint(source) }).value == known else { throw LocalTransferFailure(.changed) }
                let origin = try TrashRestoreOrigin(source)
                if let location = try await trash.trashReturningURL(source) {
                    await local.recordTrash(origin, at: location, group: group)
                    try? library?.record(TrashedItem(origin: origin, location: location))
                } else {
                    // Gone to who knows where: the ZIP has the only copy to count on.
                    await local.forget(group)
                }
                gone.append(source); report?.gone([source])
            } catch { failure = failure ?? (error as? LocalTransferFailure)?.reason ?? (Task.isCancelled ? .cancelled : .io) }
        }
        if let failure { throw LocalTransferFailure(failure, completed: completed) }
        if let links { throw links }
        return completed
    }

    /// From one ZIP to another.
    public func moveBetween(_ sources: [URL], to place: URL, report: MoveReport? = nil, resolveConflict: @escaping Resolver,
                            progress: Progress? = nil) async throws -> [URL] {
        let journal = ArchiveJournal(), remainder = TransferRemainder(), group = UUID(), stamps = ArchiveStamps()
        let (completed, links) = try await noting {
            try await remote.recording(journal).leaving(remainder).checking(stamps).copy(sources, to: place, resolveConflict: resolveConflict, progress: progress)
        }
        await local.record(journal, kind: .move, group: group)
        try await removeFromArchives(sources.filter { !remainder.holds($0.lastPathComponent) }, stamps, group: group, report: report, completed: completed)
        if let links { throw links }
        return completed
    }
}
