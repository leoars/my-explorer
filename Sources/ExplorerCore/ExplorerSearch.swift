// SPDX-License-Identifier: Apache-2.0
import Foundation

public struct ExplorerSearchSpec: Codable, Equatable, Sendable {
    public enum Scope: String, Codable, CaseIterable, Sendable { case folder, computer, walkFolder }
    public enum Modified: String, Codable, CaseIterable, Sendable {
        case anytime, today, lastWeek, lastMonth
        func start(at now: Date) -> Date? {
            switch self {
            case .anytime: return nil
            case .today: return Calendar.current.startOfDay(for: now)
            case .lastWeek: return Calendar.current.date(byAdding: .day, value: -7, to: now)
            case .lastMonth: return Calendar.current.date(byAdding: .month, value: -1, to: now)
            }
        }
    }
    public var folder: URL
    public var scope: Scope = .folder
    public var name = ""
    public var fileExtension = ""
    public var content = ""
    public var tag = ""
    public var modified: Modified = .anytime
    public init(folder: URL) { self.folder = folder }

    public var hasCriteria: Bool {
        !name.isEmpty || !fileExtension.isEmpty || !content.isEmpty || !tag.isEmpty || modified != .anytime
    }

    /// Use predicate arguments rather than interpolating user text as Spotlight syntax.
    public func predicate(now: Date = Date()) -> NSPredicate {
        var parts = [NSPredicate]()
        if !name.isEmpty { parts.append(NSPredicate(format: "%K CONTAINS[cd] %@", "kMDItemFSName", name)) }
        if !fileExtension.isEmpty {
            parts.append(NSPredicate(format: "%K ENDSWITH[c] %@", "kMDItemFSName", "." + fileExtension))
        }
        if !content.isEmpty { parts.append(NSPredicate(format: "%K CONTAINS[cd] %@", "kMDItemTextContent", content)) }
        if !tag.isEmpty { parts.append(NSPredicate(format: "ANY %K ==[c] %@", "kMDItemUserTags", tag)) }
        if let since = modified.start(at: now) {
            parts.append(NSPredicate(format: "%K >= %@", "kMDItemFSContentChangeDate", since as NSDate))
        }
        // NSMetadataQuery raises (NSInvalidArgumentException) on an AND with a single
        // subpredicate, so one criterion goes as itself.
        return parts.count == 1 ? parts[0] : NSCompoundPredicate(andPredicateWithSubpredicates: parts)
    }

    public struct WalkResults: Sendable {
        public var urls: [URL] = []
        public var unreadable = 0
        public var truncated = false
    }

    /// The directory reader owns the bounded worker pool and never enters vault or transfer-recovery storage.
    public func walk(reader: any DirectoryReading = DirectoryReader(purpose: .background),
                     limit: Int = 2000, now: Date = Date()) async throws -> WalkResults {
        guard scope == .walkFolder, content.isEmpty, folder.isFileURL, Self.mayShow(folder), hasCriteria, limit > 0 else {
            throw CocoaError(.featureUnsupported)
        }
        var result = WalkResults()
        var pending = [folder]
        let since = modified.start(at: now)
        while let current = pending.popLast() {
            try Task.checkCancellation()
            let entries: [FileEntry]
            do { entries = try await reader.entries(at: current, showHidden: false) }
            catch is CancellationError { throw CancellationError() }
            catch {
                if current == folder { throw error }
                result.unreadable += 1
                continue
            }
            for entry in entries {
                try Task.checkCancellation()
                if SecureFolderService.isSessionURL(entry.url) { continue }
                if entry.canNavigate && !entry.isSymbolicLink && !entry.isAlias { pending.append(entry.url) }
                guard name.isEmpty || entry.name.range(of: name, options: [.caseInsensitive, .diacriticInsensitive]) != nil,
                      fileExtension.isEmpty || entry.url.pathExtension.caseInsensitiveCompare(fileExtension) == .orderedSame,
                      since.map({ (entry.modified ?? .distantPast) >= $0 }) ?? true else { continue }
                if !tag.isEmpty {
                    guard let tags = try? entry.url.resourceValues(forKeys: [.tagNamesKey]).tagNames,
                          tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) else { continue }
                }
                if result.urls.count == limit { result.truncated = true; return result }
                result.urls.append(entry.url)
            }
        }
        return result
    }

    /// Spotlight may index files inside packages. Keep protected contents out of results, even via a symlink.
    public static func mayShow(_ url: URL) -> Bool {
        let resolved = url.resolvingSymlinksInPath()
        return url.isFileURL && !SecureFolderService.isSessionURL(resolved) && !resolved.deletingLastPathComponent().pathComponents.contains {
            $0.lowercased().hasSuffix(".myexplorervault")
        } && !LocalTransferRecovery.isProtected(url)
    }
}

public struct ExplorerSavedSearch: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let title: String
    public let spec: ExplorerSearchSpec
    public init(title: String, spec: ExplorerSearchSpec) {
        self.id = UUID(); self.title = title; self.spec = spec
    }
}

@MainActor
public struct ExplorerSearchLibrary {
    private let defaults: UserDefaults
    private let key = "navigation.savedSearches.v1"
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public var searches: [ExplorerSavedSearch] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([ExplorerSavedSearch].self, from: data)) ?? []
    }
    public func add(_ search: ExplorerSavedSearch) throws {
        defaults.set(try JSONEncoder().encode(searches + [search]), forKey: key)
    }
    public func remove(_ id: UUID) throws {
        defaults.set(try JSONEncoder().encode(searches.filter { $0.id != id }), forKey: key)
    }
}

