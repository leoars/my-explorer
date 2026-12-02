// SPDX-License-Identifier: Apache-2.0
import ExplorerCore
import Foundation
import XCTest

final class FinderTagColorTests: XCTestCase {
    private var file: URL!
    override func setUpWithError() throws {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("tags-\(UUID().uuidString).txt")
        try Data().write(to: file)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: file) }

    private func setRaw(_ strings: [String]) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: strings, format: .binary, options: 0)
        let result = data.withUnsafeBytes { setxattr(file.path, FinderTags.attribute, $0.baseAddress, data.count, 0, XATTR_NOFOLLOW) }
        XCTAssertEqual(result, 0)
    }
    private func raw() -> [String] {
        let size = getxattr(file.path, FinderTags.attribute, nil, 0, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return [] }
        var data = Data(count: size)
        _ = data.withUnsafeMutableBytes { getxattr(file.path, FinderTags.attribute, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String] ?? []
    }

    func testReadsColoursAndNamesWithNewlines() throws {
        try setRaw(["Projeto\n4", "Vermelho\n6", "Sem cor\n0", "Linha\ncom quebra\n2", "Antiga"])
        XCTAssertEqual(try FinderTags.readDetailed(file), [
            FinderTag(name: "Projeto", color: .blue), FinderTag(name: "Vermelho", color: .red),
            FinderTag(name: "Sem cor"), FinderTag(name: "Linha\ncom quebra", color: .green), FinderTag(name: "Antiga")
        ])
        XCTAssertEqual(try FinderTags.read(file), ["Projeto", "Vermelho", "Sem cor", "Linha\ncom quebra", "Antiga"])
    }

    func testNoAttributeOrAnUnreadableOne() throws {
        XCTAssertEqual(try FinderTags.readDetailed(file), [])
        let junk = Data("not a plist".utf8)
        _ = junk.withUnsafeBytes { setxattr(file.path, FinderTags.attribute, $0.baseAddress, junk.count, 0, XATTR_NOFOLLOW) }
        XCTAssertEqual(try FinderTags.readDetailed(file), [])
        XCTAssertEqual(FinderTags.decode(Data()), [])
    }

    /// Before, writing the names took every colour off ("Projeto\n0").
    func testAddingAndRemovingKeepsTheOtherColours() throws {
        try setRaw(["Projeto\n4", "Vermelho\n6"])
        try FinderTags.change("Terceira", add: true, at: file)
        XCTAssertEqual(raw(), ["Projeto\n4", "Vermelho\n6", "Terceira\n0"])
        try FinderTags.change("verde", add: true, at: file, color: .green)
        XCTAssertEqual(raw().last, "verde\n2")
        try FinderTags.change("terceira", add: false, at: file)
        try FinderTags.change("PROJETO", add: true, at: file)
        XCTAssertEqual(raw(), ["Projeto\n4", "Vermelho\n6", "verde\n2"])
        for name in ["Projeto", "Vermelho", "verde"] { try FinderTags.change(name, add: false, at: file) }
        XCTAssertEqual(getxattr(file.path, FinderTags.attribute, nil, 0, 0, XATTR_NOFOLLOW), -1)
        XCTAssertEqual(try FinderTags.read(file), [])
        // The system still reads the names written this way.
        try FinderTags.change("Azul", add: true, at: file, color: .blue)
        XCTAssertEqual(try URL(fileURLWithPath: file.path).resourceValues(forKeys: [.tagNamesKey]).tagNames, ["Azul"])
        XCTAssertThrowsError(try FinderTags.change("a\nb", add: true, at: file))
    }

    @MainActor
    func testSeenTagsJoinKeepTheLatestColourLimitAndRemove() throws {
        let suite = "SeenTagsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let seen = SeenTags(defaults: defaults)
        seen.record([FinderTag(name: "Projeto", color: .blue), FinderTag(name: "Vermelho", color: .red), FinderTag(name: "Casa")],
                    excluding: ["vermelho"])
        XCTAssertEqual(seen.tags, [FinderTag(name: "Projeto", color: .blue), FinderTag(name: "Casa")])
        seen.record([FinderTag(name: "projeto"), FinderTag(name: "CASA", color: .green)])
        XCTAssertEqual(seen.tags, [FinderTag(name: "Projeto", color: .blue), FinderTag(name: "Casa", color: .green)])
        XCTAssertEqual(seen.color(of: "casa"), .green)
        XCTAssertEqual(seen.color(of: "nada"), .none)
        // Reading the same again writes nothing and tells no one.
        var notices = 0
        let token = NotificationCenter.default.addObserver(forName: SeenTags.changed, object: nil, queue: nil) { _ in notices += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        seen.record([FinderTag(name: "Projeto", color: .blue)])
        XCTAssertEqual(notices, 0)
        seen.record((0..<SeenTags.limit).map { FinderTag(name: "t\($0)") })
        XCTAssertEqual(seen.tags.count, SeenTags.limit)
        XCTAssertFalse(seen.tags.contains { $0.name == "Projeto" })
        XCTAssertEqual(seen.tags.last?.name, "t\(SeenTags.limit - 1)")
        seen.remove("T5")
        XCTAssertFalse(seen.tags.contains { $0.name == "t5" })
        XCTAssertEqual(SeenTags(defaults: defaults).tags.count, SeenTags.limit - 1)
    }
}
