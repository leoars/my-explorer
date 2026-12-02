// SPDX-License-Identifier: Apache-2.0
import Foundation

/// What to show for items another app, the Dock or `open -a` hands to My Explorer: a folder opens
/// as itself; a file (or a package, such as an app) opens the folder that holds it, selected.
/// Several items of the same folder share one target, in the order they arrived.
public enum ExternalOpen {
    public enum Kind: Sendable, Equatable { case folder, item }

    public struct Target: Equatable, Sendable {
        public let folder: URL
        /// The items to select, in arrival order; empty when the folder itself was asked for.
        public private(set) var selection: [URL]
        public var selectedIdentities: Set<String> { Set(selection.map(\.explorerIdentity)) }
        /// A hidden item asked for only shows, and stays selected, in a tab that shows hidden items.
        public var needsHidden: Bool { selection.contains(where: ExternalOpen.isHidden) }
        public init(folder: URL, selection: [URL] = []) { self.folder = folder; self.selection = selection }
        mutating func select(_ url: URL) {
            guard !selection.contains(where: { $0.explorerIdentity == url.explorerIdentity }) else { return }
            selection.append(url)
        }
    }

    public struct Plan: Equatable, Sendable {
        public var targets: [Target] = []
        /// Local items that no longer exist (or cannot be read).
        public var missing: [URL] = []
        /// URLs that are not local files.
        public var ignored: [URL] = []
        public init() {}
    }

    /// `kind` says what is at a local URL, or nil when nothing is there.
    public static func plan(_ urls: [URL], kind: (URL) -> Kind? = systemKind) -> Plan {
        var plan = Plan()
        var index: [String: Int] = [:]
        for url in urls {
            guard url.isFileURL else { plan.ignored.append(url); continue }
            let url = url.standardizedFileURL
            guard let found = kind(url) else { plan.missing.append(url); continue }
            let folder = found == .folder ? url : url.explorerParent
            let key = folder.explorerIdentity
            let position: Int
            if let known = index[key] { position = known }
            else {
                position = plan.targets.count
                index[key] = position
                plan.targets.append(Target(folder: folder))
            }
            if found == .item { plan.targets[position].select(url) }
        }
        return plan
    }

    /// Hidden as the list hides it: a name starting with a dot, or the hidden flag.
    public static func isHidden(_ url: URL) -> Bool {
        url.lastPathComponent.hasPrefix(".") || (try? url.resourceValues(forKeys: [.isHiddenKey]).isHidden) == true
    }

    /// A folder (or a link to one, or a volume) opens as itself; a package, such as an app or a
    /// bundle the Finder shows as one item, is revealed in its folder like a file.
    public static func systemKind(_ url: URL) -> Kind? {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]) else { return nil }
        if values.isDirectory == true {
            return values.isPackage == true ? .item : .folder
        }
        // A symbolic link: resourceValues reports the link itself; follow it for folders.
        let resolved = url.resolvingSymlinksInPath()
        guard resolved != url,
              let target = try? resolved.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]) else { return .item }
        return target.isDirectory == true && target.isPackage != true ? .folder : .item
    }
}
