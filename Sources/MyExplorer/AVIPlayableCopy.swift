// SPDX-License-Identifier: Apache-2.0
import CryptoKit
import ExplorerCore
import Foundation

/// The player cannot open an AVI file, so it plays a QuickTime copy of the same streams, made on
/// first view (`AVIRemuxer`) and kept in this user's temporary folder for the next one. Only the
/// most recent copies stay; macOS also clears that folder on its own.
enum AVIPlayableCopy {
    static let kept = 3

    static func movie(for source: URL) async throws -> URL {
        let values = try source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let identity = "\(source.standardizedFileURL.path)|\(values.fileSize ?? 0)|\(values.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        let name = SHA256.hash(data: Data(identity.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("MyExplorer-AVI", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let movie = folder.appendingPathComponent(name + ".mov")
        if fm.fileExists(atPath: movie.path) {
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: movie.path)
            return movie
        }
        let partial = folder.appendingPathComponent(name + "-" + UUID().uuidString + ".partial.mov")
        do { try await AVIRemuxer.remux(source, to: partial, isCancelled: { Task.isCancelled }) }
        catch { try? fm.removeItem(at: partial); throw error }
        // Made at the same time by another view: that copy stays.
        if (try? fm.moveItem(at: partial, to: movie)) == nil { try? fm.removeItem(at: partial) }
        prune(folder, keeping: movie)
        return movie
    }

    private static func prune(_ folder: URL, keeping current: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let finished = items.filter { $0.pathExtension == "mov" && !$0.lastPathComponent.hasSuffix(".partial.mov") && $0 != current }
        let byAge = finished.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        for old in byAge.dropFirst(kept - 1) { try? fm.removeItem(at: old) }
    }
}
