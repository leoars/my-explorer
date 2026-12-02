// SPDX-License-Identifier: Apache-2.0
import ExplorerCore
import XCTest

final class EntryGroupingTests: XCTestCase {
    private func calendar(firstWeekday: Int) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Sao_Paulo")!
        calendar.firstWeekday = firstWeekday
        return calendar
    }
    private func date(_ text: String, _ calendar: Calendar) -> Date {
        let formatter = DateFormatter()
        formatter.calendar = calendar; formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: text)!
    }
    private func file(_ name: String, size: Int64? = nil, modified: Date? = nil, folder: Bool = false, package: Bool = false) -> FileEntry {
        FileEntry(url: URL(fileURLWithPath: "/g/" + name), name: name, isDirectory: folder || package, isPackage: package,
                  size: size, modified: modified, kind: folder ? "Folder" : (name as NSString).pathExtension.uppercased())
    }

    /// Now is Wednesday 2026-11-18 10:00; a week starting on Sunday the 15th, or Monday the 16th.
    func testDateBandsAtEachTurn() {
        for firstWeekday in [1, 2] {
            let cal = calendar(firstWeekday: firstWeekday)
            let now = date("2026-11-18 10:00", cal)
            func band(_ text: String) -> EntryGrouping.DateBand { EntryGrouping.dateBand(date(text, cal), now: now, calendar: cal) }
            XCTAssertEqual(band("2026-11-19 00:00"), .future)
            XCTAssertEqual(band("2026-11-18 23:59"), .today)
            XCTAssertEqual(band("2026-11-18 00:00"), .today)
            XCTAssertEqual(band("2026-11-17 23:59"), .yesterday)
            XCTAssertEqual(band("2026-11-17 00:00"), .yesterday)
            XCTAssertEqual(band("2026-11-16 12:00"), .earlierThisWeek)
            // Sunday the 15th: this week when weeks start on Sunday, last week when on Monday.
            XCTAssertEqual(band("2026-11-15 12:00"), firstWeekday == 1 ? .earlierThisWeek : .lastWeek)
            XCTAssertEqual(band("2026-11-09 12:00"), firstWeekday == 1 ? .lastWeek : .lastWeek)
            XCTAssertEqual(band(firstWeekday == 1 ? "2026-11-07 23:59" : "2026-11-08 23:59"), .earlierThisMonth)
            XCTAssertEqual(band("2026-11-01 00:00"), .earlierThisMonth)
            XCTAssertEqual(band("2026-10-31 23:59"), .lastMonth)
            XCTAssertEqual(band("2026-10-01 00:00"), .lastMonth)
            XCTAssertEqual(band("2026-09-30 23:59"), .earlierThisYear)
            XCTAssertEqual(band("2026-01-01 00:00"), .earlierThisYear)
            XCTAssertEqual(band("2025-12-31 23:59"), .longAgo)
            XCTAssertEqual(EntryGrouping.dateBand(nil, now: now, calendar: cal), .noDate)
        }
    }

    /// Early in a month, last week reaches into the month before: last week wins, as in Windows.
    func testYesterdayAndLastWeekComeBeforeTheMonth() {
        let cal = calendar(firstWeekday: 2)
        let now = date("2026-12-01 09:00", cal) // Tuesday
        XCTAssertEqual(EntryGrouping.dateBand(date("2026-11-30 20:00", cal), now: now, calendar: cal), .yesterday)
        XCTAssertEqual(EntryGrouping.dateBand(date("2026-11-25 20:00", cal), now: now, calendar: cal), .lastWeek)
        XCTAssertEqual(EntryGrouping.dateBand(date("2026-11-20 20:00", cal), now: now, calendar: cal), .lastMonth)
    }

    func testSizeBandsAtTheirLimits() {
        let k = EntryGrouping.kib, m = EntryGrouping.mib, g = EntryGrouping.gib
        let cases: [(Int64?, EntryGrouping.SizeBand)] = [
            (0, .empty), (1, .tiny), (16 * k, .tiny), (16 * k + 1, .small), (m, .small), (m + 1, .medium),
            (128 * m, .medium), (128 * m + 1, .large), (g, .large), (g + 1, .huge), (4 * g, .huge), (4 * g + 1, .gigantic), (nil, .unspecified)
        ]
        for (size, band) in cases { XCTAssertEqual(EntryGrouping.sizeBand(file("x.bin", size: size)), band, "\(String(describing: size))") }
        XCTAssertEqual(EntryGrouping.sizeBand(file("Pasta", size: 10, folder: true)), .unspecified)
        XCTAssertEqual(EntryGrouping.sizeBand(file("App.app", size: 10, package: true)), .tiny)
    }

    func testGroupsInBandOrderKeepingTheItemsOrder() {
        let entries = [file("big.bin", size: 2 * EntryGrouping.gib), file("a.txt", size: 10), file("Pasta", folder: true), file("b.txt", size: 20), file("zero", size: 0)]
        let groups = EntryGrouping.group(entries, by: .size, kindName: \.kind)
        XCTAssertEqual(groups.map(\.id), ["size.empty", "size.tiny", "size.huge", "size.unspecified"])
        XCTAssertEqual(groups[1].indexes, [1, 3])
        XCTAssertEqual(groups[1].title, .key("group.size.tiny"))
        XCTAssertEqual(groups.map(\.count).reduce(0, +), entries.count)
        XCTAssertEqual(EntryGrouping.group(entries, by: .none, kindName: \.kind), [])
    }

    func testKindWithFoldersFirstAndNameInitials() {
        let entries = [file("zeta.txt"), file("Pasta", folder: true), file("alpha.pdf"), file("beta.txt"), file("Outra", folder: true)]
        let kinds = EntryGrouping.group(entries, by: .kind, kindName: \.kind)
        XCTAssertEqual(kinds.map(\.title), [.literal("Folder"), .literal("PDF"), .literal("TXT")])
        XCTAssertEqual(kinds[0].indexes, [1, 4])
        XCTAssertEqual(kinds[2].indexes, [0, 3])
        let names = EntryGrouping.group([file("Ébano"), file("abc"), file("1 nota"), file("élan"), file("_x"), file("日本")], by: .name, kindName: \.kind)
        XCTAssertEqual(names.map(\.id), ["name.A", "name.E", "name.日", "name.#"])
        XCTAssertEqual(names[1].indexes, [0, 3])
        XCTAssertEqual(names[3].indexes, [2, 4])
        XCTAssertEqual(EntryGrouping.initial(""), "#")
    }

    func testTagsByTheFirstTagWithUntaggedLast() {
        let entries = [file("a"), file("b"), file("c"), file("d")]
        let tags: [String: [FinderTag]] = [
            entries[0].id: [FinderTag(name: "Projeto", color: .blue), FinderTag(name: "Casa")],
            entries[1].id: [FinderTag(name: "casa")],
            entries[3].id: [FinderTag(name: "PROJETO")]
        ]
        let groups = EntryGrouping.group(entries, by: .tags, kindName: \.kind, tags: tags)
        XCTAssertEqual(groups.map(\.id), ["tags.casa", "tags.projeto", "tags.none"])
        XCTAssertEqual(groups.map(\.indexes), [[1], [0, 3], [2]])
        XCTAssertEqual(groups[1].title, .literal("Projeto"))
        XCTAssertEqual(groups[2].title, .key("group.tags.none"))
    }

    func testRowsWithACollapsedGroupAndWithoutGroups() {
        let entries = [file("a.txt", size: 1), file("b.txt", size: 0), file("c.txt", size: 2)]
        let groups = EntryGrouping.group(entries, by: .size, kindName: \.kind)
        XCTAssertEqual(EntryGrouping.rows(groups, entryCount: 3), [.header(0), .entry(1), .header(1), .entry(0), .entry(2)])
        XCTAssertEqual(EntryGrouping.rows(groups, entryCount: 3, collapsed: ["size.tiny"]), [.header(0), .entry(1), .header(1)])
        XCTAssertEqual(EntryGrouping.rows([], entryCount: 3), [.entry(0), .entry(1), .entry(2)])
    }

    func testGroupingKeptPerFolder() throws {
        let suite = "EntryGroupingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = FolderGroupings(defaults: defaults)
        XCTAssertEqual(store.grouping(for: "/a"), .none)
        store.set(.kind, for: "/a"); store.set(.modified, for: "/b")
        XCTAssertEqual(FolderGroupings(defaults: defaults).grouping(for: "/a"), .kind)
        XCTAssertEqual(store.grouping(for: "/b"), .modified)
        store.set(.none, for: "/a")
        XCTAssertEqual(store.grouping(for: "/a"), .none)
        for index in 0...FolderGroupings.limit { store.set(.size, for: "/f\(index)") }
        XCTAssertEqual(store.grouping(for: "/b"), .none)
        XCTAssertEqual(store.grouping(for: "/f\(FolderGroupings.limit)"), .size)
    }

    func testFiftyThousandItemsGroupQuickly() {
        let now = Date()
        let entries = (0..<50_000).map { index in
            file("item\(index).\(["txt", "pdf", "png", "md"][index % 4])", size: Int64(index * 997), modified: now.addingTimeInterval(-Double(index) * 3_600))
        }
        let tags = Dictionary(uniqueKeysWithValues: entries.enumerated().filter { $0.offset % 3 == 0 }.map { ($0.element.id, [FinderTag(name: "t\($0.offset % 7)")]) })
        let sortStart = ContinuousClock.now
        _ = EntryOrdering.sorted(entries, by: .name)
        print("sorting 50000 by name (for comparison): \(ContinuousClock.now - sortStart)")
        let idStart = ContinuousClock.now
        _ = entries.map(\.id)
        print("50000 item identities (for comparison): \(ContinuousClock.now - idStart)")
        for key in EntryGroupKey.allCases where key != .none {
            let start = ContinuousClock.now
            let groups = EntryGrouping.group(entries, by: key, now: now, kindName: \.kind, tags: tags)
            let rows = EntryGrouping.rows(groups, entryCount: entries.count)
            let elapsed = ContinuousClock.now - start
            print("grouping 50000 by \(key): \(groups.count) groups, \(rows.count) rows in \(elapsed)")
            XCTAssertEqual(rows.count, entries.count + groups.count)
            XCTAssertLessThan(elapsed, .seconds(2))
        }
    }
}

