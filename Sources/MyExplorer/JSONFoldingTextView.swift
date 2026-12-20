// SPDX-License-Identifier: Apache-2.0
import AppKit
import ExplorerCore
import ExplorerLocalization

extension NSAttributedString.Key {
    /// On the bracket that opens a level: its place in the document's list of levels.
    static let jsonFoldOpen = NSAttributedString.Key("io.github.leoars.myexplorer.json.fold.open")
    /// On the bracket that closes it: the same number.
    static let jsonFoldClose = NSAttributedString.Key("io.github.leoars.myexplorer.json.fold.close")
    /// On the mark that stands for a collapsed level: the text it stands for.
    static let jsonFoldHidden = NSAttributedString.Key("io.github.leoars.myexplorer.json.fold.hidden")
}

/// What a collapsed level holds, kept on the mark shown in its place. A level collapsed inside it
/// stays collapsed there.
final class JSONFoldedText: NSObject {
    let content: NSAttributedString
    init(_ content: NSAttributedString) { self.content = content }
}

enum JSONFoldMarks {
    static let placeholder = "…"

    /// The laid-out text with each level's brackets marked, so they are found wherever the text
    /// around them moves to. Run off the main thread.
    nonisolated static func mark(_ text: NSAttributedString, regions: [JSONFoldRegion]) -> NSAttributedString {
        // Written from start to end: adding an attribute in the middle of a text that is already
        // in thousands of colored pieces costs more with each piece.
        var brackets: [(location: Int, key: NSAttributedString.Key, index: Int)] = []
        brackets.reserveCapacity(regions.count * 2)
        for (index, region) in regions.enumerated() where region.open >= 0 && region.open < region.close && region.close < text.length {
            brackets.append((region.open, .jsonFoldOpen, index))
            brackets.append((region.close, .jsonFoldClose, index))
        }
        brackets.sort { $0.location < $1.location }
        let marked = NSMutableAttributedString()
        var cursor = 0
        for bracket in brackets where bracket.location >= cursor {
            if Task.isCancelled { return text }
            marked.append(text.attributedSubstring(from: NSRange(location: cursor, length: bracket.location - cursor)))
            var attributes = text.attributes(at: bracket.location, effectiveRange: nil)
            attributes[bracket.key] = NSNumber(value: bracket.index)
            marked.append(NSAttributedString(string: (text.string as NSString).substring(with: NSRange(location: bracket.location, length: 1)), attributes: attributes))
            cursor = bracket.location + 1
        }
        marked.append(text.attributedSubstring(from: NSRange(location: cursor, length: text.length - cursor)))
        return marked
    }

    /// The mark shown between the brackets of a collapsed level.
    static func collapsed(_ content: NSAttributedString, attributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
        var attributes = attributes
        attributes[.jsonFoldOpen] = nil
        attributes[.jsonFoldClose] = nil
        attributes[.jsonFoldHidden] = JSONFoldedText(content)
        attributes[.foregroundColor] = NSColor.secondaryLabelColor
        return NSAttributedString(string: placeholder, attributes: attributes)
    }

    /// The text with every collapsed level opened again, however deep.
    static func expanded(_ text: NSAttributedString) -> NSAttributedString {
        var collapsed = false
        let whole = NSRange(location: 0, length: text.length)
        text.enumerateAttribute(.jsonFoldHidden, in: whole, options: .longestEffectiveRangeNotRequired) { value, _, stop in
            if value != nil { collapsed = true; stop.pointee = true }
        }
        guard collapsed else { return text }
        let result = NSMutableAttributedString()
        text.enumerateAttribute(.jsonFoldHidden, in: whole) { value, range, _ in
            if let hidden = value as? JSONFoldedText {
                // One mark per level, even where two marks touch.
                for _ in 0..<range.length { result.append(expanded(hidden.content)) }
            } else {
                result.append(text.attributedSubstring(from: range))
            }
        }
        return result
    }
}

/// A laid-out JSON file whose objects and arrays collapse: a triangle in the margin of the line
/// where each one opens, and "…" between the brackets of a collapsed one. Copying takes the text
/// in full, as if nothing were collapsed.
final class JSONFoldingTextView: MarkdownTextView {
    /// The document's levels, as the brackets' marks number them.
    var regions: [JSONFoldRegion] = []
    /// The margin the triangles are drawn in, before the text.
    static let gutter: CGFloat = 16

    private var storageLength: Int { textStorage?.length ?? 0 }

    // MARK: - State

    /// Where the brackets that open a level are, in the text as shown.
    var foldLocations: [Int] {
        guard let storage = textStorage else { return [] }
        var found: [Int] = []
        storage.enumerateAttribute(.jsonFoldOpen, in: NSRange(location: 0, length: storage.length), options: .longestEffectiveRangeNotRequired) { value, range, _ in
            if value != nil { found.append(contentsOf: range.location..<NSMaxRange(range)) }
        }
        return found
    }

