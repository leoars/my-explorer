// SPDX-License-Identifier: Apache-2.0
import Darwin
import Foundation

/// One ZIP written anew, with the file it was before kept aside for Undo.
struct ArchiveChange: Sendable {
    /// Follows the ZIP when it, or a folder above it, is renamed here.
    var archive: URL
    /// A private folder on the same volume, holding only `backup`.
    let root: URL
    let backup: URL
    let before: ArchiveService.Stamp
    let after: ArchiveService.Stamp

    static func stamp(_ url: URL) -> ArchiveService.Stamp? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? ArchiveService.Stamp(info) : nil
    }
    /// The very file comes back, with its dates, tags and permissions.
    func restore() throws {
        guard Self.stamp(archive) == after, Self.stamp(backup) == before else { throw LocalTransferFailure(.changed) }
        guard rename(backup.path, archive.path) == 0 else { throw LocalTransferFailure(.io) }
        discard()
    }
    func discard() { try? FileManager.default.removeItem(at: root) }
}

/// The ZIPs an operation wrote, for the Undo history (`LocalTransferService.record`). Without one,
/// the former ZIP is not kept.
public final class ArchiveJournal: @unchecked Sendable {
    private let lock = NSLock()
    private var changes: [ArchiveChange] = []
    public init() {}
    func add(_ change: ArchiveChange) { lock.withLock { changes.append(change) } }
    func take() -> [ArchiveChange] { lock.withLock { defer { changes = [] }; return changes } }
    deinit { changes.forEach { $0.discard() } }
}
