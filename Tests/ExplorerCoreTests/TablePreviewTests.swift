// SPDX-License-Identifier: Apache-2.0
import XCTest
@testable import ExplorerCore

final class DelimitedTextTests: XCTestCase {
    func testQuotedFieldsLineBreaksAndDoubledQuotes() throws {
        let text = "name,note,price\r\n\"Silva, Ana\",\"said \"\"hi\"\"\",1.50\n\"two\nlines\",,\n\nlast,x,y"
        let table = try XCTUnwrap(DelimitedText.parse(text))
        XCTAssertEqual(table.delimiter, ",")
        XCTAssertEqual(table.header, ["name", "note", "price"])
        XCTAssertEqual(table.rows, [["Silva, Ana", "said \"hi\"", "1.50"], ["two\nlines", "", ""], ["last", "x", "y"]])
        XCTAssertEqual(table.totalRows, 3)
        XCTAssertEqual(table.columnCount, 3)
    }

    func testDelimiterIsDetected() throws {
        XCTAssertEqual(DelimitedText.detectDelimiter("a;b;c\n1,5;2;3\n4;5;6\n"), ";")
        XCTAssertEqual(DelimitedText.detectDelimiter("a\tb\n1,2\t3\n"), "\t")
        XCTAssertEqual(DelimitedText.detectDelimiter("a|b|c\n1|2|3\n"), "|")
        XCTAssertEqual(DelimitedText.detectDelimiter("only one column\nhere\n"), ",")
        // A delimiter inside quotes does not count.
        XCTAssertEqual(DelimitedText.detectDelimiter("\"a;b;c\",d\n\"e;f;g\",h\n"), ",")
        XCTAssertEqual(DelimitedText.delimiter(for: URL(fileURLWithPath: "/tmp/a.TSV")), "\t")
        XCTAssertNil(DelimitedText.delimiter(for: URL(fileURLWithPath: "/tmp/a.csv")))
        let tabs = try XCTUnwrap(DelimitedText.parse("a,b\tc\n1\t2\n", delimiter: "\t"))
        XCTAssertEqual(tabs.header, ["a,b", "c"])
        XCTAssertTrue(DelimitedText.isDelimited(URL(fileURLWithPath: "/tmp/a.csv")))
        XCTAssertFalse(DelimitedText.isDelimited(URL(fileURLWithPath: "/tmp/a.txt")))
    }

    func testRaggedRowsLimitsAndEmptyText() throws {
        XCTAssertNil(DelimitedText.parse(""))
        XCTAssertNil(DelimitedText.parse("\n\r\n"))
        let ragged = try XCTUnwrap(DelimitedText.parse("a,b\n1\n1,2,3,\nç,😀\n"))
        XCTAssertEqual(ragged.rows, [["1"], ["1", "2", "3", ""], ["ç", "😀"]])
        XCTAssertEqual(ragged.columnCount, 4)
        let many = "id,v\n" + (1...50).map { "\($0),x" }.joined(separator: "\n")
        let limited = try XCTUnwrap(DelimitedText.parse(many, rowLimit: 10, columnLimit: 1, cellLimit: 1))
        XCTAssertEqual(limited.rows.count, 10)
        XCTAssertEqual(limited.totalRows, 50)
        XCTAssertEqual(limited.header, ["i…"])
        XCTAssertEqual(limited.rows[9], ["1…"])
        XCTAssertEqual(limited.columnCount, 1)
        // A quote that never closes takes the rest of the text as one field.
        let open = try XCTUnwrap(DelimitedText.parse("a,b\n\"never closed,1\n2,3\n"))
        XCTAssertEqual(open.rows, [["never closed,1\n2,3\n"]])
        XCTAssertFalse(open.columnsCut)
    }

