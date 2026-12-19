// SPDX-License-Identifier: Apache-2.0
import ExplorerCore
import Foundation
import XCTest
@testable import ExplorerAutomation

final class ArchiveFolderDiscardTests: XCTestCase {
    /// Escape on a folder just made in a ZIP, with an operation on another ZIP under way: neither
    /// waits for the other, and the Undo of the other is kept.
    func testDiscardGoesOnBesideAnotherOperation() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("MyExplorer.Discard.\(UUID().uuidString)").resolvingSymlinksInPath()
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let file = root.appendingPathComponent("a.txt"), one = root.appendingPathComponent("one.zip"), two = root.appendingPathComponent("two.zip")
        try Data("a".utf8).write(to: file)
        for zip in [one, two] { _ = try await ArchiveService().compress(urls: [file], to: zip) }
        let original = try [Data(contentsOf: one), Data(contentsOf: two)]
        let files = SharedFileOperations(clientFactory: { _ in throw CloudFailure(.invalidConfiguration) })
        let remote = RemoteTransferService { _ in throw CocoaError(.featureUnsupported) }
        let inside: @Sendable (URL, String) -> URL = { zip, key in ArchiveLocation(archive: zip, key: key).url }

        let made = try await files.makeFolder(in: inside(one, ""), named: "new", using: remote)
        let started = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        let long = Task {
            try await files.changingArchives(.trash, writing: [inside(two, "a.txt")]) { journal in
                _ = try await remote.recording(journal).delete([inside(two, "a.txt")])
                started.continuation.finish()
                for await _ in release.stream {}
            }
        }
        for await _ in started.stream {}
        // Were it to wait for the other, the other would never be let go.
        let discard = Task { try await files.discardArchiveFolder(made, using: remote) }
        let watchdog = Task { try await Task.sleep(for: .seconds(20)); discard.cancel(); release.continuation.finish() }
        try await discard.value
        watchdog.cancel()
        XCTAssertEqual(try Data(contentsOf: one), original[0])
        release.continuation.finish()
        try await long.value
        let kind = await files.localUndoKind()
        XCTAssertEqual(kind, .trash)
        _ = try await files.undoLocal()
        XCTAssertEqual(try Data(contentsOf: two), original[1])
        let left = await files.localUndoKind()
        XCTAssertNil(left)
    }
}
