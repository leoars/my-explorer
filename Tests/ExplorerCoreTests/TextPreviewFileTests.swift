// SPDX-License-Identifier: Apache-2.0
import XCTest
@testable import ExplorerCore

final class TextPreviewFileTests: XCTestCase {
    private func kind(_ name: String) -> TextPreviewKind? { TextPreviewFile.kind(of: URL(fileURLWithPath: "/tmp/fixture/" + name)) }

    func testKindsByName() {
        XCTAssertEqual(kind("data.json"), .json(lines: false))
        XCTAssertEqual(kind("MAP.GEOJSON"), .json(lines: false))
        XCTAssertEqual(kind("events.jsonl"), .json(lines: true))
        XCTAssertEqual(kind("events.ndjson"), .json(lines: true))
        XCTAssertEqual(kind("index.html"), .html)
        XCTAssertEqual(kind("index.HTM"), .html)
        XCTAssertEqual(kind("page.xhtml"), .html)
        for (name, language) in [("a.yaml", "yaml"), ("a.yml", "yml"), ("a.toml", "toml"), ("a.ini", "ini"), ("a.conf", "conf"),
                                 ("a.go", "go"), ("a.rs", "rs"), ("a.kt", "kt"), ("a.cs", "cs"), ("a.dart", "dart"), ("a.lua", "lua"),
                                 ("a.ps1", "ps1"), ("a.vue", "vue"), ("a.scss", "scss"), ("a.css", "css"), ("a.swift", "swift"),
                                 ("a.ts", "ts"), ("a.tsx", "tsx"), ("a.mts", "typescript"), ("a.jsonc", "jsonc"), ("a.xml", "xml"),
                                 ("a.tf", "toml"), ("a.zsh", "shell"), ("a.properties", "toml"),
                                 ("Dockerfile", "dockerfile"), ("Makefile", "makefile"), (".gitignore", "toml"),
                                 (".env", "toml"), (".env.production", "toml"), (".zshrc", "shell")] {
            XCTAssertEqual(kind(name), .code(language: language), name)
            XCTAssertNotNil(CodeHighlighter.language(named: language), name)
        }
    }

    func testWhatIsLeftToTheOtherPreviews() {
        // Markdown, images, tables, archives and unknown types keep their own way.
        for name in ["a.svg", "a.txt", "a.log", "a.csv", "a.pdf", "a.png", "a.zip", "a.mp4", "README", "a.unknown", "a.md"] {
            XCTAssertNil(kind(name), name)
        }
    }

