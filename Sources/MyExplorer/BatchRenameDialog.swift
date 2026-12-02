// SPDX-License-Identifier: Apache-2.0
import AppKit
import ExplorerCore
import ExplorerLocalization

/// Rename several items at once, as the Finder does: replace text, add text, or a name with a
/// number, with a preview that follows what is typed. The button stays off while any new name is
/// a problem; names that would start with a dot (hidden) are asked about before renaming.
@MainActor
final class BatchRenameDialog: NSObject, NSTextFieldDelegate {
    let alert = NSAlert()
    let mode = NSPopUpButton()
    let find = NSTextField(string: "")
    let replacement = NSTextField(string: "")
    let caseSensitive = NSButton(checkboxWithTitle: L10n.text("batch.rename.case"), target: nil, action: nil)
    let text = NSTextField(string: "")
    let position = NSPopUpButton()
    let base = NSTextField(string: "")
    let start = NSTextField(string: "1")
    let preview = NSTextField(wrappingLabelWithString: "")
    private let sources: [URL]
    private let names: [String]
    private var rows: [NSView] = []
    /// How many lines the preview shows before "and N more".
    static let previewLines = 8

    /// `names` lists everything in the folder, hidden items included.
    init(sources: [URL], names: [String]) {
        self.sources = sources
        self.names = names
        super.init()
        alert.messageText = L10n.text("batch.rename.title")
        alert.addButton(withTitle: "")
        alert.addButton(withTitle: L10n.text("dialog.cancel"))
        mode.addItems(withTitles: ["batch.rename.mode.replace", "batch.rename.mode.add", "batch.rename.mode.format"].map(L10n.text))
        mode.target = self; mode.action = #selector(changed)
        mode.setAccessibilityLabel(L10n.text("batch.rename.title"))
        position.addItems(withTitles: [L10n.text("batch.rename.after"), L10n.text("batch.rename.before")])
        position.target = self; position.action = #selector(changed)
        caseSensitive.target = self; caseSensitive.action = #selector(changed)
        let first = sources.first.map { BatchRename.parts($0.lastPathComponent, isFolder: BatchRename.isFolder($0)).stem } ?? ""
        base.stringValue = first
        for field in [find, replacement, text, base, start] {
            field.delegate = self
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: 280).isActive = true
        }
        find.setAccessibilityLabel(L10n.text("batch.rename.find"))
        replacement.setAccessibilityLabel(L10n.text("batch.rename.replace_with"))
        text.setAccessibilityLabel(L10n.text("batch.rename.text"))
        base.setAccessibilityLabel(L10n.text("batch.rename.base"))
        start.setAccessibilityLabel(L10n.text("batch.rename.start"))
        func row(_ label: String, _ views: [NSView]) -> NSView {
            let title = NSTextField(labelWithString: L10n.text(label))
            title.alignment = .right
            title.translatesAutoresizingMaskIntoConstraints = false
            title.widthAnchor.constraint(equalToConstant: 120).isActive = true
            let stack = NSStackView(views: [title] + views)
            stack.spacing = 8
            return stack
        }
        rows = [row("batch.rename.find", [find]), row("batch.rename.replace_with", [replacement]), row("", [caseSensitive]),
                row("batch.rename.text", [text, position]),
                row("batch.rename.base", [base]), row("batch.rename.start", [start])]
        preview.textColor = .secondaryLabelColor
        preview.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        preview.preferredMaxLayoutWidth = 460
        let stack = NSStackView(views: [row("batch.rename.mode", [mode])] + rows + [preview])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        stack.setFrameSize(stack.fittingSize)
        alert.accessoryView = stack
        update()
    }

    var rule: BatchRenameRule {
        switch mode.indexOfSelectedItem {
        case 1: .add(text: text.stringValue, position: position.indexOfSelectedItem == 1 ? .before : .after)
        case 2: .format(base: base.stringValue, start: Int(start.stringValue.trimmingCharacters(in: .whitespaces)) ?? 1)
        default: .replace(find: find.stringValue, with: replacement.stringValue, caseSensitive: caseSensitive.state == .on)
        }
    }

    var plan: BatchRenamePlan { BatchRenamePlan.make(sources, rule: rule, names: names) }
    var confirmButton: NSButton { alert.buttons[0] }

    func controlTextDidChange(_ obj: Notification) { update() }
    @objc private func changed(_ sender: Any?) { update() }

    func update() {
        let selected = mode.indexOfSelectedItem
        for (index, view) in rows.enumerated() {
            view.isHidden = switch selected { case 1: index != 3; case 2: index < 4; default: index > 2 }
        }
        let plan = self.plan
        let language = L10n.current
        var lines = plan.rows.prefix(Self.previewLines).map { row -> String in
            var line = row.source.lastPathComponent + "  →  " + row.name
            if let problem = row.problem { line += "  — " + Self.describe(problem) }
            else if row.warning != nil { line += "  — " + L10n.text("batch.rename.warning.hidden") }
            return line
        }
        if plan.rows.count > Self.previewLines { lines.append(L10n.format("batch.rename.more", language.number(plan.rows.count - Self.previewLines))) }
        if plan.problems.contains(.severalFolders) { lines = [L10n.text("batch.rename.problem.several")] }
        preview.stringValue = lines.joined(separator: "\n")
        confirmButton.title = language.text("batch.rename.button.\(language.pluralCategory(plan.changes.count))", language.number(plan.changes.count))
        confirmButton.isEnabled = plan.canRun
        alert.accessoryView?.setFrameSize(alert.accessoryView?.fittingSize ?? .zero)
        alert.layout()
    }

    static func describe(_ problem: BatchRenamePlan.Problem) -> String {
        switch problem {
        case .invalidName: L10n.text("batch.rename.problem.invalid")
        case .duplicate: L10n.text("batch.rename.problem.duplicate")
        case .exists: L10n.text("batch.rename.problem.exists")
        case .tooLong: L10n.text("batch.rename.problem.too_long")
        case .severalFolders: L10n.text("batch.rename.problem.several")
        }
    }

    /// Shows the sheet; `accepted` gets the plan once confirmed (and, for names that become hidden,
    /// confirmed again).
    func begin(on window: NSWindow, accepted: @escaping @MainActor (BatchRenamePlan) -> Void) {
        alert.beginSheetModal(for: window) { [self] response in
            guard response == .alertFirstButtonReturn else { return }
            let plan = self.plan
            guard plan.canRun else { return }
            Self.confirmHidden(plan, on: window) { accepted(plan) }
        }
        alert.window.makeFirstResponder(find)
    }

    static func confirmHidden(_ plan: BatchRenamePlan, on window: NSWindow, then go: @escaping @MainActor () -> Void) {
        guard !plan.warnings.isEmpty else { go(); return }
        let language = L10n.current
        let question = NSAlert()
        question.alertStyle = .warning
        question.messageText = language.text("batch.rename.confirm_hidden.\(language.pluralCategory(plan.warnings.count))", language.number(plan.warnings.count))
        question.addButton(withTitle: L10n.text("command.rename_plain"))
        question.addButton(withTitle: L10n.text("dialog.cancel"))
        // After the first sheet has gone.
        DispatchQueue.main.async {
            question.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { go() } }
        }
    }
}
