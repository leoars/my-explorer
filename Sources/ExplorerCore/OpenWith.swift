// SPDX-License-Identifier: Apache-2.0
import Foundation
import UniformTypeIdentifiers

/// An app the "Open With" submenu offers.
public struct OpenWithApp: Equatable, Sendable {
    public let url: URL
    public let bundleIdentifier: String?
    public let name: String
    public init(url: URL, bundleIdentifier: String?, name: String) {
        self.url = url.standardizedFileURL
        self.bundleIdentifier = bundleIdentifier
        self.name = name
    }
    /// One app, wherever its copies are: the bundle identifier, or the path when it has none.
    var key: String { bundleIdentifier?.lowercased() ?? url.path }
    /// The copy to keep when there are several: /Applications, then the system's, then any.
    var rank: Int {
        let path = url.path
        if path.hasPrefix("/Applications/") { return 0 }
        if path.hasPrefix("/System/Applications/") { return 1 }
        return 2
    }
}

/// What the "Open With" submenu shows, as the Finder does: the apps that open every selected file,
/// the default one first (when all the files share it), the others in alphabetical order, each app
/// once.
public enum OpenWithChoices {
    /// Above this many files the submenu offers only "Other…": asking the system for every file
    /// would hold up the menu.
    public static let fileLimit = 50

    public struct Result: Equatable, Sendable {
        /// The default app of every selected file, when they share one.
        public var defaultApp: OpenWithApp?
        public var others: [OpenWithApp] = []
        public init(defaultApp: OpenWithApp? = nil, others: [OpenWithApp] = []) {
            self.defaultApp = defaultApp; self.others = others
        }
    }

    /// `perFile` lists, for each file, the apps that open it; `defaults`, each file's default app.
    /// `excluding` takes out apps by bundle identifier (this app itself, say).
    public static func make(perFile: [[OpenWithApp]], defaults: [OpenWithApp?], excluding: Set<String> = []) -> Result {
        guard !perFile.isEmpty else { return Result() }
        let excluded = Set(excluding.map { $0.lowercased() })
        var best: [String: OpenWithApp] = [:]
        var common = Set<String>()
        for (index, apps) in perFile.enumerated() {
            var keys = Set<String>()
            for app in apps where !excluded.contains(app.key) {
                keys.insert(app.key)
                if let known = best[app.key], known.rank <= app.rank { continue }
                best[app.key] = app
            }
            common = index == 0 ? keys : common.intersection(keys)
        }
        var result = Result()
        let defaultKeys = Set(defaults.map { $0?.key ?? "" })
        if defaults.count == perFile.count, defaultKeys.count == 1, let key = defaultKeys.first, !key.isEmpty,
           !excluded.contains(key), let app = best[key] ?? defaults.first.flatMap({ $0 }) {
            result.defaultApp = app
            common.remove(key)
        }
        result.others = common.compactMap { best[$0] }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.url.path < $1.url.path : order == .orderedAscending
        }
        return result
    }

    /// The kind of document every selected file is, for "Change the default for…": nil when they
    /// differ, when one has no type, or for folders and apps (the system will not take those).
    public static func sharedContentType(_ urls: [URL], typeOf: (URL) -> UTType? = systemType) -> UTType? {
        guard !urls.isEmpty else { return nil }
        var shared: UTType?
        for url in urls {
            guard let type = typeOf(url), !type.conforms(to: .folder), !type.conforms(to: .applicationBundle) else { return nil }
            if let shared, shared != type { return nil }
            shared = type
        }
        return shared
    }

    /// The extension every selected file has, as the label shows it (".txt"), or nil.
    public static func sharedExtension(_ urls: [URL]) -> String? {
        let extensions = Set(urls.map { $0.pathExtension.lowercased() })
        guard extensions.count == 1, let only = extensions.first, !only.isEmpty else { return nil }
        return only
    }

    public static func systemType(_ url: URL) -> UTType? {
        (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
    }
}

/// Where the default app for a kind of document is read and changed. The app uses the system's
/// (`NSWorkspace`); tests and the smoke test, one in memory, so no real type changes.
public protocol DefaultApplicationSetting: Sendable {
    func defaultApplication(for type: UTType) -> URL?
    func setDefaultApplication(_ application: URL, for type: UTType) async throws
}

/// A default-app setting kept in memory; `refusal` makes every change fail, as the system can.
public final class InMemoryDefaultApplications: DefaultApplicationSetting, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: URL]
    private var failure: (any Error)?
    /// Every change made, in order.
    public var changes: [(type: UTType, application: URL)] { lock.withLock { storedChanges } }
    private var storedChanges: [(type: UTType, application: URL)] = []

    public init(_ values: [UTType: URL] = [:], refusal: (any Error)? = nil) {
        self.values = Dictionary(uniqueKeysWithValues: values.map { ($0.key.identifier, $0.value) })
        self.failure = refusal
    }
    public var refusal: (any Error)? {
        get { lock.withLock { failure } }
        set { lock.withLock { failure = newValue } }
    }
    public func defaultApplication(for type: UTType) -> URL? { lock.withLock { values[type.identifier] } }
    public func setDefaultApplication(_ application: URL, for type: UTType) async throws {
        try lock.withLock {
            if let failure { throw failure }
            values[type.identifier] = application
            storedChanges.append((type, application))
        }
    }
}
