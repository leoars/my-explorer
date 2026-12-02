// SPDX-License-Identifier: Apache-2.0
import AppKit
import ExplorerCore

/// The Finder's tag colours in the app: their names in the current language (the tree's Tags
/// section and new tags of the same name) and the system colours they are drawn with.
@MainActor
enum FinderTagStyle {
    /// Where the tags seen are kept: the app's preferences, or the smoke test's own suite.
    static var seenDefaults: UserDefaults = .standard
    static var seen: SeenTags { SeenTags(defaults: seenDefaults) }

    /// The seven system colours, in the Finder's order.
    static let systemColors: [FinderTagColor] = [.red, .orange, .yellow, .green, .blue, .purple, .gray]

    static func name(_ color: FinderTagColor) -> String {
        switch color {
        case .red: L10n.text("tag.color.red")
        case .orange: L10n.text("tag.color.orange")
        case .yellow: L10n.text("tag.color.yellow")
        case .green: L10n.text("tag.color.green")
        case .blue: L10n.text("tag.color.blue")
        case .purple: L10n.text("tag.color.purple")
        case .gray: L10n.text("tag.color.gray")
        case .none: ""
        }
    }

    static var systemNames: Set<String> { Set(systemColors.map(name)) }

    /// The colour a new tag of this name takes: the system colour of that name in the current
    /// language, else the one it was seen with, else none.
    static func color(forNew name: String) -> FinderTagColor {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let system = systemColors.first(where: { self.name($0).caseInsensitiveCompare(trimmed) == .orderedSame }) { return system }
        return seen.color(of: trimmed)
    }

    static func nsColor(_ color: FinderTagColor) -> NSColor? {
        switch color {
        case .red: .systemRed
        case .orange: .systemOrange
        case .yellow: .systemYellow
        case .green: .systemGreen
        case .blue: .systemBlue
        case .purple: .systemPurple
        case .gray: .systemGray
        case .none: nil
        }
    }

    /// Notes what the list shows, for the tree's Tags section (the system colours are there already).
    static func record(_ tags: [FinderTag]) {
        guard !tags.isEmpty else { return }
        seen.record(tags, excluding: systemNames)
    }
}
