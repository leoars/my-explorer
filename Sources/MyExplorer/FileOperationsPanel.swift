// SPDX-License-Identifier: Apache-2.0
import AppKit
import ExplorerCore
import ExplorerLocalization

/// One file operation under way: its own progress, pause, cancellation and window to report to.
/// Several run at the same time, as in Windows; those on the same items take turns.
@MainActor
final class FileJob {
    let id = UUID()
    var titleKey: String
    weak var owner: ExplorerWindowController?
    let tabID: UUID?
    let control: LocalTransferControl?
    var task: Task<Void, Never>?
    var cancelling = false
    var lastUpdate = Date.distantPast
    /// The question it is asking now (a conflict, a deletion to confirm) and how to withdraw it.
    var decision: (alert: NSAlert, cancel: () -> Void)?
    var reveal: Task<Void, Never>?
    let row: FileJobRow

    init(titleKey: String, owner: ExplorerWindowController?, control: LocalTransferControl?) {
        self.titleKey = titleKey; self.owner = owner; self.control = control
        tabID = owner?.workspace.activeID
        row = FileJobRow(pausable: control != nil)
        row.title.stringValue = L10n.text(titleKey)
    }

    /// The title, with "3 of 10" when the operation counts its items.
    func show(items completed: Int? = nil, of total: Int? = nil) {
        let base = L10n.text(cancelling ? "operation.cancelling" : titleKey)
        if let completed, let total {
            row.title.stringValue = base + " · " + L10n.format("cloud.transfer.items", L10n.current.number(completed), L10n.current.number(total))
        } else { row.title.stringValue = base }
    }
    func show(bytes completed: Int64, of total: Int64?, name: String) {
        row.detail.stringValue = L10n.format("cloud.transfer.item", name, L10n.current.bytes(completed))
        if let total, total > 0 { row.setProgress(Double(completed), of: Double(total)) }
    }
    func relocalize() {
        show()
        row.cancel.title = L10n.text("dialog.cancel")
        row.pause?.title = L10n.text(control?.isPaused == true ? "operation.resume" : "operation.pause")
        row.title.font = ExplorerStyle.font(.menus)
    }
}

@MainActor
final class FileJobRow: NSView {
    let title = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")
    let bar = NSProgressIndicator()
    let cancel: NSButton
    let pause: NSButton?
    var onCancel: (() -> Void)?
    var onPause: (() -> Void)?

    init(pausable: Bool) {
        cancel = NSButton(title: L10n.text("dialog.cancel"), target: nil, action: nil)
        pause = pausable ? NSButton(title: L10n.text("operation.pause"), target: nil, action: nil) : nil
        super.init(frame: NSRect(x: 0, y: 0, width: 492, height: 112))
        title.font = ExplorerStyle.font(.menus)
        title.lineBreakMode = .byTruncatingTail
        detail.lineBreakMode = .byTruncatingMiddle
        bar.style = .bar; bar.isIndeterminate = true; bar.startAnimation(nil)
        cancel.target = self; cancel.action = #selector(cancelPressed); cancel.bezelStyle = .rounded
        pause?.target = self; pause?.action = #selector(pausePressed); pause?.bezelStyle = .rounded
        let buttons = NSStackView(views: [pause, cancel].compactMap { $0 })
        buttons.spacing = 14
        for view in [title, detail, bar, buttons] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 492),
            title.topAnchor.constraint(equalTo: topAnchor),
            title.leadingAnchor.constraint(equalTo: leadingAnchor), title.trailingAnchor.constraint(equalTo: trailingAnchor),
            detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 6),
            detail.leadingAnchor.constraint(equalTo: leadingAnchor), detail.trailingAnchor.constraint(equalTo: trailingAnchor),
            bar.topAnchor.constraint(equalTo: detail.bottomAnchor, constant: 8),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor), bar.trailingAnchor.constraint(equalTo: trailingAnchor),
            buttons.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 14),
            buttons.trailingAnchor.constraint(equalTo: trailingAnchor),
            buttons.bottomAnchor.constraint(equalTo: bottomAnchor)
        ] + [pause, cancel].compactMap { $0?.widthAnchor.constraint(equalToConstant: 126) })
    }
    required init?(coder: NSCoder) { nil }

    func setProgress(_ value: Double, of total: Double) {
        bar.stopAnimation(nil); bar.isIndeterminate = false
        bar.minValue = 0; bar.maxValue = total; bar.doubleValue = value
    }
    @objc private func cancelPressed() { onCancel?() }
    @objc private func pausePressed() { onPause?() }
}

/// The window of the operations under way: one row each, as in Windows. It appears when one of
/// them lasts, or has something to ask, and goes when the last one ends.
@MainActor
final class FileOperationsPanel {
    let window: NSPanel
    private let stack = NSStackView()

    init(delegate: NSWindowDelegate) {
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 540, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = L10n.text("operation.title")
        // A long operation stays in view when the person switches to another application.
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.delegate = delegate
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 22
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 24, right: 24)
        window.contentView = stack
        DialogPlacement.center(window)
    }

    var rows: [FileJobRow] { stack.arrangedSubviews.compactMap { $0 as? FileJobRow } }

    func add(_ row: FileJobRow) {
        guard !rows.contains(row) else { return }
        if !rows.isEmpty {
            let line = NSBox(); line.boxType = .separator
            line.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(line)
            line.widthAnchor.constraint(equalToConstant: 492).isActive = true
        }
        stack.addArrangedSubview(row)
        fit()
    }
    func remove(_ row: FileJobRow) {
        guard let index = stack.arrangedSubviews.firstIndex(of: row) else { return }
        // The line above the row, or the one below the first row.
        let views = stack.arrangedSubviews
        let line = index > 0 ? views[index - 1] : (views.count > 1 ? views[1] : nil)
        row.removeFromSuperview()
        if let line = line as? NSBox { line.removeFromSuperview() }
        fit()
    }
    /// The panel grows and shrinks with its rows, keeping its top where it is.
    private func fit() {
        stack.layoutSubtreeIfNeeded()
        let size = stack.fittingSize
        let top = window.frame.maxY
        window.setContentSize(NSSize(width: 540, height: max(120, size.height)))
        if window.isVisible { window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top)) }
    }
    func relocalize() { window.title = L10n.text("operation.title") }
}
