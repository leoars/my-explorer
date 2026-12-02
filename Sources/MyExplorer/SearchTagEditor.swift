// SPDX-License-Identifier: Apache-2.0
import AppKit
import ExplorerCore

@MainActor
enum SearchTagEditor {
    /// Posted after tags were changed here, with the items in `urls`, so their dots are read again.
    static let tagsChanged = Notification.Name("MyExplorer.tagsChanged")
    static func present(urls: [URL], owner: NSWindow) {
        guard !urls.isEmpty else { return }
        Task {
            do {
                let tags = try await Task.detached(priority: .userInitiated) {
                    var combined = Set<String>()
                    for url in urls { combined.formUnion(try FinderTags.read(url)) }
                    return combined.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                }.value
                guard owner.isVisible else { return }
                let alert = NSAlert()
                alert.messageText = L10n.text("search.tags_edit")
                alert.informativeText = L10n.text("search.tags") + " · " + (tags.isEmpty ? "—" : tags.joined(separator: ", "))
                let field = NSComboBox(frame: NSRect(x: 0, y: 0, width: 340, height: 30))
                field.addItems(withObjectValues: tags)
                field.completes = true
                field.placeholderString = L10n.text("search.tag_name")
                field.setAccessibilityLabel(L10n.text("search.tag_name"))
                alert.accessoryView = field
                alert.window.initialFirstResponder = field
                alert.addButton(withTitle: L10n.text("search.add"))
                alert.addButton(withTitle: L10n.text("search.remove"))
                alert.addButton(withTitle: L10n.text("dialog.cancel")).keyEquivalent = "\u{1b}"
                let response = await alert.beginSheetModal(for: owner)
                guard response == .alertFirstButtonReturn || response == .alertSecondButtonReturn else { return }
                let tag = field.stringValue
                let add = response == .alertFirstButtonReturn
                let color = add ? FinderTagStyle.color(forNew: tag) : .none
                // One item at a time, through the operations gate: a copy of an item under way
                // checks its attributes, so its tags wait for it.
                var failures: [String] = []
                for url in urls {
                    do { try await AppAutomation.commands.changeTag(tag, add: add, color: color, at: url) }
                    catch { failures.append(url.path + " — " + error.localizedDescription) }
                }
                NotificationCenter.default.post(name: Self.tagsChanged, object: nil, userInfo: ["urls": urls])
                if !failures.isEmpty { showError(failures.joined(separator: "\n"), owner: owner) }
            } catch { showError(error.localizedDescription, owner: owner) }
        }
    }

    static func showError(_ text: String, owner: NSWindow) {
        guard owner.isVisible else { return }
        let error = NSAlert()
        error.alertStyle = .warning
        error.messageText = text
        error.beginSheetModal(for: owner)
    }
}
