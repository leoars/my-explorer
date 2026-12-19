// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import ExplorerCore

final class ArchiveUndoTests: XCTestCase, @unchecked Sendable {
    private let manager = FileManager.default
    private var root: URL!
    private var zip: URL!
    private let local = LocalTransferService()
    private let remote = RemoteTransferService { _ in throw CocoaError(.featureUnsupported) }

    override func setUp() async throws {
        root = manager.temporaryDirectory.appendingPathComponent("MyExplorer.ArchiveUndo.\(UUID().uuidString)").resolvingSymlinksInPath()
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        zip = root.appendingPathComponent("t.zip")
        _ = try await ArchiveService().compress(urls: [try write("src/a.txt", "a"), try write("src/d/b.txt", "b").deletingLastPathComponent()], to: zip)
    }
    override func tearDown() async throws { await local.clearHistory(); try? manager.removeItem(at: root) }

    @discardableResult
    private func write(_ path: String, _ text: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }
    private func inside(_ key: String = "", of archive: URL? = nil) -> URL { ArchiveLocation(archive: archive ?? zip, key: key).url }
    private func names(_ archive: URL? = nil, _ path: String = "/") async throws -> [String] {
        try await ArchiveFileSystem(archive: archive ?? zip).list(path).map(\.name).sorted()
    }
    private func change(_ kind: LocalTransferKind, in service: LocalTransferService? = nil, creating: URL? = nil,
                        _ body: (RemoteTransferService) async throws -> Void) async throws {
        let journal = ArchiveJournal()
        try await body(remote.recording(journal))
        await (service ?? local).record(journal, kind: kind, creating: creating)
    }

