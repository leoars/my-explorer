// SPDX-License-Identifier: Apache-2.0
import Foundation

public struct LocationSnapshot: Equatable, Sendable {
    public var url: URL
    public var selectedPaths: Set<String>
    public var scrollOffset: Double

    public init(url: URL, selectedPaths: Set<String> = [], scrollOffset: Double = 0) {
        if let location = RemoteLocation.parse(url), !location.key.isEmpty, !location.key.hasSuffix("/") {
            self.url = RemoteLocation.url(connectionID: location.connectionID, key: location.key + "/")
        } else if let inside = ArchiveLocation.parse(url) {
            self.url = ArchiveLocation(archive: inside.archive, key: inside.key.isEmpty || inside.key.hasSuffix("/") ? inside.key : inside.key + "/").url
        } else { self.url = url.explorerNormalized }
        self.selectedPaths = selectedPaths
        self.scrollOffset = scrollOffset
    }
}

public struct NavigationHistory: Equatable, Sendable {
    public private(set) var current: LocationSnapshot
    public private(set) var back: [LocationSnapshot] = []
    public private(set) var forward: [LocationSnapshot] = []

    public init(url: URL) { current = LocationSnapshot(url: url) }

    public mutating func remember(selection: Set<String>, scrollOffset: Double) {
        current.selectedPaths = selection
        current.scrollOffset = scrollOffset
    }

    public mutating func visit(_ url: URL) {
        let destination = LocationSnapshot(url: url).url
        guard destination.explorerIdentity != current.url.explorerIdentity else { return }
        back.append(current)
        if back.count > 100 { back.removeFirst() }
        current = LocationSnapshot(url: destination)
        forward.removeAll()
    }

    /// Leaves the places that are gone (a protected folder that was locked or renamed): Back and
    /// Forward skip them, and when the current place is one of them it becomes `fallback`, with
    /// `selection` selected. Returns whether the current place changed.
    @discardableResult
    mutating func leave(where gone: (URL) -> Bool, to fallback: URL, selecting selection: Set<String>) -> Bool {
        back.removeAll { gone($0.url) }
        forward.removeAll { gone($0.url) }
        let moved = gone(current.url)
        if moved { current = LocationSnapshot(url: fallback, selectedPaths: selection) }
        // The place before or after may now be the current one: no step that leads nowhere.
        while let last = back.last, last.url.explorerIdentity == current.url.explorerIdentity { back.removeLast() }
        while let next = forward.last, next.url.explorerIdentity == current.url.explorerIdentity { forward.removeLast() }
        return moved
    }

    mutating func forgetCloudConnection(_ id: UUID) {
        back.removeAll { RemoteLocation.parse($0.url)?.connectionID == id }
        forward.removeAll { RemoteLocation.parse($0.url)?.connectionID == id }
    }

    public mutating func goBack() {
        guard let destination = back.popLast() else { return }
        forward.append(current)
        current = destination
    }

    public mutating func goForward() {
        guard let destination = forward.popLast() else { return }
        back.append(current)
        current = destination
    }

    public mutating func goUp() {
        let child = current.url
        let parent = child.explorerParent
        guard !child.explorerIsRoot else { return }
        visit(parent)
        current.selectedPaths = [child.explorerListedIdentity]
    }
}

public enum NavigationAction: Sendable {
    case visit(URL), back, forward, up, reload
}

public enum AddressParser {
    /// Relative addresses resolve against the current directory, never the process cwd.
    public static func resolve(_ text: String, relativeTo current: URL) -> URL? {
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("file:") {
            guard let url = URL(string: text), url.isFileURL,
                  url.host == nil || url.host == "" || url.host == "localhost" else { return nil }
            return url.standardizedFileURL
        }
        guard !text.contains("://") else { return nil }
        let expanded = RealHome.expandingTilde(text)
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded).standardizedFileURL }
        return current.appendingPathComponent(expanded).explorerNormalized
    }

    /// An address that names a file, not a folder: the folder it is in, with the file to select
    /// there, as Go to Folder does in Finder. Nil for a folder, a package, or what is not there.
    public static func fileToReveal(_ url: URL) -> (folder: URL, file: URL)? {
        guard url.isFileURL, url.path != "/" else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return nil }
        return (url.deletingLastPathComponent(), url)
    }
}