    var collapsedCount: Int {
        guard let storage = textStorage else { return 0 }
        var count = 0
        storage.enumerateAttribute(.jsonFoldHidden, in: NSRange(location: 0, length: storage.length), options: .longestEffectiveRangeNotRequired) { value, range, _ in
            if value != nil { count += range.length }
        }
        return count
    }

    func isCollapsed(at location: Int) -> Bool {
        guard let storage = textStorage, location >= 0, location + 1 < storage.length else { return false }
        return storage.attribute(.jsonFoldHidden, at: location + 1, effectiveRange: nil) != nil
    }

    /// The whole document, whatever is collapsed.
    var fullText: String { JSONFoldMarks.expanded(shownText).string }

    /// The text as shown, apart from the view: taking many pieces out of a text storage is slow.
    private var shownText: NSAttributedString { textStorage.map { NSAttributedString(attributedString: $0) } ?? NSAttributedString() }

    // MARK: - Collapsing

    /// Collapses the level whose bracket is at `location`, or opens it again.
    @discardableResult
    func toggle(at location: Int) -> Bool {
        guard let storage = textStorage, location >= 0, location + 1 < storage.length,
              let index = storage.attribute(.jsonFoldOpen, at: location, effectiveRange: nil) as? NSNumber else { return false }
        let replaced: NSRange, replacement: NSAttributedString
        if let hidden = storage.attribute(.jsonFoldHidden, at: location + 1, effectiveRange: nil) as? JSONFoldedText {
            replaced = NSRange(location: location + 1, length: 1)
            replacement = hidden.content
        } else {
            guard let close = closing(of: index, after: location, in: storage), close > location + 1 else { return false }
            replaced = NSRange(location: location + 1, length: close - location - 1)
            replacement = JSONFoldMarks.collapsed(storage.attributedSubstring(from: replaced),
                                                  attributes: storage.attributes(at: location, effectiveRange: nil))
        }
        let selection = selectedRange()
        storage.beginEditing()
        storage.replaceCharacters(in: replaced, with: replacement)
        storage.endEditing()
        // A selection that reached into what changed would point at other text now.
        if NSMaxRange(selection) > replaced.location { setSelectedRange(NSRange(location: min(location + 1, storage.length), length: 0)) }
        needsDisplay = true
        return true
    }

    private func closing(of index: NSNumber, after location: Int, in storage: NSTextStorage) -> Int? {
        var found: Int?
        let rest = NSRange(location: location + 1, length: storage.length - location - 1)
        storage.enumerateAttribute(.jsonFoldClose, in: rest, options: .longestEffectiveRangeNotRequired) { value, range, stop in
            if let value = value as? NSNumber, value == index { found = range.location; stop.pointee = true }
        }
        return found
    }

    /// Leaves the members of the document in sight and collapses what each one holds; a file of
    /// several values (JSON Lines), or one with nothing inside its members, collapses the values.
    func collapseAll() {
        guard !regions.isEmpty else { return }
        let full = JSONFoldMarks.expanded(shownText)
        let single = regions.lazy.filter { $0.depth == 0 }.prefix(2).count == 1
        let level = single && regions.contains(where: { $0.depth == 1 }) ? 1 : 0
        let result = NSMutableAttributedString()
        var cursor = 0
        for region in regions where region.depth == level && region.open >= cursor && region.close < full.length {
            result.append(full.attributedSubstring(from: NSRange(location: cursor, length: region.open + 1 - cursor)))
            let inside = NSRange(location: region.open + 1, length: region.close - region.open - 1)
            result.append(JSONFoldMarks.collapsed(full.attributedSubstring(from: inside), attributes: full.attributes(at: region.open, effectiveRange: nil)))
            cursor = region.close
        }
        result.append(full.attributedSubstring(from: NSRange(location: cursor, length: full.length - cursor)))
        replaceAll(with: result)
    }

    func expandAll() {
        guard collapsedCount > 0 else { return }
        replaceAll(with: JSONFoldMarks.expanded(shownText))
    }

    private func replaceAll(with text: NSAttributedString) {
        // A new storage: replacing the whole of one that holds thousands of colored pieces takes
        // seconds, and handing the layout another takes none.
        guard let layoutManager else { return }
        layoutManager.replaceTextStorage(NSTextStorage(attributedString: text))
        setSelectedRange(NSRange(location: 0, length: 0))
        needsDisplay = true
    }

