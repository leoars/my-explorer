// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import ExplorerCore

final class FileAliasTests: XCTestCase {
    private var root: URL!
    private let format = "%@ - Shortcut"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FileAlias-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Folder"), withIntermediateDirectories: true)
        try Data("original".utf8).write(to: root.appendingPathComponent("Report.pdf"))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func isAlias(_ url: URL) -> Bool { (try? url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile) == true }

    func testShortcutToAFileResolvesAndLeavesTheOriginal() throws {
        let original = root.appendingPathComponent("Report.pdf")
        let alias = try FileAlias.makeAlias(of: original, format: format)
        XCTAssertEqual(alias.lastPathComponent, "Report - Shortcut.pdf")
        XCTAssertTrue(isAlias(alias))
        XCTAssertEqual(FileAlias.resolve(alias).normalized, .file(original.resolvingSymlinksInPath()))
        XCTAssertEqual(try Data(contentsOf: original), Data("original".utf8))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".myexplorer-alias-") })
    }

    func testShortcutToAFolderHasNoExtensionAndResolvesToTheFolder() throws {
        let folder = root.appendingPathComponent("Folder")
        let alias = try FileAlias.makeAlias(of: folder, format: format)
        XCTAssertEqual(alias.lastPathComponent, "Folder - Shortcut")
        XCTAssertTrue(isAlias(alias))
        guard case .folder(let target) = FileAlias.resolve(alias) else { return XCTFail("not a folder") }
        XCTAssertEqual(target.resolvingSymlinksInPath().path, folder.resolvingSymlinksInPath().path)
    }

    func testANameInUseGetsANumber() throws {
        let original = root.appendingPathComponent("Report.pdf")
        let first = try FileAlias.makeAlias(of: original, format: format)
        let second = try FileAlias.makeAlias(of: original, format: format)
        XCTAssertEqual(second.lastPathComponent, "Report - Shortcut (2).pdf")
        XCTAssertTrue(isAlias(first) && isAlias(second))
    }

    func testAFolderWithADotKeepsItsNameWhenNumbered() throws {
        let folder = root.appendingPathComponent("v1.2")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertEqual(try FileAlias.makeAlias(of: folder, format: format).lastPathComponent, "v1.2 - Shortcut")
        XCTAssertEqual(try FileAlias.makeAlias(of: folder, format: format).lastPathComponent, "v1.2 - Shortcut (2)")
    }

    func testAFormatWithoutAPlaceholderDoesNotCrash() {
        XCTAssertEqual(FileAlias.aliasName(for: root.appendingPathComponent("Report.pdf"), format: "Shortcut %d"), "Shortcut %d.pdf")
    }

    func testAShortcutWhoseOriginalIsGoneIsBroken() throws {
        let original = root.appendingPathComponent("Gone.txt")
        try Data().write(to: original)
        let alias = try FileAlias.makeAlias(of: original, format: format)
        try FileManager.default.removeItem(at: original)
        XCTAssertEqual(FileAlias.resolve(alias), .broken)
    }

    func testRemoteItemsAreRefused() {
        XCTAssertThrowsError(try FileAlias.makeAlias(of: URL(string: "s3://bucket/key")!, format: format)) {
            XCTAssertEqual($0 as? FileAlias.Failure, FileAlias.Failure(.notLocal))
        }
        XCTAssertEqual(FileAlias.resolve(URL(string: "s3://bucket/key")!), .broken)
    }
}

private extension FileAlias.Target {
    /// Paths compared after resolving /private and similar links.
    var normalized: FileAlias.Target {
        switch self {
        case .file(let url): .file(url.resolvingSymlinksInPath())
        case .folder(let url): .folder(url.resolvingSymlinksInPath())
        case .broken: .broken
        }
    }
}
