// SPDX-License-Identifier: Apache-2.0
import Foundation

/// How the preview pane shows a text file it reads itself.
public enum TextPreviewKind: Equatable, Sendable {
    /// Laid out again with indentation; `lines` is one JSON value per line (JSON Lines).
    case json(lines: Bool)
    /// Shown as a page, with a switch to its source.
    case html
    /// Shown as written, colored by `CodeHighlighter` under this name.
    case code(language: String)
    /// Shown as written, with nothing to color: subtitles.
    case plain
    /// A diff or patch: the lines added and removed in color.
    case diff
    /// A property list, shown as XML; one stored in the binary format is written out as XML first.
    case propertyList
}

/// What a line of a diff is, for its color.
public enum DiffLineKind: Equatable, Sendable { case added, removed, hunk, header }

public enum DiffLines {
    /// The lines of a unified diff that are not plain context, in UTF-16 offsets, without the
    /// line break.
    public static func kinds(in text: String) -> [(range: Range<Int>, kind: DiffLineKind)] {
        var found: [(Range<Int>, DiffLineKind)] = []
        let units = Array(text.utf16)
        var start = 0
        func starts(_ prefix: String) -> Bool {
            let wanted = Array(prefix.utf16)
            return units.count - start >= wanted.count && units[start..<start + wanted.count].elementsEqual(wanted)
        }
        while start < units.count {
            var end = start
            while end < units.count, units[end] != 0x0A { end += 1 }
            var last = end
            if last > start, units[last - 1] == 0x0D { last -= 1 }
            if last > start {
                let kind: DiffLineKind?
                if starts("+++ ") || starts("--- ") || starts("diff ") || starts("index ") || starts("Index: ") || starts("new file mode")
                    || starts("deleted file mode") || starts("rename ") || starts("similarity index") || starts("Binary files ") || starts("====") {
                    kind = .header
                } else if starts("@@") {
                    kind = .hunk
                } else if units[start] == 0x2B {
                    kind = .added
                } else if last - start == 3, starts("-- ") {
                    // The line before the signature of a mailed patch.
                    kind = nil
                } else if units[start] == 0x2D {
                    kind = .removed
                } else {
                    kind = nil
                }
                if let kind { found.append((start..<last, kind)) }
            }
            start = end + 1
        }
        return found
    }
}

/// A property list as the XML it is shown as.
public enum PropertyListText {
    /// `data` as text when it is text already; a binary list is written out as XML, and
    /// `converted` says so. `language` is what the text is colored as: a list may also be
    /// written as JSON or in the old format of NeXT ("{ key = value; }"), which is not colored.
    /// Nil when it is neither text nor a binary list.
    public static func xml(from data: Data) -> (text: String, converted: Bool, language: String)? {
        guard data.starts(with: Array("bplist".utf8)) else {
            var text = data
            if text.starts(with: [0xEF, 0xBB, 0xBF]) { text.removeFirst(3) }
            guard !text.contains(0), let string = String(data: text, encoding: .utf8) else { return nil }
            let language: String
            switch string.first(where: { !$0.isWhitespace }) {
            case "<": language = "xml"
            case "{", "[": language = (try? JSONSerialization.jsonObject(with: text)) != nil ? "json" : ""
            default: language = ""
            }
            return (string, false, language)
        }
        guard let list = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) else { return nil }
        // A binary list may name one value thousands of times: a few kilobytes can become
        // gigabytes of XML. What it would take is added up before anything is written.
        var budget = limit
        guard fits(list, budget: &budget),
              let xml = try? PropertyListSerialization.data(fromPropertyList: list, format: .xml, options: 0), xml.count <= limit * 2,
              let string = String(data: xml, encoding: .utf8) else { return nil }
        return (string, true, "xml")
    }

    /// As much XML as the pane shows of a list that was stored in the binary format.
    public static let limit = 2 * 1024 * 1024

    /// Whether the list, written out, stays within `budget`: each value is counted every time it
    /// is named, as the XML repeats it.
    private static func fits(_ value: Any, budget: inout Int, depth: Int = 0) -> Bool {
        guard depth < 128 else { return false }
        budget -= 16
        switch value {
        case let string as String: budget -= string.utf8.count
        case let data as Data: budget -= data.count * 4 / 3
        case let array as [Any]:
            for element in array {
                guard budget >= 0, fits(element, budget: &budget, depth: depth + 1) else { return false }
            }
        case let dictionary as [String: Any]:
            for (key, element) in dictionary {
                budget -= key.utf8.count
                guard budget >= 0, fits(element, budget: &budget, depth: depth + 1) else { return false }
            }
        default: break
        }
        return budget >= 0
    }
}