    func testTheDelimiterExcelDeclaresIsNotARecord() throws {
        let table = try XCTUnwrap(DelimitedText.parse("sep=;\r\nname;note\r\nAna;a,b,c\r\n"))
        XCTAssertEqual(table.delimiter, ";")
        XCTAssertEqual(table.header, ["name", "note"])
        XCTAssertEqual(table.rows, [["Ana", "a,b,c"]])
        XCTAssertEqual(table.totalRows, 1)
        // It wins over the extension: the file says what it is set apart by.
        XCTAssertEqual(try XCTUnwrap(DelimitedText.parse("SEP=|\na|b\n", delimiter: "\t")).header, ["a", "b"])
        // A record that only looks like it stays a record.
        let record = try XCTUnwrap(DelimitedText.parse("sep=;x\n1\n"))
        XCTAssertEqual(record.header, ["sep=", "x"])
        XCTAssertEqual(record.rows, [["1"]])
        XCTAssertNil(DelimitedText.parse("sep=,\n"))
        // A field of two quotes is an empty field, not an empty line.
        XCTAssertEqual(try XCTUnwrap(DelimitedText.parse("a\n\"\"\nb\n")).rows, [[""], ["b"]])
    }

    func testColumnsPastTheLimitAreCountedNotKept() throws {
        let wide = "h1,h2\n" + (1...1_000).map(String.init).joined(separator: ",") + "\n"
        let table = try XCTUnwrap(DelimitedText.parse(wide))
        XCTAssertEqual(table.columnCount, DelimitedText.columnLimit)
        XCTAssertEqual(table.rows[0].count, DelimitedText.columnLimit)
        XCTAssertEqual(table.rows[0].last, String(DelimitedText.columnLimit))
        XCTAssertTrue(table.columnsCut)
        // A delimiter at the very end is one more, empty field, also when it falls on the limit.
        let edge = try XCTUnwrap(DelimitedText.parse("a,b,\n", columnLimit: 2))
        XCTAssertEqual(edge.header, ["a", "b"])
        XCTAssertTrue(edge.columnsCut)
    }

    func testOneLargeQuotedFieldAndManySmallOnesStayCheap() throws {
        // Two megabytes in one record: each field used to take a buffer the size of the largest.
        let text = "\"" + String(repeating: "x", count: 1_000_000) + "\"" + String(repeating: ",\"a\"", count: 250_000)
        let started = Date()
        let table = try XCTUnwrap(DelimitedText.parse(text))
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertEqual(table.header.count, DelimitedText.columnLimit)
        XCTAssertEqual(table.header[0].count, DelimitedText.cellLimit + 1)
        XCTAssertEqual(table.header[1], "a")
        XCTAssertTrue(table.columnsCut)
        XCTAssertEqual(DelimitedText.detectDelimiter(text), ",")
    }
}

