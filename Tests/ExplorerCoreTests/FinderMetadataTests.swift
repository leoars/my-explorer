// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import ExplorerCore

final class FinderMetadataTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FinderMetadata-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    /// A locked item does not go with removeItem: unlock everything first.
    override func tearDownWithError() throws {
        if let walker = FileManager.default.enumerator(atPath: root.path) {
            for case let path as String in walker { try? FinderMetadata.setLocked(false, root.appendingPathComponent(path)) }
        }
        try? FinderMetadata.setLocked(false, root)
        try? FileManager.default.removeItem(at: root)
    }

    func testLockRoundTripRefusesChangesAndKeepsOtherFlags() throws {
        let file = root.appendingPathComponent("a.txt")
        try Data("a".utf8).write(to: file)
        XCTAssertEqual(chflags(file.path, UInt32(UF_HIDDEN)), 0)
        XCTAssertFalse(FinderMetadata.isLocked(file))
        try FinderMetadata.setLocked(true, file)
        XCTAssertTrue(FinderMetadata.isLocked(file))
        XCTAssertFalse(FinderMetadata.isSystemLocked(file))
        XCTAssertThrowsError(try Data("b".utf8).write(to: file))
        XCTAssertNotEqual(rename(file.path, root.appendingPathComponent("b.txt").path), 0)
        try FinderMetadata.setLocked(false, file)
        XCTAssertFalse(FinderMetadata.isLocked(file))
        var info = stat(); lstat(file.path, &info)
        XCTAssertNotEqual(info.st_flags & UInt32(UF_HIDDEN), 0)
        try Data("b".utf8).write(to: file)
    }

    func testCommentRoundTripWithAccentsAndCJKAndRemoval() throws {
        let file = root.appendingPathComponent("c.txt")
        try Data().write(to: file)
        XCTAssertEqual(FinderMetadata.comment(file), "")
        try FinderMetadata.setComment("Relatório de março — 報告書 보고서", file)
        XCTAssertEqual(FinderMetadata.comment(file), "Relatório de março — 報告書 보고서")
        try FinderMetadata.setComment("", file)
        XCTAssertEqual(FinderMetadata.comment(file), "")
        XCTAssertFalse(try xattrNames(file).contains(FinderMetadata.commentAttribute))
        try FinderMetadata.setComment("", file) // removing twice is fine
    }

    /// The Trash asks only about items the person locked; a folder with a locked item inside moves
    /// as it is (what the Trash does is a rename of the folder).
    func testWhatTheTrashAsksAbout() throws {
        let file = root.appendingPathComponent("mine.txt")
        try Data().write(to: file)
        XCTAssertFalse(FinderMetadata.isLockedOnlyByPerson(file))
        try FinderMetadata.setLocked(true, file)
        XCTAssertTrue(FinderMetadata.isLockedOnlyByPerson(file))
        let folder = root.appendingPathComponent("Holder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let child = folder.appendingPathComponent("locked child.txt")
        try Data().write(to: child)
        try FinderMetadata.setLocked(true, child)
        XCTAssertFalse(FinderMetadata.isLockedOnlyByPerson(folder))
        let moved = root.appendingPathComponent("Holder moved")
        XCTAssertEqual(renamex_np(folder.path, moved.path, UInt32(RENAME_EXCL)), 0)
        XCTAssertTrue(FinderMetadata.isLocked(moved.appendingPathComponent("locked child.txt")))
        XCTAssertFalse(FinderMetadata.isLockedOnlyByPerson(URL(fileURLWithPath: "/System")))
    }

    func testRemoteItemsAreRefused() {
        let remote = URL(string: "s3://bucket/key")!
        XCTAssertThrowsError(try FinderMetadata.setLocked(true, remote))
        XCTAssertThrowsError(try FinderMetadata.setComment("x", remote))
        XCTAssertEqual(FinderMetadata.comment(remote), "")
    }

    // MARK: Locked items in copies, Duplicate, Undo and moves

    private func lockedFixture() throws -> (file: URL, folder: URL, child: URL) {
        let file = root.appendingPathComponent("locked.txt")
        try Data("l".utf8).write(to: file)
        let folder = root.appendingPathComponent("Locked folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("in".utf8).write(to: folder.appendingPathComponent("inside.txt"))
        let plain = root.appendingPathComponent("Plain folder")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        let child = plain.appendingPathComponent("locked child.txt")
        try Data("child".utf8).write(to: child)
        try FinderMetadata.setLocked(true, file)
        try FinderMetadata.setLocked(true, folder)
        try FinderMetadata.setLocked(true, child)
        return (file, folder, child)
    }
    private func copy(_ service: LocalTransferService, _ sources: [URL], to destination: URL, move: Bool = false) async throws -> [URL] {
        try await service.transfer(sources: sources, to: destination, move: move,
                                   resolveConflict: { (_: StorageConflict) -> StorageConflictChoice in .keepBoth })
    }
    private func flags(_ url: URL) -> UInt32 { var info = stat(); lstat(url.path, &info); return info.st_flags }

    func testCopiesOfLockedItemsAreLockedAndTheOriginalsUntouched() async throws {
        let (file, folder, child) = try lockedFixture()
        let before = [file, folder, child].map(flags)
        let other = root.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let service = LocalTransferService()
        let copies = try await copy(service, [file, folder, child.deletingLastPathComponent()], to: other)
        XCTAssertEqual(copies.map(\.lastPathComponent), ["locked.txt", "Locked folder", "Plain folder"])
        XCTAssertTrue(FinderMetadata.isLocked(copies[0]))
        XCTAssertTrue(FinderMetadata.isLocked(copies[1]))
        XCTAssertFalse(FinderMetadata.isLocked(copies[1].appendingPathComponent("inside.txt")))
        XCTAssertFalse(FinderMetadata.isLocked(copies[2]))
        XCTAssertTrue(FinderMetadata.isLocked(copies[2].appendingPathComponent("locked child.txt")))
        XCTAssertEqual(try Data(contentsOf: copies[0]), Data("l".utf8))
        XCTAssertEqual(try Data(contentsOf: copies[2].appendingPathComponent("locked child.txt")), Data("child".utf8))
        XCTAssertEqual([file, folder, child].map(flags), before)
        XCTAssertEqual(try Data(contentsOf: file), Data("l".utf8))
        await service.clearHistory()
    }

    func testDuplicateAndUndoOfLockedItems() async throws {
        let (file, folder, _) = try lockedFixture()
        let service = LocalTransferService()
        let copies = try await copy(service, [file, folder], to: root)
        XCTAssertEqual(copies.map(\.lastPathComponent), ["locked (2).txt", "Locked folder (2)"])
        XCTAssertTrue(copies.allSatisfy(FinderMetadata.isLocked))
        // Undo takes away the copies it made, locked as they are; the originals stay locked.
        _ = try await service.undo()
        XCTAssertFalse(copies.contains { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(FinderMetadata.isLocked(file))
        XCTAssertTrue(FinderMetadata.isLocked(folder))
        await service.clearHistory()
    }

    func testMovingALockedItemIsRefusedAndChangesNothing() async throws {
        let (file, _, child) = try lockedFixture()
        let target = root.appendingPathComponent("Target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let service = LocalTransferService()
        for source in [file, child.deletingLastPathComponent()] {
            do {
                _ = try await copy(service, [source], to: target, move: true)
                XCTFail("Moving \(source.lastPathComponent) should be refused")
            } catch let failure as LocalTransferFailure {
                XCTAssertEqual(failure.reason, .locked)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [])
        XCTAssertTrue(FinderMetadata.isLocked(file) && FinderMetadata.isLocked(child))
        await service.clearHistory()
    }

    private func xattrNames(_ url: URL) throws -> [String] {
        let size = listxattr(url.path, nil, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return [] }
        var buffer = [CChar](repeating: 0, count: size)
        listxattr(url.path, &buffer, size, XATTR_NOFOLLOW)
        return String(decoding: buffer.map { UInt8(bitPattern: $0) }, as: UTF8.self).split(separator: "\0").map(String.init)
    }
}