/// Which files the preview pane reads as code, JSON or HTML. The choice is made by the name alone;
/// the contents are read afterwards, within the limit of `MarkdownFile.load`.
public enum TextPreviewFile {
    private static let jsonExtensions: Set<String> = ["json", "geojson", "webmanifest"]
    private static let jsonLinesExtensions: Set<String> = ["jsonl", "ndjson"]
    private static let htmlExtensions: Set<String> = ["html", "htm", "xhtml"]
    private static let subtitleExtensions: Set<String> = ["srt", "vtt", "ass", "ssa", "sbv", "lrc"]
    private static let diffExtensions: Set<String> = ["diff", "patch", "rej"]
    /// Extensions that are not the name the highlighter knows the language by.
    private static let languageByExtension: [String: String] = [
        "bash": "shell", "zsh": "shell", "fish": "shell", "command": "shell",
        "env": "toml", "properties": "toml", "editorconfig": "toml", "tf": "toml", "hcl": "toml",
        "xsd": "xml", "xsl": "xml", "xslt": "xml", "storyboard": "xml", "xib": "xml", "entitlements": "xml",
        "mts": "typescript", "cts": "typescript"
    ]
    /// Whole names without a telling extension.
    private static let languageByName: [String: String] = [
        "dockerfile": "dockerfile", "containerfile": "dockerfile",
        "makefile": "makefile", "gnumakefile": "makefile",
        ".gitignore": "toml", ".gitattributes": "toml", ".dockerignore": "toml", ".npmignore": "toml",
        ".editorconfig": "toml", ".env": "toml", ".npmrc": "toml",
        ".zshrc": "shell", ".bashrc": "shell", ".bash_profile": "shell", ".zprofile": "shell", ".profile": "shell"
    ]
    /// Read as an image by the system: left to Quick Look.
    private static let leftToQuickLook: Set<String> = ["svg"]

    public static func kind(of url: URL) -> TextPreviewKind? {
        let name = url.lastPathComponent.lowercased()
        let pathExtension = url.pathExtension.lowercased()
        if let language = languageByName[name] { return .code(language: language) }
        // ".env.local", ".env.production": the variables of one environment.
        if name.hasPrefix(".env.") { return .code(language: "toml") }
        guard !pathExtension.isEmpty, !leftToQuickLook.contains(pathExtension) else { return nil }
        if jsonExtensions.contains(pathExtension) { return .json(lines: false) }
        if jsonLinesExtensions.contains(pathExtension) { return .json(lines: true) }
        if htmlExtensions.contains(pathExtension) { return .html }
        if subtitleExtensions.contains(pathExtension) { return .plain }
        if diffExtensions.contains(pathExtension) { return .diff }
        if pathExtension == "plist" { return .propertyList }
        let language = languageByExtension[pathExtension] ?? pathExtension
        return CodeHighlighter.language(named: language) == nil ? nil : .code(language: language)
    }

    /// The system takes `.ts` (and `.mts`) for video, an MPEG transport stream, which TypeScript
    /// source also uses. A transport stream is made of packets of 188 bytes (192 with a time code
    /// in front), each starting with 0x47; only the first two packets are read.
    public static func mayBeTransportStream(_ url: URL) -> Bool {
        ["ts", "mts", "m2ts"].contains(url.pathExtension.lowercased())
    }