    func testEveryChangeIsTakenBackInOrderToTheVeryFile() async throws {
        let original = try Data(contentsOf: zip)
        XCTAssertEqual(setxattr(zip.path, "test.mark", "x", 1, 0, 0), 0)
        let inode = try manager.attributesOfItem(atPath: zip.path)[.systemFileNumber] as? Int
        let new = try write("n.txt", "n")
        try await change(.trash) { _ = try await $0.delete([self.inside("d/")]) }
        try await change(.copy) { _ = try await $0.copy([new], to: self.inside(), resolveConflict: { _ in .cancel }) }
        try await change(.change) { _ = try await $0.rename(self.inside("a.txt"), to: "z.txt") }
        var kind = await local.undoKind, now = try await names()
        XCTAssertEqual(kind, .change); XCTAssertEqual(now, ["n.txt", "z.txt"])
        let parents = try await local.undo(); now = try await names(); kind = await local.undoKind
        XCTAssertEqual(parents.map(\.path), [root.path]); XCTAssertEqual(now, ["a.txt", "n.txt"]); XCTAssertEqual(kind, .copy)
        _ = try await local.undo(); now = try await names(); kind = await local.undoKind
        XCTAssertEqual(now, ["a.txt"]); XCTAssertEqual(kind, .trash)
        _ = try await local.undo(); kind = await local.undoKind
        XCTAssertNil(kind)
        XCTAssertEqual(try Data(contentsOf: zip), original)
        XCTAssertEqual(try manager.attributesOfItem(atPath: zip.path)[.systemFileNumber] as? Int, inode)
        XCTAssertEqual(getxattr(zip.path, "test.mark", nil, 0, 0, 0), 1)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: root.path).sorted(), ["n.txt", "src", "t.zip"])
    }

    func testChangedElsewhereIsRefusedAndDoesNotHoldEarlierOnes() async throws {
        let source = try write("one/x.txt", "x"), there = root.appendingPathComponent("there")
        try manager.createDirectory(at: there, withIntermediateDirectories: false)
        _ = try await local.transfer(sources: [source], to: there, move: false, resolveConflict: { _ in .cancel })
        try await change(.trash) { _ = try await $0.delete([self.inside("a.txt")]) }
        _ = try await ArchiveService().add(urls: [source], to: zip)
        let meanwhile = try Data(contentsOf: zip)
        do { _ = try await local.undo(); XCTFail("Undid over another change") }
        catch let failure as LocalTransferFailure { XCTAssertEqual(failure.reason, .changed) }
        XCTAssertEqual(try Data(contentsOf: zip), meanwhile)
        _ = try await local.undo()
        XCTAssertFalse(manager.fileExists(atPath: there.appendingPathComponent("x.txt").path))
    }

    func testFollowsTheArchiveRenamedAndWaitsWhileItIsAway() async throws {
        try await change(.trash) { _ = try await $0.delete([self.inside("a.txt")]) }
        let folder = root.appendingPathComponent("moved"), away = folder.appendingPathComponent("u.zip")
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        try manager.moveItem(at: zip, to: away)
        do { _ = try await local.undo(); XCTFail("No ZIP there") } catch is LocalTransferFailure {}
        await local.renamed(zip, to: away)
        _ = try await local.undo()
        let now = try await names(away)
        XCTAssertEqual(now, ["a.txt", "d"])
    }

    func testEscapeAfterNewFolderLeavesNoTrace() async throws {
        let original = try Data(contentsOf: zip), journal = ArchiveJournal()
        let made = try await remote.recording(journal).makeFolder(in: inside(), named: "Nova")
        await local.record(journal, kind: .change, creating: made)
        var undone = try await local.undoCreation(of: inside("outra/"))
        XCTAssertFalse(undone)
        undone = try await local.undoCreation(of: made)
        let kind = await local.undoKind
        XCTAssertTrue(undone); XCTAssertNil(kind); XCTAssertEqual(try Data(contentsOf: zip), original)
    }

    func testKeptArchivesAreLimitedButTheLastOne() async throws {
        let tight = LocalTransferService(archiveBudget: 1)
        try await change(.change, in: tight) { _ = try await $0.rename(self.inside("a.txt"), to: "1.txt") }
        try await change(.change, in: tight) { _ = try await $0.rename(self.inside("1.txt"), to: "2.txt") }
        _ = try await tight.undo()
        let now = try await names(), kind = await tight.undoKind
        XCTAssertEqual(now, ["1.txt", "d"]); XCTAssertNil(kind)
    }

    func testAFailedChangeRecordsNothing() async throws {
        let journal = ArchiveJournal(), before = try Data(contentsOf: zip)
        let clash = try write("a.txt", "other")
        do { _ = try await remote.recording(journal).copy([clash], to: inside(), resolveConflict: { _ in .cancel }); XCTFail("Went on") }
        catch is RemoteTransferFailure {}
        await local.record(journal, kind: .copy)
        let kind = await local.undoKind
        XCTAssertNil(kind); XCTAssertEqual(try Data(contentsOf: zip), before)
    }

    // MARK: Moves between a ZIP and the disk

    /// A Trash of the test's own.
    private struct FolderTrash: StorageTrash {
        let folder: URL
        func trash(_ url: URL) async throws { _ = try await trashReturningURL(url) }
        func trashReturningURL(_ url: URL) async throws -> URL? {
            let target = folder.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
    }
    private func mover() throws -> ArchiveTransfers {
        var mover = ArchiveTransfers(remote: remote, local: local)
        let folder = root.appendingPathComponent("trash")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        mover.trash = FolderTrash(folder: folder)
        return mover
    }
    private func text(_ path: String) -> String? { try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }

    func testMoveInAndBackOut() async throws {
        let original = try Data(contentsOf: zip), mover = try mover()
        let sources = [try write("in/n.txt", "n"), try write("in/p/q.txt", "q").deletingLastPathComponent()], report = MoveReport(sources)
        let done = try await mover.moveIn(sources, to: inside("d/"), report: report, resolveConflict: { _ in .cancel })
        XCTAssertEqual(done, [inside("d/n.txt"), inside("d/p/")]); XCTAssertEqual(report.remaining, [])
        var now = try await names(nil, "/d"); let kind = await local.undoKind
        XCTAssertEqual(now, ["b.txt", "n.txt", "p"]); XCTAssertEqual(kind, .move)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: root.appendingPathComponent("in").path), [])
        _ = try await local.undo()
        XCTAssertEqual(try Data(contentsOf: zip), original)
        XCTAssertEqual(text("in/n.txt"), "n"); XCTAssertEqual(text("in/p/q.txt"), "q")

        let out = root.appendingPathComponent("out"); try manager.createDirectory(at: out, withIntermediateDirectories: false)
        try write("out/a.txt", "before")
        let leaving = [inside("a.txt"), inside("d/")], left = MoveReport(leaving)
        _ = try await mover.copyOut(leaving, to: out, move: true, report: left, resolveConflict: { _ in .replace })
        now = try await names()
        XCTAssertEqual(now, []); XCTAssertEqual(left.remaining, [])
        XCTAssertEqual(text("out/a.txt"), "a"); XCTAssertEqual(text("out/d/b.txt"), "b")
        _ = try await local.undo()
        XCTAssertEqual(try Data(contentsOf: zip), original)
        XCTAssertEqual(text("out/a.txt"), "before"); XCTAssertNil(text("out/d/b.txt"))
    }

    func testWhatIsSkippedStaysWhereItWas() async throws {
        let mover = try mover()
        // Into the ZIP: "d" has one file skipped and one copied; the folder stays whole.
        try write("in/d/b.txt", "mine"); try write("in/d/new.txt", "new")
        let link = root.appendingPathComponent("in/l"); try manager.createDirectory(at: link, withIntermediateDirectories: false)
        try manager.createSymbolicLink(atPath: link.appendingPathComponent("x").path, withDestinationPath: "/etc/hosts")
        let sources = ["in/d", "in/l"].map(root.appendingPathComponent), report = MoveReport(sources)
        do {
            _ = try await mover.moveIn(sources, to: inside(), report: report, resolveConflict: { $0.isDirectory ? .replace : .skip })
            XCTFail("The link was not reported")
        } catch let failure as RemoteTransferFailure { XCTAssertEqual(failure.reason, .skippedLinks) }
        XCTAssertEqual(report.remaining, sources)
        XCTAssertEqual(text("in/d/b.txt"), "mine"); XCTAssertEqual(text("in/d/new.txt"), "new")
        let inZip = try await names(nil, "/d")
        XCTAssertEqual(inZip, ["b.txt", "new.txt"])

        // Out of it: the same, for the folder of the ZIP.
        try write("out/d/b.txt", "there")
        let out = root.appendingPathComponent("out"), leaving = [inside("d/"), inside("a.txt")], left = MoveReport(leaving)
        _ = try await mover.copyOut(leaving, to: out, move: true, report: left, resolveConflict: { $0.isDirectory ? .replace : .skip })
        XCTAssertEqual(left.remaining, [inside("d/")])
        let now = try await names(), still = try await names(nil, "/d")
        XCTAssertEqual(now, ["d", "l"]); XCTAssertEqual(still, ["b.txt", "new.txt"])
        XCTAssertEqual(text("out/d/b.txt"), "there"); XCTAssertEqual(text("out/d/new.txt"), "new"); XCTAssertEqual(text("out/a.txt"), "a")
    }

    func testMoveInThatCannotBeWrittenOrTakenAwayLosesNothing() async throws {
        let mover = try mover(), original = try Data(contentsOf: zip)
        let file = try write("in/a.txt", "mine"), report = MoveReport([file])
        do { _ = try await mover.moveIn([file], to: inside(), report: report, resolveConflict: { _ in .cancel }); XCTFail("Went on") } catch is RemoteTransferFailure {}
        XCTAssertEqual(try Data(contentsOf: zip), original); XCTAssertEqual(text("in/a.txt"), "mine"); XCTAssertEqual(report.remaining, [file])
        // Locked by the person: refused before the ZIP is touched.
        XCTAssertEqual(lchflags(file.path, UInt32(UF_IMMUTABLE)), 0)
        do { _ = try await mover.moveIn([file], to: inside("d/"), resolveConflict: { _ in .cancel }); XCTFail("Moved a locked file") }
        catch let failure as LocalTransferFailure { XCTAssertEqual(failure.reason, .locked) }
        XCTAssertEqual(lchflags(file.path, 0), 0)
        XCTAssertEqual(try Data(contentsOf: zip), original)
        // Saved again while it was going in: the newer one stays.
        do {
            _ = try await mover.moveIn([file], to: inside(), report: report, resolveConflict: { _ in
                try? Data("newer".utf8).write(to: file); return .replace
            })
            XCTFail("Took away a file that changed")
        } catch let failure as LocalTransferFailure { XCTAssertEqual(failure.reason, .changed) }
        XCTAssertEqual(text("in/a.txt"), "newer"); XCTAssertEqual(report.remaining, [file])
    }

    func testMoveBetweenArchives() async throws {
        let other = root.appendingPathComponent("o.zip"), mover = try mover()
        _ = try await ArchiveService().compress(urls: [try write("o.txt", "o")], to: other)
        let first = try Data(contentsOf: zip), second = try Data(contentsOf: other)
        _ = try await mover.moveBetween([inside("d/")], to: inside("", of: other), resolveConflict: { _ in .cancel })
        let left = try await names(), there = try await names(other)
        XCTAssertEqual(left, ["a.txt"]); XCTAssertEqual(there, ["d", "o.txt"])
        _ = try await local.undo()
        XCTAssertEqual(try Data(contentsOf: zip), first); XCTAssertEqual(try Data(contentsOf: other), second)
    }

    func testCopiesOutKeepTheQuarantineAndCanBeUndone() async throws {
        let value = "0081;00000000;Safari;"
        XCTAssertEqual(setxattr(zip.path, "com.apple.quarantine", value, value.utf8.count, 0, 0), 0)
        let out = root.appendingPathComponent("out"); try manager.createDirectory(at: out, withIntermediateDirectories: false)
        _ = try await mover().copyOut([inside("a.txt"), inside("d/")], to: out, move: false, resolveConflict: { _ in .cancel })
        for path in ["a.txt", "d", "d/b.txt"] {
            XCTAssertGreaterThan(getxattr(out.appendingPathComponent(path).path, "com.apple.quarantine", nil, 0, 0, 0), 0, path)
        }
        _ = try await local.undo()
        let now = try await names()
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: out.path), []); XCTAssertEqual(now, ["a.txt", "d"])
    }

    // MARK: Files opened from a ZIP

    private func opened(_ key: String) async throws -> ArchiveOpenedCopy {
        let folder = root.appendingPathComponent("opened-" + UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        return try await .open(inside(key), to: folder.appendingPathComponent((key as NSString).lastPathComponent))
    }
    private func contents(_ key: String) async throws -> String {
        let file = root.appendingPathComponent("read-" + UUID().uuidString)
        try await ArchiveFileSystem(archive: zip).download(key, to: file, progress: nil)
        return try String(contentsOf: file, encoding: .utf8)
    }

    func testAnOpenedCopyGoesBackIntoTheZip() async throws {
        let original = try Data(contentsOf: zip)
        var copy = try await opened("d/b.txt")
        var changed = await copy.hasChanges(), current = await copy.isCurrent()
        XCTAssertFalse(changed); XCTAssertTrue(current)
        // Saved with nothing different: not asked about.
        try Data("b".utf8).write(to: copy.file, options: .atomic)
        changed = await copy.hasChanges(); XCTAssertFalse(changed)
        // As most apps save: another file in its place.
        try Data("edited".utf8).write(to: copy.file, options: .atomic)
        changed = await copy.hasChanges(); current = await copy.isCurrent()
        XCTAssertTrue(changed); XCTAssertFalse(current)
        let journal = ArchiveJournal()
        let written = try await copy.writeBack(journal: journal) { _ in XCTFail("Nothing to ask"); return .cancel }
        await local.record(journal, kind: .change)
        XCTAssertTrue(written)
        var now = try await contents("d/b.txt"); XCTAssertEqual(now, "edited")
        now = try await contents("a.txt"); XCTAssertEqual(now, "a")
        changed = await copy.hasChanges(); current = await copy.isCurrent()
        XCTAssertFalse(changed); XCTAssertTrue(current)
        // Again, with the ZIP changed elsewhere but not this file: still nothing to ask.
        _ = try await ArchiveService().add(urls: [try write("other.txt", "other")], to: zip)
        try Data("twice".utf8).write(to: copy.file)
        _ = try await copy.writeBack { _ in XCTFail("Nothing to ask"); return .cancel }
        now = try await contents("d/b.txt"); XCTAssertEqual(now, "twice")
        XCTAssertNotEqual(try Data(contentsOf: zip), original)
    }

    func testUndoOfAnUpdatePutsTheFormerFileBack() async throws {
        let original = try Data(contentsOf: zip)
        var copy = try await opened("a.txt")
        try Data("edited".utf8).write(to: copy.file)
        let journal = ArchiveJournal()
        _ = try await copy.writeBack(journal: journal) { _ in .cancel }
        await local.record(journal, kind: .change)
        _ = try await local.undo()
        XCTAssertEqual(try Data(contentsOf: zip), original)
        let current = await copy.isCurrent(); XCTAssertFalse(current)
    }

    func testAFileChangedInTheZipMeanwhileIsNotOverwrittenUnasked() async throws {
        var copy = try await opened("a.txt")
        try Data("mine".utf8).write(to: copy.file)
        _ = try await ArchiveService().add(urls: [try write("theirs/a.txt", "theirs")], to: zip)
        var written = try await copy.writeBack { _ in .skip }
        var now = try await contents("a.txt"), changed = await copy.hasChanges()
        XCTAssertFalse(written); XCTAssertEqual(now, "theirs"); XCTAssertFalse(changed)
        try Data("mine too".utf8).write(to: copy.file)
        do { _ = try await copy.writeBack { _ in .cancel }; XCTFail("Cancel is not an answer") } catch is CancellationError {}
        changed = await copy.hasChanges(); XCTAssertTrue(changed)
        written = try await copy.writeBack { _ in .keepBoth }
        now = try await contents("a.txt"); XCTAssertTrue(written); XCTAssertEqual(now, "theirs")
        now = try await contents("a (2).txt"); XCTAssertEqual(now, "mine too")
        XCTAssertEqual(copy.place, inside("a (2).txt"))
    }

    func testAnOpenedCopyFollowsRenamesAndSurvivesWhatIsGone() async throws {
        var copy = try await opened("d/b.txt")
        copy.renamed(inside("d/"), to: "e"); XCTAssertEqual(copy.place, inside("e/b.txt"))
        copy.renamed(inside("e/b.txt"), to: "c.txt"); XCTAssertEqual(copy.place, inside("e/c.txt"))
        copy.renamed(inside("e/c"), to: "x"); XCTAssertEqual(copy.place, inside("e/c.txt"))
        let other = zip.deletingLastPathComponent().appendingPathComponent("Other.zip")
        copy.renamed(zip, to: "Other.zip")
        XCTAssertEqual(copy.place, ArchiveLocation(archive: other, key: "e/c.txt").url)

        // Deleted from the ZIP: it goes back in. With its folder gone, or the ZIP, it stays outside.
        var gone = try await opened("a.txt"), lost = try await opened("d/b.txt")
        try Data("again".utf8).write(to: gone.file); try Data("lost".utf8).write(to: lost.file)
        let files = try await ArchiveFileSystem(archive: zip)
        try await files.delete("a.txt", recursive: false); try await files.delete("d", recursive: true); try await files.commit(progress: nil)
        let missing = await gone.isMissing(); XCTAssertTrue(missing)
        do { _ = try await gone.writeBack { _ in .cancel }; XCTFail("Added unasked") } catch {}
        _ = try await gone.writeBack(adding: true) { _ in .cancel }
        let now = try await contents("a.txt"); XCTAssertEqual(now, "again")
        let before = try Data(contentsOf: zip)
        do { _ = try await lost.writeBack(adding: true) { _ in .cancel }; XCTFail("Written without its folder") } catch {}
        XCTAssertEqual(try Data(contentsOf: zip), before)
        XCTAssertEqual(try String(contentsOf: lost.file, encoding: .utf8), "lost")
        lost.decline()
        let asked = await lost.hasChanges(); XCTAssertFalse(asked)
    }

    // MARK: What must not be lost

    func testUndoNeverTakesTheOnlyCopyOutOfTheZip() async throws {
        let sources = [try write("in/n.txt", "n"), try write("in/o.txt", "o")]
        _ = try await mover().moveIn(sources, to: inside(), resolveConflict: { _ in .cancel })
        let trash = root.appendingPathComponent("trash")
        for name in try manager.contentsOfDirectory(atPath: trash.path) { try manager.removeItem(at: trash.appendingPathComponent(name)) }
        do { _ = try await local.undo(); XCTFail("Undone without the originals") }
        catch let failure as LocalTransferFailure { XCTAssertEqual(failure.reason, .trashUnavailable) }
        do { _ = try await local.undo(); XCTFail("Undone the second time") }
        catch let failure as LocalTransferFailure { XCTAssertEqual(failure.reason, .undoUnavailable) }
        let now = try await names(); XCTAssertEqual(now, ["a.txt", "d", "n.txt", "o.txt"])
    }

    func testTheTrashWindowLeavesTheUndoOfAZipAlone() async throws {
        let original = try Data(contentsOf: zip)
        try await change(.trash) { _ = try await $0.delete([self.inside("a.txt")]) }
        await local.forgetTrash(location: root.appendingPathComponent("unrelated"))
        _ = try await local.undo()
        XCTAssertEqual(try Data(contentsOf: zip), original)
    }

    func testAMoveOutLeavesWhatAnotherProgramPutThere() async throws {
        let out = root.appendingPathComponent("out"); try write("out/a.txt", "before")
        let theirs = try write("theirs/a.txt", "theirs"), zip = zip!, report = MoveReport([inside("a.txt")])
        do {
            _ = try await mover().copyOut([inside("a.txt")], to: out, move: true, report: report, resolveConflict: { _ in
                _ = try? await ArchiveService().add(urls: [theirs], to: zip); return .replace
            })
            XCTFail("Taken away unread")
        } catch {}
        let now = try await contents("a.txt")
        XCTAssertEqual(now, "theirs"); XCTAssertEqual(text("out/a.txt"), "a"); XCTAssertEqual(report.remaining, [inside("a.txt")])
        _ = try await local.undo()
        XCTAssertEqual(text("out/a.txt"), "before")
    }

    /// exFAT has no owners, permissions or hard links.
    func testChangesAndUndoOnExFAT() async throws {
        func disk(_ arguments: [String]) throws {
            let task = Process(); task.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil"); task.arguments = arguments
            task.standardInput = FileHandle.nullDevice; task.standardOutput = FileHandle.nullDevice; task.standardError = FileHandle.nullDevice
            try task.run(); task.waitUntilExit()
            guard task.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
        let image = root.appendingPathComponent("disk.dmg"), volume = root.appendingPathComponent("volume")
        try manager.createDirectory(at: volume, withIntermediateDirectories: false)
        try disk(["create", "-size", "20m", "-fs", "ExFAT", "-volname", "ZipUndo", image.path])
        try disk(["attach", image.path, "-nobrowse", "-mountpoint", volume.path])
        defer { try? disk(["detach", volume.path, "-force"]) }
        let there = volume.appendingPathComponent("t.zip")
        try manager.copyItem(at: zip, to: there)
        let original = try Data(contentsOf: there)
        try await change(.trash) { _ = try await $0.delete([self.inside("a.txt", of: there)]) }
        try await change(.change) { _ = try await $0.rename(self.inside("d/", of: there), to: "e") }
        var now = try await names(there); XCTAssertEqual(now, ["e"])
        _ = try await local.undo(); now = try await names(there); XCTAssertEqual(now, ["d"])
        _ = try await local.undo()
        XCTAssertEqual(try Data(contentsOf: there), original)
    }

    func testWhatACheckFoundDoesNotUndoARename() async throws {
        var copy = try await opened("a.txt"), checked = copy
        try Data("edited".utf8).write(to: copy.file)
        checked.decline()
        copy.renamed(inside("a.txt"), to: "z.txt")
        copy.learn(from: checked)
        let asked = await copy.hasChanges()
        XCTAssertEqual(copy.place, inside("z.txt")); XCTAssertFalse(asked)
    }
}
