// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import ExplorerCore

final class BatchRenameTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("BatchRename-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func make(_ names: [String]) throws -> [URL] {
        try names.map { name in
            let url = root.appendingPathComponent(name)
            if name.hasSuffix("/") { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
            else { try Data(name.utf8).write(to: url) }
            return url
        }
    }
    private func listing() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() }
    private func plan(_ urls: [URL], _ rule: BatchRenameRule) throws -> BatchRenamePlan {
        BatchRenamePlan.make(urls, rule: rule, names: try listing())
    }

    func testTheThreeRulesKeepTheExtension() {
        let url = URL(fileURLWithPath: "/x/Holiday photo.jpeg")
        XCTAssertEqual(BatchRename.newName(for: url, index: 0, rule: .replace(find: "photo", with: "pic", caseSensitive: true), isFolder: false), "Holiday pic.jpeg")
        XCTAssertEqual(BatchRename.newName(for: url, index: 0, rule: .replace(find: "PHOTO", with: "pic", caseSensitive: true), isFolder: false), "Holiday photo.jpeg")
        XCTAssertEqual(BatchRename.newName(for: url, index: 0, rule: .replace(find: "PHOTO", with: "pic", caseSensitive: false), isFolder: false), "Holiday pic.jpeg")
        XCTAssertEqual(BatchRename.newName(for: url, index: 0, rule: .add(text: "2026 ", position: .before), isFolder: false), "2026 Holiday photo.jpeg")
        XCTAssertEqual(BatchRename.newName(for: url, index: 0, rule: .add(text: " (edited)", position: .after), isFolder: false), "Holiday photo (edited).jpeg")
        XCTAssertEqual(BatchRename.newName(for: url, index: 2, rule: .format(base: "Trip", start: 1), isFolder: false), "Trip (3).jpeg")
    }

    func testFoldersHiddenFilesAndNamesWithoutExtension() {
        let rule = BatchRenameRule.add(text: "-old", position: .after)
        XCTAssertEqual(BatchRename.newName(for: URL(fileURLWithPath: "/x/v1.2"), index: 0, rule: rule, isFolder: true), "v1.2-old")
        XCTAssertEqual(BatchRename.newName(for: URL(fileURLWithPath: "/x/.bashrc"), index: 0, rule: rule, isFolder: false), ".bashrc-old")
        XCTAssertEqual(BatchRename.newName(for: URL(fileURLWithPath: "/x/README"), index: 0, rule: rule, isFolder: false), "README-old")
        XCTAssertEqual(BatchRename.newName(for: URL(fileURLWithPath: "/x/Tool.app"), index: 0, rule: rule, isFolder: false), "Tool-old.app")
    }

    func testFormatNumbersInTheOrderGivenAndRuns() throws {
        let urls = try make(["c.txt", "a.txt", "b.png"])
        let plan = try plan(urls, .format(base: "Item", start: 1))
        XCTAssertTrue(plan.canRun)
        XCTAssertEqual(plan.changes.map(\.name), ["Item (1).txt", "Item (2).txt", "Item (3).png"])
        let result = try BatchRename.run(plan)
        XCTAssertEqual(result.map(\.lastPathComponent), ["Item (1).txt", "Item (2).txt", "Item (3).png"])
        XCTAssertEqual(try listing(), ["Item (1).txt", "Item (2).txt", "Item (3).png"])
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Item (1).txt"), encoding: .utf8), "c.txt")
    }

    func testCrossingNamesAndCaseOnlyChangesRun() throws {
        let urls = try make(["a.txt", "b.txt"])
        // a → b and b → a, through the hidden names.
        let swapped = BatchRenamePlan(changes: [.init(source: urls[0], name: "b.txt"), .init(source: urls[1], name: "a.txt")], problems: [])
        _ = try BatchRename.run(swapped)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "b.txt")
        let upper = try plan([root.appendingPathComponent("a.txt"), root.appendingPathComponent("b.txt")],
                             .replace(find: "", with: "", caseSensitive: true))
        XCTAssertFalse(upper.canRun) // nothing changes
        let cased = BatchRenamePlan(changes: [.init(source: root.appendingPathComponent("a.txt"), name: "A.txt")], problems: [])
        _ = try BatchRename.run(cased)
        XCTAssertEqual(try listing(), ["A.txt", "b.txt"])
    }

    func testProblemsStopThePlan() throws {
        let urls = try make(["one.txt", "two.txt", "keep.txt"])
        let clash = try plan(Array(urls.prefix(2)), .format(base: "keep", start: 1))
        XCTAssertTrue(clash.canRun) // "keep (1).txt" is free
        let outside = try plan([urls[0]], .replace(find: "one", with: "KEEP", caseSensitive: true))
        XCTAssertEqual(outside.problems, [.exists("KEEP.txt")])
        XCTAssertFalse(outside.canRun)
        let same = try plan(Array(urls.prefix(2)), .replace(find: "one", with: "two", caseSensitive: true))
        XCTAssertEqual(same.problems, [.duplicate("two.txt")])
        XCTAssertEqual(same.rows.map(\.problem), [.duplicate("two.txt"), .duplicate("two.txt")])
        let invalid = try plan([urls[0]], .replace(find: "one", with: "a/b", caseSensitive: true))
        XCTAssertEqual(invalid.problems, [.invalidName("a/b.txt")])
        let empty = try plan([urls[0]], .replace(find: "one", with: "", caseSensitive: true))
        XCTAssertTrue(empty.canRun) // ".txt" is a valid name, only hidden
        XCTAssertEqual(empty.warnings, [.becomesHidden(".txt")])
        let long = try plan([urls[0]], .add(text: String(repeating: "x", count: 252), position: .after))
        XCTAssertEqual(long.problems, [.tooLong("one" + String(repeating: "x", count: 252) + ".txt")])
        let mixed = BatchRenamePlan.make([urls[0], URL(fileURLWithPath: "/elsewhere/x")], rule: .add(text: "x", position: .after), names: [])
        XCTAssertEqual(mixed.problems, [.severalFolders])
        XCTAssertThrowsError(try BatchRename.run(outside))
        XCTAssertEqual(try listing(), ["keep.txt", "one.txt", "two.txt"])
    }

    /// The second step fails, and one original name cannot be taken back: the error names the item
    /// left with its hidden name instead of leaving it out of sight in silence.
    func testAnItemThatCannotGoBackIsReported() throws {
        let urls = try make(["a.txt", "b.txt"])
        let plan = BatchRenamePlan(changes: [.init(source: urls[0], name: "x.txt"), .init(source: urls[1], name: "y.txt")], problems: [])
        func move(_ from: URL, _ to: URL) throws {
            if to.lastPathComponent == "y.txt" || to.lastPathComponent == "a.txt" { throw FileMutationFailure(.conflict) }
            guard renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 else { throw FileMutationFailure(.io) }
        }
        XCTAssertThrowsError(try BatchRename.run(plan, move: move)) { error in
            let stranded = (error as? BatchRenameFailure)?.stranded ?? []
            XCTAssertEqual(stranded.count, 1)
            XCTAssertTrue(stranded.first?.lastPathComponent.hasPrefix(".myexplorer-rename-") == true)
        }
        // b went back; a is the stranded one.
        XCTAssertTrue(try listing().contains("b.txt"))
        XCTAssertFalse(try listing().contains("a.txt"))
    }

    func testAFailureHalfwayPutsEverythingBack() throws {
        let urls = try make(["a.txt", "b.txt", "c.txt"])
        let plan = try plan(urls, .add(text: "-new", position: .after))
        // The last item disappears between the plan and the run.
        try FileManager.default.removeItem(at: urls[2])
        XCTAssertThrowsError(try BatchRename.run(plan))
        XCTAssertEqual(try listing(), ["a.txt", "b.txt"])
        // A name taken in the meantime: the second step fails and the first is undone.
        let again = try self.plan(Array(urls.prefix(2)), .add(text: "-new", position: .after))
        try Data().write(to: root.appendingPathComponent("b-new.txt"))
        XCTAssertThrowsError(try BatchRename.run(again))
        XCTAssertEqual(try listing(), ["a.txt", "b-new.txt", "b.txt"])
    }
}