/// A Finder tag colour, as `_kMDItemUserTags` numbers them ("Name\n6" is red).
public enum FinderTagColor: Int, Codable, CaseIterable, Sendable {
    case none = 0, gray, green, purple, blue, yellow, red, orange
}

public struct FinderTag: Codable, Equatable, Hashable, Sendable {
    public var name: String
    public var color: FinderTagColor
    public init(name: String, color: FinderTagColor = .none) { self.name = name; self.color = color }
}

public enum FinderTags {
    /// The attribute the Finder keeps tags in, with their colours (`tagNamesKey` gives the names only).
    public static let attribute = "com.apple.metadata:_kMDItemUserTags"

    public static func read(_ url: URL) throws -> [String] { try readDetailed(url).map(\.name) }

    /// The tags with their colours. No attribute: the names the system gives, without colour; an
    /// unreadable attribute: none.
    public static func readDetailed(_ url: URL) throws -> [FinderTag] {
        guard url.isFileURL, ExplorerSearchSpec.mayShow(url) else { throw CocoaError(.fileReadNoPermission) }
        let path = url.path
        let size = getxattr(path, attribute, nil, 0, 0, XATTR_NOFOLLOW)
        if size < 0 {
            guard errno == ENOATTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let names = try URL(fileURLWithPath: path).resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
            return names.map { FinderTag(name: $0) }
        }
        guard size > 0 else { return [] }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(path, attribute, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }
        guard read >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return decode(data.prefix(read))
    }

    /// "Name\nN" strings of a property list; a name without a known colour number keeps its text.
    public static func decode(_ data: Data) -> [FinderTag] {
        guard let strings = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String] else { return [] }
        return strings.compactMap { text in
            if let cut = text.lastIndex(of: "\n"), let number = Int(text[text.index(after: cut)...]),
               let color = FinderTagColor(rawValue: number) {
                let name = String(text[..<cut])
                return name.isEmpty ? nil : FinderTag(name: name, color: color)
            }
            return text.isEmpty ? nil : FinderTag(name: text)
        }
    }

    public static func encode(_ tags: [FinderTag]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: tags.map { "\($0.name)\n\($0.color.rawValue)" }, format: .binary, options: 0)
    }

    /// Each operation touches just the requested tag and keeps the other tags with their colours
    /// (writing the names alone, as `tagNamesKey` does, took every colour off). A new tag takes
    /// `color`.
    public static func change(_ tag: String, add: Bool, at url: URL, color: FinderTagColor = .none) throws {
        let value = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 255, !value.contains(where: { $0.isNewline }) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        var tags = try readDetailed(url)
        let contains = tags.contains { $0.name.caseInsensitiveCompare(value) == .orderedSame }
        guard contains != add else { return }
        if add { tags.append(FinderTag(name: value, color: color)) }
        else { tags.removeAll { $0.name.caseInsensitiveCompare(value) == .orderedSame } }
        try write(tags, at: url)
    }

    static func write(_ tags: [FinderTag], at url: URL) throws {
        let path = url.path
        if tags.isEmpty {
            guard removexattr(path, attribute, XATTR_NOFOLLOW) == 0 || errno == ENOATTR else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return
        }
        let data = try encode(tags)
        let result = data.withUnsafeBytes { setxattr(path, attribute, $0.baseAddress, data.count, 0, XATTR_NOFOLLOW) }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

/// Tags the app has seen on items, for the tree's Tags section: each once (case aside), with
/// the latest colour it was seen with, in the order first seen, up to 200 (the oldest go).
@MainActor
public struct SeenTags {
    public static let limit = 200
    public static let changed = Notification.Name("MyExplorer.seenTagsChanged")
    private let defaults: UserDefaults
    private let key = "navigation.seenTags.v1"
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public var tags: [FinderTag] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([FinderTag].self, from: data)) ?? []
    }

    /// `excluding` leaves out names the section shows already (the system colours, by name).
    public func record(_ seen: [FinderTag], excluding: Set<String> = []) {
        let skip = Set(excluding.map { $0.lowercased() })
        var list = tags
        var changed = false
        for tag in seen where !skip.contains(tag.name.lowercased()) {
            if let index = list.firstIndex(where: { $0.name.caseInsensitiveCompare(tag.name) == .orderedSame }) {
                // Only a new colour is a change: reading the same tags again writes nothing.
                if tag.color != .none, list[index].color != tag.color { list[index].color = tag.color; changed = true }
            } else {
                list.append(tag); changed = true
            }
        }
        if list.count > Self.limit { list.removeFirst(list.count - Self.limit) }
        guard changed, let data = try? JSONEncoder().encode(list) else { return }
        defaults.set(data, forKey: key)
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    public func remove(_ name: String) {
        let list = tags.filter { $0.name.caseInsensitiveCompare(name) != .orderedSame }
        guard let data = try? JSONEncoder().encode(list) else { return }
        defaults.set(data, forKey: key)
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    /// The colour a tag of this name was seen with, for a new tag of the same name.
    public func color(of name: String) -> FinderTagColor {
        tags.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.color ?? .none
    }
}