final class ArchiveListingTests: XCTestCase {
    private func fixture() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ArchiveListing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Docs/Sub"), withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 1_000).write(to: folder.appendingPathComponent("Docs/a.txt"))
        try Data(repeating: 0x42, count: 25).write(to: folder.appendingPathComponent("Docs/Sub/b é.txt"))
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func run(_ tool: String, _ arguments: [String], in folder: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "\(tool) \(arguments)")
    }

    func testZipAndCompressedTarAreListedWithoutExtracting() throws {
        let folder = try fixture()
        try run("/usr/bin/zip", ["-q", "-r", "a.zip", "Docs"], in: folder)
        try run("/usr/bin/tar", ["-czf", "a.tar.gz", "Docs"], in: folder)
        try run("/usr/bin/tar", ["-cf", "a.tar", "Docs"], in: folder)
        for name in ["a.zip", "a.tar.gz", "a.tar"] {
            let url = folder.appendingPathComponent(name)
            XCTAssertTrue(ArchiveListingReader.isArchive(url), name)
            let listing = try XCTUnwrap(ArchiveListingReader.read(url), name)
            XCTAssertEqual(listing.entries.map(\.path), ["Docs", "Docs/a.txt", "Docs/Sub", "Docs/Sub/b é.txt"], name)
            XCTAssertEqual(listing.entries.map(\.isDirectory), [true, false, true, false], name)
            XCTAssertEqual(listing.entries.map(\.size), [nil, 1_000, nil, 25], name)
            XCTAssertNotNil(listing.entries[1].modified, name)
            XCTAssertEqual(listing.totalEntries, 4, name)
            XCTAssertEqual(listing.totalBytes, 1_025, name)
            XCTAssertTrue(listing.complete, name)
            XCTAssertFalse(listing.encrypted, name)
        }
        let limited = try XCTUnwrap(ArchiveListingReader.read(folder.appendingPathComponent("a.zip"), entryLimit: 2))
        XCTAssertEqual(limited.entries.count, 2)
        XCTAssertEqual(limited.totalEntries, 4)
        XCTAssertEqual(limited.totalBytes, 1_025)
    }

    func testWhatIsNotAnArchiveIsRefused() throws {
        let folder = try fixture()
        let text = folder.appendingPathComponent("notes.zip")
        try Data("just some text, not an archive\n".utf8).write(to: text)
        XCTAssertNil(ArchiveListingReader.read(text))
        XCTAssertNil(ArchiveListingReader.read(folder.appendingPathComponent("missing.zip")))
        XCTAssertNil(ArchiveListingReader.read(folder))
        // An archive that breaks off shows what was read and says there may be more.
        try Data(repeating: 0x43, count: 60_000).write(to: folder.appendingPathComponent("Docs/big.bin"))
        try run("/usr/bin/tar", ["-cf", "a.tar", "Docs"], in: folder)
        let whole = try Data(contentsOf: folder.appendingPathComponent("a.tar"))
        let cut = folder.appendingPathComponent("cut.tar")
        // Somewhere inside the large file, wherever tar put it.
        try whole.prefix(30_000).write(to: cut)
        let broken = try XCTUnwrap(ArchiveListingReader.read(cut))
        XCTAssertFalse(broken.entries.isEmpty)
        XCTAssertFalse(broken.complete)
        XCTAssertFalse(ArchiveListingReader.isArchive(URL(fileURLWithPath: "/tmp/x.tar.zst")))
        XCTAssertFalse(ArchiveListingReader.isArchive(URL(fileURLWithPath: "/tmp/x.tar.lz4")))
        XCTAssertTrue(ArchiveListingReader.isArchive(URL(fileURLWithPath: "/tmp/x.TAR.GZ")))
        XCTAssertTrue(ArchiveListingReader.isArchive(URL(fileURLWithPath: "/tmp/x.jar")))
        XCTAssertFalse(ArchiveListingReader.isArchive(URL(fileURLWithPath: "/tmp/x.gz")))
        XCTAssertFalse(ArchiveListingReader.isArchive(URL(fileURLWithPath: "/tmp/x.docx")))
    }
}