    @objc func collapseAllLevels(_ sender: Any?) { collapseAll() }
    @objc func expandAllLevels(_ sender: Any?) { expandAll() }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(collapseAllLevels(_:)): return !regions.isEmpty
        case #selector(expandAllLevels(_:)): return collapsedCount > 0
        default: return super.validateMenuItem(menuItem)
        }
    }

    /// The items a right-click adds for a document that has levels.
    func addFoldItems(to menu: NSMenu) {
        guard !regions.isEmpty, !menu.items.contains(where: { $0.action == #selector(collapseAllLevels(_:)) }) else { return }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        for (key, action) in [("preview.json.collapse_all", #selector(collapseAllLevels(_:))), ("preview.json.expand_all", #selector(expandAllLevels(_:)))] {
            let item = NSMenuItem(title: L10n.text(key), action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
    }

    // MARK: - Copying

    /// What is copied or dragged is the document's text, not the marks of what is collapsed.
    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string, let storage = textStorage else { return super.writeSelection(to: pboard, type: type) }
        let pieces = selectedRanges.map(\.rangeValue).filter { $0.length > 0 && NSMaxRange($0) <= storage.length }
        guard !pieces.isEmpty else { return false }
        let shown = shownText
        return pboard.setString(pieces.map { JSONFoldMarks.expanded(shown.attributedSubstring(from: $0)).string }.joined(separator: "\n"), forType: .string)
    }

    // MARK: - Margin

    /// The first line of the paragraph `location` is in, in this view's coordinates.
    private func firstLineRect(ofParagraphAt location: Int) -> NSRect? {
        guard let layoutManager, let storage = textStorage, location < storage.length else { return nil }
        let paragraph = (storage.string as NSString).paragraphRange(for: NSRange(location: location, length: 0))
        let glyph = layoutManager.glyphIndexForCharacter(at: paragraph.location)
        guard glyph < layoutManager.numberOfGlyphs else { return nil }
        let origin = textContainerOrigin
        return layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).offsetBy(dx: origin.x, dy: origin.y)
    }

    /// Where the triangle of the level that opens at `location` is drawn.
    func markerRect(forFoldAt location: Int) -> NSRect? {
        guard let line = firstLineRect(ofParagraphAt: location) else { return nil }
        return NSRect(x: textContainerOrigin.x, y: line.minY, width: Self.gutter, height: line.height)
    }

    /// The level a click at `point` collapses or opens: the one that opens in the line whose
    /// margin was clicked, or the collapsed one whose "…" was clicked.
    func foldLocation(at point: NSPoint) -> Int? {
        guard let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else { return nil }
        let origin = textContainerOrigin
        let inContainer = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        let glyph = layoutManager.glyphIndex(for: inContainer, in: textContainer)
        var lineGlyphs = NSRange()
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &lineGlyphs)
        guard inContainer.y >= line.minY, inContainer.y < line.maxY else { return nil }
        if inContainer.x < Self.gutter {
            let characters = layoutManager.characterRange(forGlyphRange: lineGlyphs, actualGlyphRange: nil)
            let paragraph = (storage.string as NSString).paragraphRange(for: NSRange(location: characters.location, length: 0))
            guard paragraph.location == characters.location else { return nil }
            var found: Int?
            storage.enumerateAttribute(.jsonFoldOpen, in: paragraph, options: .longestEffectiveRangeNotRequired) { value, range, stop in
                if value != nil { found = range.location; stop.pointee = true }
            }
            return found
        }
        let character = layoutManager.characterIndexForGlyph(at: glyph)
        guard character > 0, character < storage.length, storage.attribute(.jsonFoldHidden, at: character, effectiveRange: nil) != nil,
              layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer).contains(inContainer) else { return nil }
        return character - 1
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 1, let location = foldLocation(at: convert(event.locationInWindow, from: nil)), toggle(at: location) { return }
        super.mouseDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !regions.isEmpty, let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else { return }
        let origin = textContainerOrigin
        let visible = dirtyRect.intersection(visibleRect).offsetBy(dx: -origin.x, dy: -origin.y)
        guard !visible.isEmpty else { return }
        let glyphs = layoutManager.glyphRange(forBoundingRect: visible, in: textContainer)
        let characters = (storage.string as NSString).paragraphRange(for: layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil))
        NSColor.secondaryLabelColor.setFill()
        storage.enumerateAttribute(.jsonFoldOpen, in: characters, options: .longestEffectiveRangeNotRequired) { value, range, _ in
            guard value != nil else { return }
            for location in range.location..<NSMaxRange(range) {
                guard let rect = markerRect(forFoldAt: location), rect.intersects(dirtyRect) else { continue }
                let half = min(4.5, rect.height * 0.28), quarter = half * 0.62
                let x = rect.midX, y = rect.midY
                let triangle = NSBezierPath()
                if isCollapsed(at: location) {
                    triangle.move(to: NSPoint(x: x - quarter, y: y - half))
                    triangle.line(to: NSPoint(x: x - quarter, y: y + half))
                    triangle.line(to: NSPoint(x: x + quarter, y: y))
                } else {
                    triangle.move(to: NSPoint(x: x - half, y: y - quarter))
                    triangle.line(to: NSPoint(x: x + half, y: y - quarter))
                    triangle.line(to: NSPoint(x: x, y: y + quarter))
                }
                triangle.close()
                triangle.fill()
            }
        }
    }
}
