// SPDX-License-Identifier: Apache-2.0
import Foundation

/// A Jupyter notebook (`.ipynb`, format 4) turned into Markdown, so the preview pane shows it as
/// it shows a Markdown file: the text cells as written, the code cells and what they printed as
/// code blocks. Nothing in it is run, and the pictures among its outputs are only mentioned.
public enum NotebookDocument {
    public static let outputLimit = 4_000

    public static func isNotebook(_ url: URL) -> Bool { url.pathExtension.lowercased() == "ipynb" }

    /// Nil when the text is not a notebook. `imageNote` stands for an output that is a picture.
    public static func markdown(from text: String, imageNote: String) -> String? {
        parts(from: text, imageNote: imageNote).map { $0.map(\.text).joined(separator: "\n\n") + "\n" }
    }

    /// The notebook as the pane shows it. Each cell is read on its own, as Jupyter does: a code
    /// fence or an HTML block left open in one cell ends with it, and does not take the cells
    /// after it. (A notebook with footnotes is read as one text, so that they keep their numbers.)
    public static func document(from text: String, imageNote: String) -> MarkdownDocument? {
        guard let parts = parts(from: text, imageNote: imageNote) else { return nil }
        // A footnote and what it refers to may be in different cells.
        if parts.contains(where: { $0.written && definesFootnote($0.text) }) {
            return MarkdownDocument.parse(parts.map(\.text).joined(separator: "\n\n") + "\n")
        }
        var blocks: [MarkdownBlock] = []
        // Two cells may have a heading of the same name: the second is told apart, as in one text.
        var anchors: [String: Int] = [:]
        for part in parts {
            if Task.isCancelled { return nil }
            for block in MarkdownDocument.parse(part.text).blocks {
                guard case .heading(let level, let content, _) = block else { blocks.append(block); continue }
                let base = MarkdownDocument.slug(MarkdownDocument.plainText(content))
                let seen = anchors[base, default: 0]
                anchors[base] = seen + 1
                blocks.append(.heading(level: level, content: content, anchor: seen == 0 ? base : "\(base)-\(seen)"))
            }
        }
        return MarkdownDocument(blocks: blocks)
    }

    /// A line that starts a footnote, `[^name]: …`. A `[^` anywhere else (a pattern such as
    /// `[^a-z]`) is not one.
    static func definesFootnote(_ text: String) -> Bool {
        text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline).contains { line in
            let start = line.drop { $0 == " " }
            guard line.count - start.count <= 3, start.hasPrefix("[^"), let close = start.firstIndex(of: "]") else { return false }
            let label = start[start.index(start.startIndex, offsetBy: 2)..<close]
            let after = start.index(after: close)
            return !label.isEmpty && !label.contains(where: \.isWhitespace) && after < start.endIndex && start[after] == ":"
        }
    }

    /// One piece of Markdown for each cell and for each thing a cell printed; `written` marks a
    /// cell of text, which is Markdown as its author wrote it.
    static func parts(from text: String, imageNote: String) -> [(text: String, written: Bool)]? {
        guard let root = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let cells = root["cells"] as? [[String: Any]] else { return nil }
        let metadata = root["metadata"] as? [String: Any]
        let named = ((metadata?["language_info"] as? [String: Any])?["name"] as? String)
            ?? ((metadata?["kernelspec"] as? [String: Any])?["language"] as? String) ?? "python"
        // What follows the fence is one word: the highlighter is asked by name.
        let language = String(named.lowercased().prefix { $0.isLetter || $0.isNumber || $0 == "+" || $0 == "#" || $0 == "-" })
        var parts: [(text: String, written: Bool)] = []
        for cell in cells {
            if Task.isCancelled { return nil }
            let source = joined(cell["source"])
            switch cell["cell_type"] as? String {
            case "markdown":
                if !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append((source, true)) }
            case "code":
                if !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append((fenced(source, language: language), false)) }
                for output in cell["outputs"] as? [[String: Any]] ?? [] {
                    if let shown = self.output(output, imageNote: imageNote) { parts.append((shown, false)) }
                }
            default:
                if !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append((fenced(source, language: ""), false)) }
            }
        }
        // Nothing to show: Quick Look keeps the file.
        return parts.isEmpty ? nil : parts
    }

    /// A notebook writes a text as one string or as its lines.
    private static func joined(_ value: Any?) -> String {
        if let text = value as? String { return text }
        return (value as? [Any])?.compactMap { $0 as? String }.joined() ?? ""
    }

    private static func output(_ output: [String: Any], imageNote: String) -> String? {
        var text = ""
        switch output["output_type"] as? String {
        case "stream":
            text = withoutEscapes(joined(output["text"]))
        case "error":
            let lines = (output["traceback"] as? [Any])?.compactMap { $0 as? String } ?? []
            text = lines.isEmpty ? [output["ename"] as? String, output["evalue"] as? String].compactMap { $0 }.joined(separator: ": ") : lines.joined(separator: "\n")
            text = withoutEscapes(text)
        default:
            let data = output["data"] as? [String: Any] ?? [:]
            if data.keys.contains(where: { $0.hasPrefix("image/") }) { return "*" + imageNote + "*" }
            text = joined(data["text/plain"])
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if text.count > outputLimit { text = String(text.prefix(outputLimit)) + "\n…" }
        return fenced(text, language: "")
    }

    /// The colors a terminal would show an error in (`ESC [ … m`) are not text.
    private static func withoutEscapes(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        var scalars = text.unicodeScalars.makeIterator()
        while let scalar = scalars.next() {
            guard scalar == "\u{1B}" else { result.append(scalar); continue }
            switch scalars.next() {
            case "[":
                while let next = scalars.next(), !(0x40...0x7E).contains(next.value) {}
            case "]":
                // A title for the terminal's window, up to a bell or to ESC \.
                while let next = scalars.next(), next != "\u{07}" {
                    if next == "\u{1B}" { _ = scalars.next(); break }
                }
            default: break
            }
        }
        return String(result)
    }

    /// A code block whose fence is longer than any run of backticks inside it.
    private static func fenced(_ text: String, language: String) -> String {
        var longest = 0, run = 0
        for character in text {
            run = character == "`" ? run + 1 : 0
            longest = max(longest, run)
        }
        let fence = String(repeating: "`", count: max(3, longest + 1))
        return fence + language + "\n" + (text.hasSuffix("\n") ? text : text + "\n") + fence
    }
}