final class ArchiveListingSafetyTests: XCTestCase {
    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ArchiveSafety-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    /// The system library undoes zstd, lz4, lzop, lrzip and grzip by running a program of that
    /// name found in PATH. A file that only looks like one of them must not get anything run.
    func testNoProgramIsRunForACompressionTheLibraryDoesNotUndoItself() throws {
        let folder = try folder()
        let tools = folder.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        let marker = folder.appendingPathComponent("ran")
        for name in ["zstd", "lz4", "lzop", "lrzip", "grzip"] {
            let tool = tools.appendingPathComponent(name)
            try Data("#!/bin/sh\necho \(name) >> '\(marker.path)'\ncat > /dev/null\n".utf8).write(to: tool)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        }
        let path = String(cString: getenv("PATH"))
        setenv("PATH", tools.path + ":" + path, 1)
        defer { setenv("PATH", path, 1) }
        let magics: [(String, [UInt8])] = [
            ("zstd.tar", [0x28, 0xB5, 0x2F, 0xFD, 0x04, 0x58, 0x01, 0x00, 0x00]),
            ("lz4.tar", [0x04, 0x22, 0x4D, 0x18, 0x64, 0x40, 0xA7]),
            ("lzop.tar", [0x89, 0x4C, 0x5A, 0x4F, 0x00, 0x0D, 0x0A, 0x1A, 0x0A]),
            ("lrzip.tar", Array("LRZI".utf8) + [0, 6, 0, 0, 0, 0]),
            ("grzip.tar", Array("GRZipII".utf8) + [0, 2, 4, 0, 0])
        ]
        for (name, magic) in magics {
            let url = folder.appendingPathComponent(name)
            try (Data(magic) + Data(repeating: 0x55, count: 4_096)).write(to: url)
            XCTAssertNil(ArchiveListingReader.read(url), name)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path),
                       "ran: \((try? String(contentsOf: marker, encoding: .utf8)) ?? "")")
    }

    /// A member of hundreds of megabytes made out of a few kilobytes: skipping it is given up
    /// when the time is over, in the middle of the member, and what comes after it is not reached.
    func testReadingGivesUpInsideAHugeCompressedMember() throws {
        let folder = try folder()
        let content = folder.appendingPathComponent("content", isDirectory: true)
        try FileManager.default.createDirectory(at: content, withIntermediateDirectories: true)
        let big = content.appendingPathComponent("a-big.bin")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: 600 * 1024 * 1024)
        try handle.close()
        try Data("after".utf8).write(to: content.appendingPathComponent("z-after.txt"))
        let archive = folder.appendingPathComponent("big.tar.gz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        // The file is sparse on disk; in the archive it is all there, as zeros.
        tar.arguments = ["--no-read-sparse", "-czf", archive.path, "-C", content.path, "a-big.bin", "z-after.txt"]
        try tar.run()
        tar.waitUntilExit()
        XCTAssertEqual(tar.terminationStatus, 0)
        let whole = try XCTUnwrap(ArchiveListingReader.read(archive, timeLimit: 60))
        XCTAssertEqual(whole.entries.map(\.path), ["a-big.bin", "z-after.txt"])
        XCTAssertTrue(whole.complete)
        let hurried = try XCTUnwrap(ArchiveListingReader.read(archive, timeLimit: 0.02))
        XCTAssertEqual(hurried.entries.map(\.path), ["a-big.bin"])
        XCTAssertFalse(hurried.complete)
    }

    /// A name that is not UTF-8 is read in the encoding it fits, not shown with holes in it.
    func testNamesInOlderEncodings() throws {
        func name(_ bytes: [UInt8]) -> String {
            (bytes + [0]).withUnsafeBufferPointer { $0.withMemoryRebound(to: CChar.self) { ArchiveListingReader.name($0.baseAddress!) } }
        }
        XCTAssertEqual(name(Array("café é.txt".utf8)), "café é.txt")
        XCTAssertEqual(name([0x63, 0x61, 0x66, 0xE9, 0x2E, 0x74, 0x78, 0x74]), "café.txt")
        XCTAssertEqual(name([0x93, 0xFA, 0x96, 0x7B, 0x8C, 0xEA, 0x2E, 0x74, 0x78, 0x74]), "日本語.txt")
        for bytes in [[0xFF, 0xFE, 0x80, 0x81], [0x80], Array(0x80...0xFF)] as [[UInt8]] {
            let shown = name(bytes)
            XCTAssertFalse(shown.isEmpty)
            XCTAssertFalse(shown.unicodeScalars.contains("\u{FFFD}"), "\(bytes)")
        }
        // In an archive: a tar whose one member is named in Latin-1.
        let folder = try folder()
        var header = [UInt8](repeating: 0, count: 512)
        func put(_ text: [UInt8], at offset: Int) { header.replaceSubrange(offset..<offset + text.count, with: text) }
        put([0x63, 0x61, 0x66, 0xE9, 0x2E, 0x74, 0x78, 0x74], at: 0)
        put(Array("0000644\0".utf8), at: 100)
        put(Array("0000000\0".utf8), at: 108)
        put(Array("0000000\0".utf8), at: 116)
        put(Array("00000000005\0".utf8), at: 124)
        put(Array("14000000000\0".utf8), at: 136)
        put(Array("        ".utf8), at: 148)
        header[156] = 0x30
        put(Array("ustar\u{0}00".utf8), at: 257)
        let sum = header.reduce(0) { $0 + Int($1) }
        put(Array(String(format: "%06o\0 ", sum).utf8), at: 148)
        var archive = Data(header) + Data("hello".utf8) + Data(repeating: 0, count: 507)
        archive.append(Data(repeating: 0, count: 1_024))
        let url = folder.appendingPathComponent("latin.tar")
        try archive.write(to: url)
        let listing = try XCTUnwrap(ArchiveListingReader.read(url))
        XCTAssertEqual(listing.entries.map(\.path), ["café.txt"])
        XCTAssertEqual(listing.entries.first?.size, 5)
    }

    func testAFileOfEmptyBlocksIsNotAnEmptyArchive() throws {
        let folder = try folder()
        let zeros = folder.appendingPathComponent("zeros.tar")
        try Data(repeating: 0, count: 10_240).write(to: zeros)
        XCTAssertNil(ArchiveListingReader.read(zeros))
        let image = folder.appendingPathComponent("zeros.iso")
        try Data(repeating: 0, count: 64 * 1024).write(to: image)
        XCTAssertNil(ArchiveListingReader.read(image))
        // A ZIP that is only its closing record does hold nothing.
        let empty = folder.appendingPathComponent("empty.zip")
        try Data([0x50, 0x4B, 0x05, 0x06] + [UInt8](repeating: 0, count: 18)).write(to: empty)
        if let listing = ArchiveListingReader.read(empty) {
            XCTAssertEqual(listing.totalEntries, 0)
            XCTAssertNil(listing.totalBytes)
        }
    }
}

