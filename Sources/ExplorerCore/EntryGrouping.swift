// SPDX-License-Identifier: Apache-2.0
import Foundation

/// What the items of a folder can be grouped by, as View › Group By offers it.
public enum EntryGroupKey: String, Codable, CaseIterable, Sendable {
    case none, name, kind, modified, size, tags
}

/// One group of the list: an identifier that stays the same across readings (for collapsed
/// groups), its title, and the positions of its items in the list that was grouped.
public struct EntryGroup: Equatable, Sendable {
    public enum Title: Equatable, Sendable {
        /// A localization key ("group.modified.today").
        case key(String)
        /// Shown as it is: a kind's name, a tag, a letter.
        case literal(String)
    }
    public let id: String
    public let title: Title
    public internal(set) var indexes: [Int]
    public var count: Int { indexes.count }
}

/// A row of a grouped list: a group's header (its position in the groups) or an item (its
/// position in the list that was grouped).
public enum ListRow: Equatable, Sendable {
    case header(Int)
    case entry(Int)
}

/// Groups as the Windows 11 Explorer makes them, with the Finder's grouping by tag. The order
/// inside each group is the order the items came in (the sort chosen).
public enum EntryGrouping {
    /// Date bands, newest first.
    public enum DateBand: String, CaseIterable, Sendable {
        case future, today, yesterday, earlierThisWeek, lastWeek, earlierThisMonth, lastMonth, earlierThisYear, longAgo, noDate
    }
    /// Size bands, smallest first; folders and items of unknown size last.
    public enum SizeBand: String, CaseIterable, Sendable {
        case empty, tiny, small, medium, large, huge, gigantic, unspecified
    }

    public static let kib: Int64 = 1024
    public static let mib: Int64 = 1024 * 1024
    public static let gib: Int64 = 1024 * 1024 * 1024

    public static func dateBand(_ date: Date?, now: Date, calendar: Calendar) -> DateBand {
        DateBoundaries(now: now, calendar: calendar).band(date)
    }

    /// Where each date band begins, worked out once for a whole grouping.
    struct DateBoundaries {
        let tomorrow, today, yesterday: Date?
        let week, previousWeek, month, previousMonth, year: Date?
        init(now: Date, calendar: Calendar) {
            let start = calendar.startOfDay(for: now)
            today = start
            tomorrow = calendar.date(byAdding: .day, value: 1, to: start)
            yesterday = calendar.date(byAdding: .day, value: -1, to: start)
            week = calendar.dateInterval(of: .weekOfYear, for: now)?.start
            previousWeek = week.flatMap { calendar.date(byAdding: .day, value: -7, to: $0) }
            month = calendar.dateInterval(of: .month, for: now)?.start
            previousMonth = month.flatMap { calendar.date(byAdding: .month, value: -1, to: $0) }
            year = calendar.dateInterval(of: .year, for: now)?.start
        }
        func band(_ date: Date?) -> DateBand {
            guard let date else { return .noDate }
            func since(_ boundary: Date?) -> Bool { boundary.map { date >= $0 } ?? false }
            if since(tomorrow) { return .future }
            if since(today) { return .today }
            if since(yesterday) { return .yesterday }
            if since(week) { return .earlierThisWeek }
            if since(previousWeek) { return .lastWeek }
            if since(month) { return .earlierThisMonth }
            if since(previousMonth) { return .lastMonth }
            if since(year) { return .earlierThisYear }
            return .longAgo
        }
    }

    public static func sizeBand(_ entry: FileEntry) -> SizeBand {
        guard !(entry.isDirectory && !entry.isPackage), let size = entry.size, size >= 0 else { return .unspecified }
        switch size {
        case 0: return .empty
        case ...(16 * kib): return .tiny
        case ...mib: return .small
        case ...(128 * mib): return .medium
        case ...gib: return .large
        case ...(4 * gib): return .huge
        default: return .gigantic
        }
    }

    /// The first letter, without accents, in capitals; digits and symbols go under "#".
    public static func initial(_ name: String) -> String {
        guard let first = name.first else { return "#" }
        // Most names start with a plain letter or digit: no folding needed.
        if let ascii = first.asciiValue {
            switch ascii {
            case 65...90: return String(first)
            case 97...122: return String(UnicodeScalar(ascii - 32))
            default: return "#"
            }
        }
        let plain = String(first).folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX")).uppercased()
        guard let scalar = plain.unicodeScalars.first, CharacterSet.letters.contains(scalar) else { return "#" }
        return plain
    }

