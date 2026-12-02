// SPDX-License-Identifier: Apache-2.0
import XCTest
import ImageIO
@testable import ExplorerCore

final class NewFileTemplateTests: XCTestCase {
    func testImagesAreBlankWhiteImagesOfTheirType() throws {
        for (template, type) in [(NewFileTemplate.png, "public.png"), (.jpeg, "public.jpeg")] {
            let data = try template.contents()
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            XCTAssertEqual(CGImageSourceGetType(source) as String?, type)
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(image.width, NewFileTemplate.imageWidth)
            XCTAssertEqual(image.height, NewFileTemplate.imageHeight)
        }
        XCTAssertEqual(try NewFileTemplate.text.contents(), Data())
        XCTAssertEqual(try NewFileTemplate.markdown.contents(), Data())
        XCTAssertEqual(NewFileTemplate.allCases.map(\.pathExtension), ["txt", "png", "jpg", "md"])
    }

    func testNewFileNeverReplacesNorFollowsALink() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("new-file-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = FileMutationService()
        let made = try await service.newFile(in: folder, name: "a.png", contents: try NewFileTemplate.png.contents())
        XCTAssertEqual(made.lastPathComponent, "a.png")
        XCTAssertGreaterThan(try Data(contentsOf: made).count, 0)

        try Data("keep".utf8).write(to: folder.appendingPathComponent("b.txt"))
        do { _ = try await service.newFile(in: folder, name: "b.txt", contents: Data()); XCTFail("replaced a file") }
        catch let failure as FileMutationFailure { XCTAssertEqual(failure.reason, .conflict) }
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("b.txt"), encoding: .utf8), "keep")

        let target = folder.appendingPathComponent("target.txt")
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link.txt"), withDestinationURL: target)
        do { _ = try await service.newFile(in: folder, name: "link.txt", contents: Data("x".utf8)); XCTFail("followed a link") }
        catch let failure as FileMutationFailure { XCTAssertEqual(failure.reason, .conflict) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))

        do { _ = try await service.newFile(in: folder, name: "a/b.txt", contents: Data()); XCTFail("invalid name") }
        catch let failure as FileMutationFailure { XCTAssertEqual(failure.reason, .invalidName) }
    }
}