    func testTransportStreamIsToldFromTypeScript() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TextPreview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func write(_ name: String, _ data: Data) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try data.write(to: url)
            return url
        }
        var packets = Data(repeating: 0xFF, count: 188 * 3)
        for offset in stride(from: 0, to: packets.count, by: 188) { packets[offset] = 0x47 }
        var timed = Data(repeating: 0, count: 192 * 3)
        for offset in stride(from: 4, to: timed.count, by: 192) { timed[offset] = 0x47 }
        // "G" is 0x47: source that starts with it is still source.
        let source = Data(("Generic<T> // \n" + String(repeating: "export const value = 1\n", count: 40)).utf8)

        XCTAssertTrue(TextPreviewFile.isTransportStream(try write("video.ts", packets)))
        XCTAssertTrue(TextPreviewFile.isTransportStream(try write("video.m2ts", timed)))
        XCTAssertFalse(TextPreviewFile.isTransportStream(try write("source.ts", source)))
        XCTAssertFalse(TextPreviewFile.isTransportStream(try write("short.ts", Data([0x47]))))
        // A "G" where the first two packets would start, and none where the third would.
        var twice = Data(("G" + String(repeating: "a", count: 187) + "G" + String(repeating: "b", count: 400)).utf8)
        XCTAssertFalse(TextPreviewFile.isTransportStream(try write("twice.ts", twice)))
        twice[376] = 0x47
        XCTAssertTrue(TextPreviewFile.isTransportStream(try write("thrice.ts", twice)))
        XCTAssertTrue(TextPreviewFile.isTransportStream(try write("two.ts", packets.prefix(376))))
        var timedTwice = timed + Data(repeating: 0, count: 192)
        timedTwice[388] = 0
        XCTAssertFalse(TextPreviewFile.isTransportStream(try write("timed-twice.m2ts", timedTwice)))
        XCTAssertFalse(TextPreviewFile.isTransportStream(try write("empty.ts", Data())))
        XCTAssertFalse(TextPreviewFile.isTransportStream(folder.appendingPathComponent("missing.ts")))
        XCTAssertFalse(TextPreviewFile.isTransportStream(folder))
        XCTAssertTrue(TextPreviewFile.mayBeTransportStream(URL(fileURLWithPath: "/tmp/a.TS")))
        XCTAssertFalse(TextPreviewFile.mayBeTransportStream(URL(fileURLWithPath: "/tmp/a.tsx")))
    }

    func testFormatsWithoutChangingValuesOrOrder() {
        let text = "{\"z\":1,\"a\":[1.50,-0,2e10,true,false,null,\"x\\u00e9\\n\\\"q\\\" { } [ ] , :\"],\"empty\":{},\"none\":[ ],\"deep\":{\"k\":{\"v\":\"é😀\"}}}"
        let expected = """
        {
          "z": 1,
          "a": [
            1.50,
            -0,
            2e10,
            true,
            false,
            null,
            "x\\u00e9\\n\\"q\\" { } [ ] , :"
          ],
          "empty": {},
          "none": [],
          "deep": {
            "k": {
              "v": "é😀"
            }
          }
        }
        """
        XCTAssertEqual(JSONFormatter.format(text), .formatted(expected))
        // Already laid out, with other white space: the same result.
        XCTAssertEqual(JSONFormatter.format("\r\n\t " + expected.replacingOccurrences(of: "\n", with: "\r\n   ") + "\n\n"), .formatted(expected))
        for scalar in ["1", "-12.5E-3", "\"text\"", "true", "null", "[]", "{}"] {
            XCTAssertEqual(JSONFormatter.format(" \(scalar) \n"), .formatted(scalar), scalar)
        }
    }

    func testReportsWhereTheTextStopsBeingJSON() {
        XCTAssertEqual(JSONFormatter.format(""), .invalid(line: 1))
        XCTAssertEqual(JSONFormatter.format("   \n\n"), .invalid(line: 3))
        XCTAssertEqual(JSONFormatter.format("{\n  \"a\": 1,\n  \"b\": oops\n}"), .invalid(line: 3))
        XCTAssertEqual(JSONFormatter.format("{\"a\": 1}\n{\"b\": 2}"), .invalid(line: 2))
        for text in ["{\"a\":1,}", "[1,]", "{a:1}", "{'a':1}", "[1 2]", "{\"a\" 1}", "01", "1.", ".5", "+1", "1e", "-", "tru", "nul", "NaN",
                     "\"open", "\"bad \\x escape\"", "\"\\u12G4\"", "\"tab\there\"", "[", "{", "{\"a\":", "// comment\n{}", "{} x"] {
            guard case .invalid = JSONFormatter.format(text) else { XCTFail("Accepted: \(text)"); continue }
        }
    }

    func testDepthAndSizeAreBounded() {
        let allowed = String(repeating: "[", count: JSONFormatter.maximumDepth) + String(repeating: "]", count: JSONFormatter.maximumDepth)
        guard case .formatted = JSONFormatter.format(allowed) else { return XCTFail("The deepest allowed nesting was refused") }
        let deep = String(repeating: "[", count: 100_000)
        guard case .invalid = JSONFormatter.format(deep) else { return XCTFail("Unbounded nesting") }
        let wide = "[" + Array(repeating: "1", count: 1000).joined(separator: ",") + "]"
        XCTAssertEqual(JSONFormatter.format(wide, outputLimit: 500), .tooLarge)
        guard case .formatted(let text) = JSONFormatter.format(wide, outputLimit: 6000) else { return XCTFail("Within the limit") }
        XCTAssertLessThanOrEqual(text.utf8.count, 6000)
        XCTAssertEqual(JSONFormatter.format("\"" + String(repeating: "a", count: 600) + "\"", outputLimit: 500), .tooLarge)
    }

    func testJSONLines() {
        XCTAssertEqual(JSONFormatter.format("{\"a\":1}\n\n  [1,2]  \r\n3\n", lines: true),
                       .formatted("{\n  \"a\": 1\n}\n[\n  1,\n  2\n]\n3"))
        XCTAssertEqual(JSONFormatter.format("{\"a\":1}\n{\"b\":}\n", lines: true), .invalid(line: 2))
        XCTAssertEqual(JSONFormatter.format("{\"a\":1} {\"b\":2}\n", lines: true), .invalid(line: 1))
        XCTAssertEqual(JSONFormatter.format("\n \n", lines: true), .invalid(line: 3))
        // A value may span lines: the next one only has to start on a new line.
        XCTAssertEqual(JSONFormatter.format("[\n1\n]\n2", lines: true), .formatted("[\n  1\n]\n2"))
    }

    func testJSONWithCommentsIsToldFromWhatIsNotJSON() {
        let settings = """
        // Settings of an editor
        {
          /* a block
             over lines */
          "compilerOptions": { "strict": true, }, // trailing comma
          "files": ["a.ts", "b.ts",],
          "url": "http://example.com/*not a comment*/" /**/
        }
        // the end
        """
        // Strict JSON it is not, and the line is still told.
        XCTAssertEqual(JSONFormatter.format(settings), .invalid(line: 1))
        XCTAssertTrue(JSONFormatter.isJSONWithComments(settings))
        XCTAssertTrue(JSONFormatter.isJSONWithComments("{\"a\": 1}"))
        XCTAssertTrue(JSONFormatter.isJSONWithComments("[1, 2,]"))
        // Only checked, never written out: deep and long, it would be laid out in over a gigabyte.
        let deep = "//x\n" + String(repeating: "[", count: 256) + String(repeating: "1,", count: 1_000_000) + "1" + String(repeating: "]", count: 256)
        XCTAssertTrue(JSONFormatter.isJSONWithComments(deep))
        XCTAssertEqual(JSONFormatter.format(String(deep.dropFirst(4))), .tooLarge)
        for text in ["{\n  \"a\": 1,\n  \"b\": oops\n}", "{\"a\": 1 /* never closed", "{\"a\": 1} /* never closed", "/* only a comment */",
                     "// only a comment", "[,]", "[1,,]", "{,}", "{\"a\": 1,, }", "{\"a\": / 1}", "{\"a\": 1} x", "", "{\"a\" /", "[1 /"] {
            XCTAssertFalse(JSONFormatter.isJSONWithComments(text), text)
        }
    }
}