    /// The groups of `entries`, in their order; empty when nothing groups them (`.none`).
    /// `tags` holds the tags read for each item, by `FileEntry.id`.
    public static func group(_ entries: [FileEntry], by key: EntryGroupKey, now: Date = Date(), calendar: Calendar = .current,
                             kindName: (FileEntry) -> String, tags: [String: [FinderTag]] = [:]) -> [EntryGroup] {
        guard key != .none else { return [] }
        let dates = key == .modified ? DateBoundaries(now: now, calendar: calendar) : nil
        var order: [String] = []
        var groups: [String: EntryGroup] = [:]
        func add(_ index: Int, id: String, title: EntryGroup.Title) {
            if groups[id] == nil { groups[id] = EntryGroup(id: id, title: title, indexes: []); order.append(id) }
            groups[id]?.indexes.append(index)
        }
        for (index, entry) in entries.enumerated() {
            switch key {
            case .none: break
            case .name:
                let letter = initial(entry.name)
                add(index, id: "name." + letter, title: .literal(letter))
            case .kind:
                let folder = entry.isDirectory && !entry.isPackage
                let name = kindName(entry)
                add(index, id: folder ? "kind.folder" : "kind." + name.lowercased(), title: .literal(name))
            case .modified:
                let band = dates?.band(entry.modified) ?? .noDate
                add(index, id: "modified." + band.rawValue, title: .key("group.modified." + band.rawValue))
            case .size:
                let band = sizeBand(entry)
                add(index, id: "size." + band.rawValue, title: .key("group.size." + band.rawValue))
            case .tags:
                if let first = tags[entry.id]?.first {
                    add(index, id: "tags." + first.name.lowercased(), title: .literal(first.name))
                } else {
                    add(index, id: "tags.none", title: .key("group.tags.none"))
                }
            }
        }
        var result = order.compactMap { groups[$0] }
        func title(_ group: EntryGroup) -> String {
            if case .literal(let text) = group.title { return text }
            return group.id
        }
        switch key {
        case .none: break
        case .name:
            result.sort { lhs, rhs in
                if (lhs.id == "name.#") != (rhs.id == "name.#") { return rhs.id == "name.#" }
                return title(lhs).localizedStandardCompare(title(rhs)) == .orderedAscending
            }
        case .kind:
            result.sort { lhs, rhs in
                if (lhs.id == "kind.folder") != (rhs.id == "kind.folder") { return lhs.id == "kind.folder" }
                return title(lhs).localizedStandardCompare(title(rhs)) == .orderedAscending
            }
        case .modified:
            let rank = Dictionary(uniqueKeysWithValues: DateBand.allCases.enumerated().map { ("modified." + $1.rawValue, $0) })
            result.sort { rank[$0.id, default: 0] < rank[$1.id, default: 0] }
        case .size:
            let rank = Dictionary(uniqueKeysWithValues: SizeBand.allCases.enumerated().map { ("size." + $1.rawValue, $0) })
            result.sort { rank[$0.id, default: 0] < rank[$1.id, default: 0] }
        case .tags:
            result.sort { lhs, rhs in
                if (lhs.id == "tags.none") != (rhs.id == "tags.none") { return rhs.id == "tags.none" }
                return title(lhs).localizedStandardCompare(title(rhs)) == .orderedAscending
            }
        }
        return result
    }

    /// The rows the list shows: each group's header, then its items unless it is collapsed.
    /// Without groups, one row per item, in order.
    public static func rows(_ groups: [EntryGroup], entryCount: Int, collapsed: Set<String> = []) -> [ListRow] {
        guard !groups.isEmpty else { return (0..<entryCount).map(ListRow.entry) }
        var rows: [ListRow] = []
        rows.reserveCapacity(entryCount + groups.count)
        for (position, group) in groups.enumerated() {
            rows.append(.header(position))
            if !collapsed.contains(group.id) { rows.append(contentsOf: group.indexes.map(ListRow.entry)) }
        }
        return rows
    }
}

/// The grouping chosen for each folder, as the view mode is kept; none is what an unknown
/// folder shows.
public final class FolderGroupings {
    static let key = "browserView.folderGroupings"
    public static let limit = 400
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private var stored: [(folder: String, key: EntryGroupKey)] {
        let pairs = defaults.array(forKey: Self.key) as? [[String]] ?? []
        return pairs.compactMap { pair in
            guard pair.count == 2, let key = EntryGroupKey(rawValue: pair[1]) else { return nil }
            return (pair[0], key)
        }
    }

    public func grouping(for folder: String) -> EntryGroupKey {
        stored.last { $0.folder == folder }?.key ?? .none
    }

    public func set(_ key: EntryGroupKey, for folder: String) {
        var entries = stored.filter { $0.folder != folder }
        if key != .none { entries.append((folder, key)) }
        defaults.set(entries.suffix(Self.limit).map { [$0.folder, $0.key.rawValue] }, forKey: Self.key)
    }
}