final class OtherTextPreviewTests: XCTestCase {
    func testKindsByName() {
        func kind(_ name: String) -> TextPreviewKind? { TextPreviewFile.kind(of: URL(fileURLWithPath: "/tmp/" + name)) }
        XCTAssertEqual(kind("Movie.SRT"), .plain)
        XCTAssertEqual(kind("captions.vtt"), .plain)
        XCTAssertEqual(kind("fix.patch"), .diff)
        XCTAssertEqual(kind("changes.diff"), .diff)
        XCTAssertEqual(kind("Info.plist"), .propertyList)
        XCTAssertEqual(kind("layout.xml"), .code(language: "xml"))
        XCTAssertNil(kind("Icon.svg"))
        XCTAssertNil(kind("data.csv"))
    }

    func testDiffLines() {
        let text = "diff --git a/x b/x\nindex 1..2 100644\n--- a/x\n+++ b/x\n@@ -1,2 +1,2 @@ func\n context\n-old é\r\n+new\n\n\\ No newline at end of file\n"
        let lines = DiffLines.kinds(in: text)
        XCTAssertEqual(lines.map(\.kind), [.header, .header, .header, .header, .hunk, .removed, .added])
        let units = text.utf16.map { $0 }
        let removed = lines[5].range
        XCTAssertEqual(String(utf16CodeUnits: Array(units[removed]), count: removed.count), "-old é")
        XCTAssertEqual(DiffLines.kinds(in: "").count, 0)
        // The line before the signature of a mailed patch is not a removed line.
        XCTAssertEqual(DiffLines.kinds(in: "-- \n2.39.0\n-- x\n").map(\.kind), [.removed])
    }

