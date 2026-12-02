// SPDX-License-Identifier: Apache-2.0
import AppKit
import ExplorerCore
import ExplorerLocalization
import UniformTypeIdentifiers

/// The system's default apps, through Launch Services.
struct SystemDefaultApplications: DefaultApplicationSetting {
    func defaultApplication(for type: UTType) -> URL? { NSWorkspace.shared.urlForApplication(toOpen: type) }
    func setDefaultApplication(_ application: URL, for type: UTType) async throws {
        try await NSWorkspace.shared.setDefaultApplication(at: application, toOpen: type)
    }
}

/// The "Open With" submenu of the list, as the Finder's: filled only when it opens, since asking
/// the system for each file's apps takes a while.
@MainActor
enum OpenWithMenu {
    /// Where defaults are changed. Always the system's, except while the smoke test (App.swift,
    /// `testOpenWith`) puts one in memory here and gives the system's back when it ends.
    static var setting: any DefaultApplicationSetting = SystemDefaultApplications()
    static let identifier = NSUserInterfaceItemIdentifier("openWith.submenu")
    /// How long the last fill took; read only by the smoke test.
    private(set) static var lastFillDuration: Duration = .zero

    static func canOpen(_ entries: [FileEntry]) -> Bool {
        !entries.isEmpty && entries.allSatisfy { $0.url.isFileURL && !$0.canNavigate }
    }

    /// The item that carries the submenu; `delegate` fills it when it opens.
    static func item(delegate: NSMenuDelegate) -> NSMenuItem {
        let title = L10n.text("open_with.menu")
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.image = ExplorerStyle.symbol("app", description: title)
        let submenu = NSMenu(title: title)
        submenu.identifier = identifier
        submenu.delegate = delegate
        // An item, so AppKit draws the arrow before the first fill.
        submenu.addItem(withTitle: L10n.text("open_with.other"), action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    static func app(_ url: URL) -> OpenWithApp {
        var name = FileManager.default.displayName(atPath: url.path)
        if name.lowercased().hasSuffix(".app") { name = String(name.dropLast(4)) }
        return OpenWithApp(url: url, bundleIdentifier: Bundle(url: url)?.bundleIdentifier, name: name)
    }

    /// The kind and extension "Change the Default" and "Always open" are about, or nil.
    static func sharedKind(_ entries: [FileEntry]) -> (type: UTType, ext: String)? {
        guard !entries.contains(where: \.isAlias) else { return nil }
        let urls = entries.map(\.url)
        guard let ext = OpenWithChoices.sharedExtension(urls), let type = OpenWithChoices.sharedContentType(urls) else { return nil }
        return (type, ext)
    }

    /// The apps for these files. A shortcut (alias) would list the apps of the shortcut file, not
    /// of what it points to, so then only "Other…" is offered.
    static func choices(_ entries: [FileEntry]) -> OpenWithChoices.Result {
        guard entries.count <= OpenWithChoices.fileLimit, !entries.contains(where: \.isAlias) else { return .init() }
        let urls = entries.map(\.url)
        let workspace = NSWorkspace.shared
        return OpenWithChoices.make(perFile: urls.map { workspace.urlsForApplications(toOpen: $0).map(app) },
                                    defaults: urls.map { workspace.urlForApplication(toOpen: $0).map(app) },
                                    excluding: Set([Bundle.main.bundleIdentifier].compactMap { $0 }))
    }

    static func fill(_ menu: NSMenu, entries: [FileEntry], target: AnyObject, open: Selector, other: Selector, changeDefault: Selector) {
        let started = ContinuousClock.now
        menu.removeAllItems()
        let choices = choices(entries)
        func add(_ app: OpenWithApp, title: String) {
            let item = menu.addItem(withTitle: title, action: open, keyEquivalent: "")
            item.target = target
            item.representedObject = app.url
            let icon = NSWorkspace.shared.icon(forFile: app.url.path)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
        }
        if let app = choices.defaultApp {
            add(app, title: L10n.format("open_with.default", app.name))
            if !choices.others.isEmpty { menu.addItem(.separator()) }
        }
        for app in choices.others { add(app, title: app.name) }
        if choices.defaultApp != nil || !choices.others.isEmpty { menu.addItem(.separator()) }
        let otherItem = menu.addItem(withTitle: L10n.text("open_with.other"), action: other, keyEquivalent: "")
        otherItem.target = target
        if let kind = sharedKind(entries) {
            let change = menu.addItem(withTitle: L10n.format("open_with.change_default", kind.ext), action: changeDefault, keyEquivalent: "")
            change.target = target
        }
        lastFillDuration = ContinuousClock.now - started
    }
}