final class GroupedGridGeometryTests: XCTestCase {
    private let cell = CGSize(width: 100, height: 50)
    /// 3 per row (viewport 312 wide with inset 6), headers 20 high.
    private func grid(_ sections: [Int]) -> GridGeometry {
        GridGeometry(count: 0, cell: cell, flow: .rows, viewport: CGSize(width: 312, height: 200), inset: 6, sections: sections, header: 20)
    }

    func testWithoutGroupsNothingChanges() {
        for count in [0, 1, 2, 3, 7, 10] {
            let plain = GridGeometry(count: count, cell: cell, flow: .rows, viewport: CGSize(width: 312, height: 200))
            let empty = GridGeometry(count: count, cell: cell, flow: .rows, viewport: CGSize(width: 312, height: 200), sections: [], header: 20)
            XCTAssertEqual(plain.contentSize, empty.contentSize)
            for index in 0..<count {
                XCTAssertEqual(plain.frame(at: index), empty.frame(at: index))
                for direction in [GridGeometry.Direction.left, .right, .up, .down] {
                    XCTAssertEqual(plain.neighbor(of: index, direction), empty.neighbor(of: index, direction))
                }
            }
            XCTAssertEqual(plain.indexes(in: CGRect(x: 0, y: 0, width: 400, height: 400)), empty.indexes(in: CGRect(x: 0, y: 0, width: 400, height: 400)))
            XCTAssertNil(empty.headerIndex(at: CGPoint(x: 10, y: 10)))
        }
        // The columns flow is never grouped.
        let columns = GridGeometry(count: 4, cell: cell, flow: .columns, viewport: CGSize(width: 312, height: 200), sections: [2, 2], header: 20)
        XCTAssertEqual(columns.frame(at: 3), GridGeometry(count: 4, cell: cell, flow: .columns, viewport: CGSize(width: 312, height: 200)).frame(at: 3))
    }

