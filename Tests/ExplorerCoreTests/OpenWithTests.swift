// SPDX-License-Identifier: Apache-2.0
import ExplorerCore
import UniformTypeIdentifiers
import XCTest

final class OpenWithTests: XCTestCase {
    private func app(_ name: String, _ id: String?, at folder: String = "/Applications") -> OpenWithApp {
        OpenWithApp(url: URL(fileURLWithPath: "\(folder)/\(name).app"), bundleIdentifier: id, name: name)
    }

    func testOnlyAppsThatOpenEveryFileDefaultFirstThenAlphabetical() {
        let text = app("TextEdit", "com.apple.TextEdit", at: "/System/Applications")
        let bbedit = app("BBEdit", "com.barebones.bbedit")
        let zed = app("Zed", "dev.zed.Zed")
        let preview = app("Preview", "com.apple.Preview", at: "/System/Applications")
        let result = OpenWithChoices.make(perFile: [[zed, text, bbedit, preview], [bbedit, text, zed]], defaults: [text, text])
        XCTAssertEqual(result.defaultApp, text)
        XCTAssertEqual(result.others.map(\.name), ["BBEdit", "Zed"])
    }

    func testNoDefaultWhenTheFilesDisagree() {
        let text = app("TextEdit", "com.apple.TextEdit")
        let bbedit = app("BBEdit", "com.barebones.bbedit")
        let result = OpenWithChoices.make(perFile: [[text, bbedit], [text, bbedit]], defaults: [text, bbedit])
        XCTAssertNil(result.defaultApp)
        XCTAssertEqual(result.others.map(\.name), ["BBEdit", "TextEdit"])
        XCTAssertNil(OpenWithChoices.make(perFile: [[text], [text]], defaults: [text, nil]).defaultApp)
    }

    func testOneEntryPerBundleIdentifierPreferringApplications() {
        let elsewhere = app("BBEdit", "com.barebones.bbedit", at: "/Users/me/Downloads")
        let installed = app("BBEdit", "com.barebones.bbedit")
        let other = app("BBEdit", "COM.BAREBONES.BBEDIT", at: "/Volumes/Disk/Applications")
        let result = OpenWithChoices.make(perFile: [[elsewhere, installed, other]], defaults: [nil])
        XCTAssertEqual(result.others, [installed])
        // The default keeps the preferred copy too.
        XCTAssertEqual(OpenWithChoices.make(perFile: [[elsewhere, installed]], defaults: [elsewhere]).defaultApp, installed)
    }

    func testAppsWithoutIdentifierAreTheirPathAndExclusionsApply() {
        let a = app("Tool", nil, at: "/Applications")
        let b = app("Tool", nil, at: "/Users/me/Applications")
        let me = app("My Explorer", "local.myexplorer.browser")
        let result = OpenWithChoices.make(perFile: [[a, b, me]], defaults: [me], excluding: ["local.myexplorer.browser"])
        XCTAssertNil(result.defaultApp)
        XCTAssertEqual(result.others.map(\.url.path), ["/Applications/Tool.app", "/Users/me/Applications/Tool.app"])
        XCTAssertEqual(OpenWithChoices.make(perFile: [], defaults: []), .init())
    }

    func testSharedContentTypeAndExtension() {
        let urls = ["/a/one.TXT", "/b/two.txt"].map { URL(fileURLWithPath: $0) }
        XCTAssertEqual(OpenWithChoices.sharedContentType(urls) { _ in .plainText }, .plainText)
        XCTAssertNil(OpenWithChoices.sharedContentType(urls) { $0.lastPathComponent == "one.TXT" ? .plainText : .pdf })
        XCTAssertNil(OpenWithChoices.sharedContentType(urls) { _ in nil })
        XCTAssertNil(OpenWithChoices.sharedContentType([URL(fileURLWithPath: "/x")]) { _ in .folder })
        XCTAssertNil(OpenWithChoices.sharedContentType([URL(fileURLWithPath: "/x.app")]) { _ in .applicationBundle })
        XCTAssertNil(OpenWithChoices.sharedContentType([]))
        XCTAssertEqual(OpenWithChoices.sharedExtension(urls), "txt")
        XCTAssertNil(OpenWithChoices.sharedExtension(urls + [URL(fileURLWithPath: "/c/three.md")]))
        XCTAssertNil(OpenWithChoices.sharedExtension([URL(fileURLWithPath: "/c/README")]))
    }

    func testRealTypeOfAnUnknownExtensionIsDynamic() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("sample.myexplorertest")
        try Data().write(to: file)
        let type = try XCTUnwrap(OpenWithChoices.sharedContentType([file]))
        XCTAssertTrue(type.isDynamic)
        XCTAssertEqual(type, UTType(filenameExtension: "myexplorertest"))
    }

    func testInMemorySettingRecordsAndRefuses() async throws {
        let text = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        let setting = InMemoryDefaultApplications()
        XCTAssertNil(setting.defaultApplication(for: .plainText))
        try await setting.setDefaultApplication(text, for: .plainText)
        XCTAssertEqual(setting.defaultApplication(for: .plainText), text)
        XCTAssertEqual(setting.changes.count, 1)
        setting.refusal = CocoaError(.featureUnsupported)
        do { try await setting.setDefaultApplication(text, for: .pdf); XCTFail("should refuse") } catch {}
        XCTAssertNil(setting.defaultApplication(for: .pdf))
        XCTAssertEqual(setting.changes.count, 1)
    }
}
