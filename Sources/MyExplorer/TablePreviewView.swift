// SPDX-License-Identifier: Apache-2.0
import AppKit
import ExplorerCore

/// Rows and columns for the preview pane: the records of a CSV file, or what an archive holds.
struct PreviewGrid: Sendable {
    struct Column: Sendable {
        var title: String
        var alignsRight = false
    }
    var columns: [Column]
    var rows: [[String]]
    /// A first column with the number of each row.
    var numbered = false
}

/// Copies the selected rows as text, a tab between cells, as a spreadsheet takes them.
final class PreviewGridTableView: NSTableView {
    var rowText: ((Int) -> String)?

    @objc func copy(_ sender: Any?) { write(to: .general) }

    func write(to pasteboard: NSPasteboard) {
        guard let rowText, !selectedRowIndexes.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(selectedRowIndexes.map(rowText).joined(separator: "\n"), forType: .string)
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return !selectedRowIndexes.isEmpty }
        return super.validateUserInterfaceItem(item)
    }
}

/// A table in the preview pane, read-only: the header stays in place while the rows scroll, and
/// the columns are as wide as what they hold, within reason. With a source text there is a second
/// way of showing the file, as written.
@MainActor
final class TablePreviewView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let grid: PreviewGrid
    private let scrollView = NSScrollView()
    private let table = PreviewGridTableView()
    private let sourceView: MarkdownPreviewView?
    private let font: NSFont
    private(set) var mode: MarkdownPreviewView.Mode = .formatted
    private static let numberColumn = NSUserInterfaceItemIdentifier("number")
    private static let cell = NSUserInterfaceItemIdentifier("cell")

    init(grid: PreviewGrid, source: NSAttributedString?, sourceText: String, style: MarkdownRenderStyle, mode: MarkdownPreviewView.Mode, width: CGFloat) {
        self.grid = grid
        font = NSFont.systemFont(ofSize: style.baseSize * 0.95)
        sourceView = source.map { MarkdownPreviewView(formatted: $0, source: sourceText, style: style, mode: .formatted, width: width) }
        super.init(frame: NSRect(x: 0, y: 0, width: max(width, 120), height: 400))
        table.dataSource = self
        table.delegate = self
        // A tab or a line break inside a cell would be taken for the next cell or row.
        table.rowText = { [grid] row in
            guard grid.rows.indices.contains(row) else { return "" }
            return grid.rows[row].map { $0.contains(where: { $0 == "\t" || $0.isNewline }) ? $0.split(whereSeparator: { $0 == "\t" || $0.isNewline }).joined(separator: " ") : $0 }
                .joined(separator: "\t")
        }
        table.usesAlternatingRowBackgroundColors = true
        table.gridStyleMask = [.solidVerticalGridLineMask]
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        table.allowsColumnResizing = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.rowHeight = ceil(font.ascender - font.descender + font.leading) + 4
        table.intercellSpacing = NSSize(width: 10, height: 0)
        table.style = .plain
        table.setAccessibilityIdentifier("explorer.preview.table")
        let widths = Self.widths(for: grid, font: font)
        if grid.numbered {
            let column = NSTableColumn(identifier: Self.numberColumn)
            column.title = ""
            let digits = String(repeating: "8", count: max(2, String(grid.rows.count).count))
            column.width = ceil((digits as NSString).size(withAttributes: [.font: font]).width) + 8
            column.minWidth = column.width
            table.addTableColumn(column)
        }
        for (index, definition) in grid.columns.enumerated() {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c\(index)"))
            column.title = definition.title
            column.headerCell.alignment = definition.alignsRight ? .right : .left
            column.width = widths[index]
            column.minWidth = 30
            column.maxWidth = 2_000
            table.addTableColumn(column)
        }
        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        for child in [scrollView, sourceView].compactMap({ $0 as NSView? }) {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: leadingAnchor),
                child.trailingAnchor.constraint(equalTo: trailingAnchor),
                child.topAnchor.constraint(equalTo: topAnchor),
                child.bottomAnchor.constraint(equalTo: bottomAnchor)
            ])
        }
        setMode(mode)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// As wide as the title and the first rows ask, no narrower than a few letters and no wider
    /// than a third of a screen; the rest of a long cell is cut with an ellipsis.
    private static func widths(for grid: PreviewGrid, font: NSFont) -> [CGFloat] {
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        let header: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)]
        // Measuring is done on the main thread: fewer rows when there are many columns.
        let sample = grid.rows.prefix(max(4, min(40, 1_200 / max(1, grid.columns.count))))
        return grid.columns.indices.map { index in
            var width = (grid.columns[index].title as NSString).size(withAttributes: header).width
            for row in sample where index < row.count {
                // A cell is shown in one line, its line breaks as spaces.
                let line = row[index].prefix(80).split(whereSeparator: \.isNewline).joined(separator: " ")
                width = max(width, (line as NSString).size(withAttributes: attributes).width)
            }
            return min(360, max(36, ceil(width) + 6))
        }
    }

    func setMode(_ mode: MarkdownPreviewView.Mode) {
        self.mode = mode
        let showsTable = mode == .formatted || sourceView == nil
        scrollView.isHidden = !showsTable
        sourceView?.isHidden = showsTable
    }

    func tearDown() {
        table.dataSource = nil
        table.delegate = nil
        sourceView?.tearDown()
        removeFromSuperview()
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { grid.rows.count }

    private func text(row: Int, column: NSTableColumn) -> (String, NSTextAlignment, NSColor) {
        if column.identifier == Self.numberColumn { return ((row + 1).formatted(.number.grouping(.never)), .right, .tertiaryLabelColor) }
        guard let index = Int(column.identifier.rawValue.dropFirst()), grid.columns.indices.contains(index) else { return ("", .left, .labelColor) }
        let cells = grid.rows[row]
        let value = index < cells.count ? cells[index] : ""
        // One line per row: a line break inside a cell is shown as a space.
        let line = value.contains(where: \.isNewline) ? value.split(whereSeparator: \.isNewline).joined(separator: " ") : value
        return (line, grid.columns[index].alignsRight ? .right : .left, .labelColor)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, grid.rows.indices.contains(row) else { return nil }
        let field: NSTextField
        if let reused = tableView.makeView(withIdentifier: Self.cell, owner: nil) as? NSTextField {
            field = reused
        } else {
            field = NSTextField(labelWithString: "")
            field.identifier = Self.cell
            field.lineBreakMode = .byTruncatingTail
            field.cell?.usesSingleLineMode = true
            field.font = font
        }
        let (value, alignment, color) = text(row: row, column: tableColumn)
        field.stringValue = value
        field.alignment = alignment
        field.textColor = color
        field.toolTip = value.count > 40 ? String(value.prefix(400)) : nil
        return field
    }

    // MARK: - For the smoke test

    var showsTable: Bool { !scrollView.isHidden }
    var rowCount: Int { table.numberOfRows }
    var columnTitles: [String] { table.tableColumns.filter { $0.identifier != Self.numberColumn }.map(\.title) }
    var sourceText: String? { sourceView?.displayedText }
    var headerIsShown: Bool { table.headerView != nil && scrollView.documentView === table }
    func cell(row: Int, column: Int) -> String? {
        let columns = table.tableColumns.filter { $0.identifier != Self.numberColumn }
        guard grid.rows.indices.contains(row), columns.indices.contains(column) else { return nil }
        return text(row: row, column: columns[column]).0
    }
    func columnWidth(_ column: Int) -> CGFloat? {
        let columns = table.tableColumns.filter { $0.identifier != Self.numberColumn }
        return columns.indices.contains(column) ? columns[column].width : nil
    }
    /// What Copy puts on the pasteboard with these rows selected.
    func copiedText(rows: IndexSet) -> String? {
        table.selectRowIndexes(rows, byExtendingSelection: false)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        table.write(to: board)
        return board.string(forType: .string)
    }
}