    func testFramesHeadersAndHits() {
        // Groups of 4 (two rows), 0 (collapsed), 1 and 3.
        let g = grid([4, 0, 1, 3])
        XCTAssertEqual(g.count, 8)
        XCTAssertEqual(g.headerFrame(at: 0), CGRect(x: 6, y: 6, width: 300, height: 20))
        XCTAssertEqual(g.frame(at: 0), CGRect(x: 6, y: 26, width: 100, height: 50))
        XCTAssertEqual(g.frame(at: 3), CGRect(x: 6, y: 76, width: 100, height: 50))
        // The collapsed group: a header only, right after the first group.
        XCTAssertEqual(g.headerFrame(at: 1).minY, 126)
        XCTAssertEqual(g.headerFrame(at: 2).minY, 146)
        XCTAssertEqual(g.frame(at: 4), CGRect(x: 6, y: 166, width: 100, height: 50))
        XCTAssertEqual(g.headerFrame(at: 3).minY, 216)
        XCTAssertEqual(g.frame(at: 7), CGRect(x: 206, y: 236, width: 100, height: 50))
        XCTAssertEqual(g.contentSize, CGSize(width: 312, height: 292))
        XCTAssertEqual(g.index(at: CGPoint(x: 150, y: 30)), 1)
        XCTAssertNil(g.index(at: CGPoint(x: 150, y: 10)))
        XCTAssertEqual(g.headerIndex(at: CGPoint(x: 150, y: 10)), 0)
        XCTAssertEqual(g.headerIndex(at: CGPoint(x: 150, y: 130)), 1)
        XCTAssertNil(g.index(at: CGPoint(x: 250, y: 100)), "past the end of a group's last row")
        XCTAssertEqual(g.index(at: CGPoint(x: 50, y: 170)), 4)
        XCTAssertEqual(g.indexes(in: CGRect(x: 0, y: 0, width: 400, height: 400)), Array(0..<8))
        XCTAssertEqual(g.indexes(in: CGRect(x: 0, y: 140, width: 400, height: 30)), [4])
    }

    func testArrowsCrossGroups() {
        let g = grid([4, 0, 1, 3])
        XCTAssertEqual(g.neighbor(of: 1, .down), 3, "onto the incomplete last row: the last item")
        XCTAssertEqual(g.neighbor(of: 3, .down), 4, "into the next group with items, past the collapsed one")
        XCTAssertEqual(g.neighbor(of: 4, .down), 5)
        XCTAssertEqual(g.neighbor(of: 4, .up), 3, "the last row of the group above, nearest column")
        XCTAssertEqual(g.neighbor(of: 7, .up), 4, "a column the group above has not: its last item")
        XCTAssertEqual(g.neighbor(of: 2, .right), nil)
        XCTAssertEqual(g.neighbor(of: 3, .right), nil)
        XCTAssertEqual(g.neighbor(of: 5, .left), nil)
        XCTAssertEqual(g.neighbor(of: 0, .up), nil)
        XCTAssertEqual(g.neighbor(of: 7, .down), nil)
        XCTAssertEqual(g.page(from: 0, forward: true, viewport: CGSize(width: 312, height: 140)), 4)
        XCTAssertEqual(g.page(from: 7, forward: false, viewport: CGSize(width: 312, height: 1_000)), 0, "through the one-item group, to the top")
    }
}