    public static func isTransportStream(_ url: URL) -> Bool {
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return false }
        var buffer = [UInt8](repeating: 0, count: 389)
        var filled = 0
        let wanted = buffer.count
        while filled < wanted {
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress! + filled, wanted - filled) }
            if count < 0 {
                if errno == EINTR { continue }
                return false
            }
            if count == 0 { break }
            filled += count
        }
        // A third packet, when the file has one: source code may well have a "G" in two places.
        if filled >= 189, buffer[0] == 0x47, buffer[188] == 0x47, filled < 377 || buffer[376] == 0x47 { return true }
        if filled >= 197, buffer[4] == 0x47, buffer[196] == 0x47, filled < 389 || buffer[388] == 0x47 { return true }
        return false
    }
}

/// Lays a JSON text out again, one member per line and two spaces per level. It changes only the
/// white space between the values: strings, numbers and the order of the keys stay as written.
/// The text is checked while it is copied, so what is not JSON is reported, not rearranged.
public enum JSONFormatter {
    public enum Outcome: Equatable, Sendable {
        case formatted(String)
        /// The line, counted from 1, where the text stops being JSON.
        case invalid(line: Int)
        /// Laid out, the text would not fit in `outputLimit`.
        case tooLarge
    }

    public static let maximumDepth = 256
    public static let outputLimit = 16 * 1024 * 1024

    public static func format(_ text: String, lines: Bool = false, outputLimit: Int = outputLimit) -> Outcome {
        var scanner = Scanner(bytes: Array(text.utf8), outputLimit: outputLimit)
        do {
            if lines { try scanner.documentLines() } else { try scanner.document() }
        } catch Failure.tooLarge {
            return .tooLarge
        } catch {
            return .invalid(line: scanner.line)
        }
        return .formatted(String(decoding: scanner.output, as: UTF8.self))
    }

    /// Whether the text is JSON once its comments (`//` and `/* */`) and the commas before a
    /// closing bracket are left out: what `tsconfig.json` and the settings files of editors are
    /// written in. Such a file is shown as written, not called invalid.
    public static func isJSONWithComments(_ text: String) -> Bool {
        var scanner = Scanner(bytes: Array(text.utf8), outputLimit: 0, lenient: true)
        return (try? scanner.document()) != nil
    }

    private enum Failure: Error { case invalid, tooLarge }

    private struct Scanner {
        let bytes: [UInt8]
        let outputLimit: Int
        /// Comments and a comma before a closing bracket are let through, and nothing is
        /// written out: the text is only checked.
        let lenient: Bool
        var index = 0
        var output: [UInt8] = []

        init(bytes: [UInt8], outputLimit: Int, lenient: Bool = false) {
            self.bytes = bytes
            self.outputLimit = outputLimit
            self.lenient = lenient
            if !lenient { output.reserveCapacity(min(bytes.count * 2, outputLimit)) }
        }

        /// The line of the byte the scan stopped at.
        var line: Int {
            var count = 1
            for byte in bytes[0..<min(index, bytes.count)] where byte == 0x0A { count += 1 }
            return count
        }

        private var current: UInt8? { index < bytes.count ? bytes[index] : nil }

        private mutating func emit(_ byte: UInt8) throws {
            if lenient { return }
            guard output.count < outputLimit else { throw Failure.tooLarge }
            output.append(byte)
        }
        private mutating func emit(_ text: StaticString) throws {
            if lenient { return }
            guard output.count + text.utf8CodeUnitCount <= outputLimit else { throw Failure.tooLarge }
            text.withUTF8Buffer { output.append(contentsOf: $0) }
        }
        private mutating func newline(_ depth: Int) throws {
            if lenient { return }
            guard output.count + 1 + depth * 2 <= outputLimit else { throw Failure.tooLarge }
            output.append(0x0A)
            output.append(contentsOf: repeatElement(0x20, count: depth * 2))
        }

        private mutating func skipSpace(newlines: Bool = true) {
            while true {
                while let byte = current, byte == 0x20 || byte == 0x09 || byte == 0x0D || (newlines && byte == 0x0A) { index += 1 }
                guard lenient, current == 0x2F, index + 1 < bytes.count else { return }
                if bytes[index + 1] == 0x2F {
                    while let byte = current, byte != 0x0A { index += 1 }
                } else if bytes[index + 1] == 0x2A {
                    index += 2
                    while index < bytes.count, !(bytes[index] == 0x2A && index + 1 < bytes.count && bytes[index + 1] == 0x2F) { index += 1 }
                    // One that never closes leaves the text unfinished.
                    guard index < bytes.count else { index = bytes.count + 1; return }
                    index += 2
                } else {
                    return
                }
            }
        }