    func testPropertyListAsXML() throws {
        let list: [String: Any] = ["Name": "Ana", "Count": 3, "Tags": ["a", "b"]]
        let binary = try PropertyListSerialization.data(fromPropertyList: list, format: .binary, options: 0)
        let converted = try XCTUnwrap(PropertyListText.xml(from: binary))
        XCTAssertTrue(converted.converted)
        XCTAssertTrue(converted.text.contains("<key>Name</key>"))
        XCTAssertTrue(converted.text.contains("<string>Ana</string>"))
        let xml = try PropertyListSerialization.data(fromPropertyList: list, format: .xml, options: 0)
        let same = try XCTUnwrap(PropertyListText.xml(from: xml))
        XCTAssertFalse(same.converted)
        XCTAssertEqual(same.text, String(decoding: xml, as: UTF8.self))
        XCTAssertNil(PropertyListText.xml(from: Data("bplist00 not really".utf8)))
        XCTAssertEqual(converted.language, "xml")
        XCTAssertEqual(same.language, "xml")
        // A list may also be JSON, or the old text format, which is neither.
        XCTAssertEqual(PropertyListText.xml(from: Data(" {\"Name\": \"Ana\"}".utf8))?.language, "json")
        XCTAssertEqual(PropertyListText.xml(from: Data("[1, 2]".utf8))?.language, "json")
        let old = try XCTUnwrap(PropertyListText.xml(from: Data("// made by hand\n{ Name = Ana; Tags = (a, b); }\n".utf8)))
        XCTAssertEqual(old.language, "")
        XCTAssertFalse(old.converted)
        XCTAssertEqual(PropertyListText.xml(from: Data("{ Name = Ana; }".utf8))?.language, "")
        XCTAssertEqual(PropertyListText.xml(from: Data("(a, b)".utf8))?.language, "")
        // One string named many thousands of times: small as stored, huge written out.
        let shared = String(repeating: "x", count: 2_000) as NSString
        let bomb = try PropertyListSerialization.data(fromPropertyList: Array(repeating: shared, count: 100_000), format: .binary, options: 0)
        XCTAssertLessThan(bomb.count, 1024 * 1024)
        let started = Date()
        XCTAssertNil(PropertyListText.xml(from: bomb))
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        let modest = try PropertyListSerialization.data(fromPropertyList: Array(repeating: shared, count: 100), format: .binary, options: 0)
        XCTAssertNotNil(PropertyListText.xml(from: modest))
        XCTAssertNil(PropertyListText.xml(from: Data([0xFF, 0xFE, 0x00, 0x41])))
    }