final class JSONFoldsTests: XCTestCase {
    private func laidOut(_ text: String, lines: Bool = false) -> String {
        guard case .formatted(let result) = JSONFormatter.format(text, lines: lines) else { XCTFail("not JSON: \(text)"); return "" }
        return result
    }

    func testRegionsAreTheContainersThatSpanLines() {
        let text = laidOut(#"{"name":"Ana","tags":["a","b"],"nested":{"empty":{},"list":[]},"deep":[[1],[]]}"#)
        let units = Array(text.utf16)
        let regions = JSONFolds.regions(in: text)
        XCTAssertEqual(regions.map(\.depth), [0, 1, 1, 1, 2])
        XCTAssertEqual(regions.map(\.open), regions.map(\.open).sorted())
        for region in regions {
            let open = units[region.open], close = units[region.close]
            XCTAssertTrue((open == 0x7B && close == 0x7D) || (open == 0x5B && close == 0x5D), "\(region)")
            XCTAssertTrue(units[region.open...region.close].contains(0x0A))
        }
        XCTAssertEqual(regions[0].open, 0)
        XCTAssertEqual(regions[0].close, units.count - 1)
        // The array of tags: from its bracket to the one that closes it.
        let tags = (text as NSString).range(of: "[\n    \"a\",\n    \"b\"\n  ]")
        XCTAssertEqual(regions[1], JSONFoldRegion(open: tags.location, close: NSMaxRange(tags) - 1, depth: 1))
    }

    func testBracketsInsideStringsAreNotLevels() {
        let text = laidOut(#"{"a":"}{[\"]\\","b]":["{","\\\"}"],"é😀":{"x":"]"}}"#)
        let regions = JSONFolds.regions(in: text)
        XCTAssertEqual(regions.map(\.depth), [0, 1, 1])
        let units = Array(text.utf16)
        XCTAssertEqual(units[regions[1].open], 0x5B)
        XCTAssertEqual(units[regions[1].close], 0x5D)
        XCTAssertEqual(units[regions[2].open], 0x7B)
        XCTAssertEqual(units[regions[2].close], 0x7D)
        XCTAssertEqual(regions[0].close, units.count - 1)
    }

    func testScalarsEmptyContainersAndLines() {
        XCTAssertEqual(JSONFolds.regions(in: laidOut("12")), [])
        XCTAssertEqual(JSONFolds.regions(in: laidOut("[]")), [])
        XCTAssertEqual(JSONFolds.regions(in: laidOut(#"{"a":{}}"#)).map(\.depth), [0])
        let lines = laidOut("{\"id\":1}\n[]\n{\"id\":[2]}\n", lines: true)
        XCTAssertEqual(JSONFolds.regions(in: lines).map(\.depth), [0, 0, 1])
    }

    func testTextThatIsNotBalancedOrHasTooManyLevelsGetsNone() {
        XCTAssertEqual(JSONFolds.regions(in: "{\n  \"a\": [\n"), [])
        XCTAssertEqual(JSONFolds.regions(in: "]\n}"), [])
        let text = laidOut("[[1],[2],[3]]")
        XCTAssertEqual(JSONFolds.regions(in: text).count, 4)
        XCTAssertEqual(JSONFolds.regions(in: text, limit: 3), [])
    }
}