        mutating func document() throws {
            skipSpace()
            try value(0)
            skipSpace()
            guard index == bytes.count else { throw Failure.invalid }
        }

        /// One value per line; empty lines are skipped. The values are set apart by a line.
        mutating func documentLines() throws {
            var first = true
            while true {
                skipSpace()
                guard index < bytes.count else { break }
                if !first { try emit("\n") }
                first = false
                try value(0)
                skipSpace(newlines: false)
                guard index == bytes.count || bytes[index] == 0x0A else { throw Failure.invalid }
            }
            guard !first else { throw Failure.invalid }
        }

        private mutating func value(_ depth: Int) throws {
            guard depth <= JSONFormatter.maximumDepth, let byte = current else { throw Failure.invalid }
            switch byte {
            case 0x7B: try container(depth, open: 0x7B, close: 0x7D, keyed: true)
            case 0x5B: try container(depth, open: 0x5B, close: 0x5D, keyed: false)
            case 0x22: try string()
            case 0x74: try literal("true")
            case 0x66: try literal("false")
            case 0x6E: try literal("null")
            case 0x2D, 0x30...0x39: try number()
            default: throw Failure.invalid
            }
        }

        private mutating func container(_ depth: Int, open: UInt8, close: UInt8, keyed: Bool) throws {
            try emit(open)
            index += 1
            skipSpace()
            if current == close {
                index += 1
                try emit(close)
                return
            }
            while true {
                try newline(depth + 1)
                if keyed {
                    guard current == 0x22 else { throw Failure.invalid }
                    try string()
                    skipSpace()
                    guard current == 0x3A else { throw Failure.invalid }
                    index += 1
                    try emit(": ")
                    skipSpace()
                }
                try value(depth + 1)
                skipSpace()
                if current == 0x2C {
                    index += 1
                    try emit(0x2C)
                    skipSpace()
                    if lenient, current == close {
                        index += 1
                        return
                    }
                    continue
                }
                guard current == close else { throw Failure.invalid }
                index += 1
                try newline(depth)
                try emit(close)
                return
            }
        }

        private mutating func string() throws {
            let start = index
            index += 1
            while true {
                guard let byte = current, byte >= 0x20 else { throw Failure.invalid }
                index += 1
                if byte == 0x22 { break }
                guard byte == 0x5C else { continue }
                guard let escaped = current else { throw Failure.invalid }
                index += 1
                switch escaped {
                case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74: break
                case 0x75:
                    for _ in 0..<4 {
                        guard let digit = current, Self.isHexDigit(digit) else { throw Failure.invalid }
                        index += 1
                    }
                default: throw Failure.invalid
                }
            }
            if lenient { return }
            guard output.count + (index - start) <= outputLimit else { throw Failure.tooLarge }
            output.append(contentsOf: bytes[start..<index])
        }

        private static func isHexDigit(_ byte: UInt8) -> Bool {
            (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
        }
        private static func isDigit(_ byte: UInt8?) -> Bool { byte.map { (0x30...0x39).contains($0) } ?? false }

        private mutating func digits() throws {
            guard Self.isDigit(current) else { throw Failure.invalid }
            while Self.isDigit(current) { index += 1 }
        }

        private mutating func number() throws {
            let start = index
            if current == 0x2D { index += 1 }
            if current == 0x30 { index += 1 } else { try digits() }
            if current == 0x2E {
                index += 1
                try digits()
            }
            if current == 0x65 || current == 0x45 {
                index += 1
                if current == 0x2B || current == 0x2D { index += 1 }
                try digits()
            }
            if lenient { return }
            guard output.count + (index - start) <= outputLimit else { throw Failure.tooLarge }
            output.append(contentsOf: bytes[start..<index])
        }

        private mutating func literal(_ word: StaticString) throws {
            let count = word.utf8CodeUnitCount
            guard index + count <= bytes.count,
                  word.withUTF8Buffer({ $0.elementsEqual(bytes[index..<index + count]) }) else { throw Failure.invalid }
            index += count
            try emit(word)
        }
    }
}