    func testNotebookBecomesMarkdown() throws {
        let notebook = #"""
        {"nbformat": 4, "metadata": {"language_info": {"name": "Python"}},
         "cells": [
          {"cell_type": "markdown", "source": ["# Title\n", "Some *text*."]},
          {"cell_type": "code", "source": "print('```')\n", "outputs": [
            {"output_type": "stream", "name": "stdout", "text": ["```\n"]},
            {"output_type": "execute_result", "data": {"text/plain": ["42"]}},
            {"output_type": "display_data", "data": {"image/png": "AAAA", "text/plain": ["<Figure>"]}},
            {"output_type": "error", "ename": "ValueError", "evalue": "bad", "traceback": ["\u001b[0;31mValueError\u001b[0m: bad"]}
          ]},
          {"cell_type": "code", "source": [], "outputs": []},
          {"cell_type": "raw", "source": "raw text"}
         ]}
        """#
        let markdown = try XCTUnwrap(NotebookDocument.markdown(from: notebook, imageNote: "picture"))
        XCTAssertEqual(markdown, """
        # Title
        Some *text*.

        ````python
        print('```')
        ````

        ````
        ```
        ````

        ```
        42
        ```

        *picture*

        ```
        ValueError: bad
        ```

        ```
        raw text
        ```

        """)
        let document = MarkdownDocument.parse(markdown)
        XCTAssertFalse(document.blocks.isEmpty)
        XCTAssertNil(NotebookDocument.markdown(from: "[1, 2]", imageNote: ""))
        XCTAssertNil(NotebookDocument.markdown(from: "{\"cells\": 3}", imageNote: ""))
        XCTAssertNil(NotebookDocument.markdown(from: "not json", imageNote: ""))
        // A fence or an HTML block left open in one cell ends with the cell.
        let open = #"""
        {"cells": [
          {"cell_type": "markdown", "source": "```\nnever closed"},
          {"cell_type": "markdown", "source": "<!-- never closed"},
          {"cell_type": "markdown", "source": "<script>\nnever closed"},
          {"cell_type": "markdown", "source": "# After"},
          {"cell_type": "code", "source": "x = 1", "outputs": []}
        ]}
        """#
        let cells = try XCTUnwrap(NotebookDocument.document(from: open, imageNote: ""))
        XCTAssertEqual(cells.blocks.count, 5)
        XCTAssertEqual(cells.blocks[0], .code(language: nil, text: "never closed"))
        guard case .heading(1, _, _) = cells.blocks[3] else { return XCTFail("\(cells.blocks[3])") }
        XCTAssertEqual(cells.blocks[4], .code(language: "python", text: "x = 1"))
        // Read as one text, the first cell would take all the others.
        XCTAssertEqual(MarkdownDocument.parse(try XCTUnwrap(NotebookDocument.markdown(from: open, imageNote: ""))).blocks.count, 1)
        // Footnotes keep their numbers across cells.
        let notes = #"{"cells": [{"cell_type": "markdown", "source": "One[^a] and two[^b]."}, {"cell_type": "markdown", "source": "[^a]: first\n\n[^b]: second"}]}"#
        XCTAssertEqual(try XCTUnwrap(NotebookDocument.document(from: notes, imageNote: "")).footnotes.map(\.number), [1, 2])
        XCTAssertNil(NotebookDocument.document(from: "{\"cells\": []}", imageNote: ""))
        // A pattern is not a footnote: the cells are still read one by one.
        let pattern = ###"{"cells": [{"cell_type": "markdown", "source": "Use `[^a-z]`, or [^a-z] as it is.\n```\nnever closed"}, {"cell_type": "markdown", "source": "# After"}]}"###
        guard case .heading(1, _, _)? = try XCTUnwrap(NotebookDocument.document(from: pattern, imageNote: "")).blocks.last else { return XCTFail("A pattern taken for a footnote") }
        XCTAssertTrue(NotebookDocument.definesFootnote("text\n   [^note]: said"))
        for text in ["[^a-z]", "x [^a]: y", "    [^a]: code", "[^]: x", "[^a b]: x", "[^a]"] { XCTAssertFalse(NotebookDocument.definesFootnote(text), text) }
        // Headings of the same name in different cells are told apart, as in one text.
        let twice = ###"{"cells": [{"cell_type": "markdown", "source": "## Setup"}, {"cell_type": "markdown", "source": "## Setup\n\n## Other"}, {"cell_type": "markdown", "source": "## Setup"}]}"###
        let anchors = try XCTUnwrap(NotebookDocument.document(from: twice, imageNote: "")).blocks.compactMap { block -> String? in
            if case .heading(_, _, let anchor) = block { return anchor } else { return nil }
        }
        XCTAssertEqual(anchors, ["setup", "setup-1", "other", "setup-2"])
        // Nothing to show is no document.
        XCTAssertNil(NotebookDocument.markdown(from: "{\"cells\": []}", imageNote: ""))
        XCTAssertNil(NotebookDocument.markdown(from: #"{"cells": [{"cell_type": "code", "source": " ", "outputs": []}]}"#, imageNote: ""))
        // What a terminal would take as colors or as a window title is not text.
        let stream = #"{"cells": [{"cell_type": "code", "source": "", "outputs": [{"output_type": "stream", "text": "\u001b[32mok\u001b[0m \u001b]0;title\u0007done"}]}]}"#
        XCTAssertEqual(NotebookDocument.markdown(from: stream, imageNote: ""), "```\nok done\n```\n")
        XCTAssertTrue(NotebookDocument.isNotebook(URL(fileURLWithPath: "/tmp/a.IPYNB")))
    }
}
