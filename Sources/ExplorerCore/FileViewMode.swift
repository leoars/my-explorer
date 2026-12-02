// SPDX-License-Identifier: Apache-2.0
import Foundation
import CoreGraphics

/// How the file list shows a folder, as in Windows: the table of details, or one of the grids.
public enum FileViewMode: String, CaseIterable, Sendable {
    case details, list, smallIcons, largeIcons, gallery
}

/// The view mode chosen for each folder. A folder nobody chose a mode for shows details; only
/// the most recently chosen folders are kept.
@MainActor
public final class FolderViewModes {
    static let key = "browserView.folderModes"
    public static let limit = 400
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// Most recently chosen last.
    private var stored: [(folder: String, mode: FileViewMode)] {
        let pairs = defaults.array(forKey: Self.key) as? [[String]] ?? []
        return pairs.compactMap { pair in
            guard pair.count == 2, let mode = FileViewMode(rawValue: pair[1]) else { return nil }
            return (pair[0], mode)
        }
    }

    public func mode(for folder: String) -> FileViewMode {
        stored.last { $0.folder == folder }?.mode ?? .details
    }

    public func set(_ mode: FileViewMode, for folder: String) {
        var entries = stored.filter { $0.folder != folder }
        // Details is what an unknown folder shows: nothing to keep for it.
        if mode != .details { entries.append((folder, mode)) }
        defaults.set(entries.suffix(Self.limit).map { [$0.folder, $0.mode.rawValue] }, forKey: Self.key)
    }
}

/// Where each item of a grid of equal cells stands. Rows fill from left to right and scroll
/// vertically; columns fill from top to bottom and scroll horizontally. Nothing here depends on
/// the number of items, so a folder with tens of thousands of them costs the same as a small one.
public struct GridGeometry: Equatable, Sendable {
    public enum Flow: Sendable { case rows, columns }
    public enum Direction: Sendable { case left, right, up, down }

    public let count: Int
    public let cell: CGSize
    public let flow: Flow
    public let inset: CGFloat
    /// Items in one row (rows) or in one column (columns).
    public let perLine: Int
    /// Groups, in rows only: how many items each shows (none when collapsed). Each group has a
    /// header `header` high and starts on a new row. Empty: one plain grid, as before.
    public let sections: [Int]
    public let header: CGFloat
    /// The first item of each group, and where its header begins.
    private let sectionStart: [Int]
    private let sectionTop: [CGFloat]
    private var grouped: Bool { !sections.isEmpty }

    public init(count: Int, cell: CGSize, flow: Flow, viewport: CGSize, inset: CGFloat = 6, sections: [Int] = [], header: CGFloat = 0) {
        let groups = flow == .rows ? sections.map { max(0, $0) } : []
        self.count = groups.isEmpty ? max(0, count) : groups.reduce(0, +)
        self.cell = CGSize(width: max(1, cell.width), height: max(1, cell.height))
        self.flow = flow
        self.inset = inset
        let room = flow == .rows ? viewport.width : viewport.height
        let side = flow == .rows ? self.cell.width : self.cell.height
        let fitting = ((room.isFinite ? room : 0) - 2 * inset) / side
        perLine = max(1, Int(fitting.rounded(.down)))
        self.sections = groups
        self.header = groups.isEmpty ? 0 : max(0, header)
        var starts: [Int] = [], tops: [CGFloat] = []
        var first = 0, top = inset
        for items in groups {
            starts.append(first); tops.append(top)
            top += self.header + CGFloat((items + perLine - 1) / perLine) * self.cell.height
            first += items
        }
        sectionStart = starts; sectionTop = tops
    }

    public var lines: Int { (count + perLine - 1) / perLine }

    // MARK: Groups

    private func lines(in section: Int) -> Int { (sections[section] + perLine - 1) / perLine }
    /// The group an item belongs to: the last group starting at or before it (an empty group
    /// starts where the next one does, so the last of them is the one with the item).
    private func section(of index: Int) -> Int {
        var low = 0, high = sections.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if sectionStart[middle] <= index { low = middle } else { high = middle - 1 }
        }
        return low
    }
    /// The group whose band (header and rows) holds a height.
    private func section(atY y: CGFloat) -> Int? {
        guard grouped, y >= inset else { return nil }
        var low = 0, high = sections.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if sectionTop[middle] <= y { low = middle } else { high = middle - 1 }
        }
        let bottom = sectionTop[low] + header + CGFloat(lines(in: low)) * cell.height
        return y < bottom ? low : nil
    }
    public func headerFrame(at section: Int) -> CGRect {
        guard sections.indices.contains(section) else { return .zero }
        return CGRect(x: inset, y: sectionTop[section], width: CGFloat(perLine) * cell.width, height: header)
    }
    /// The group whose header is under a point.
    public func headerIndex(at point: CGPoint) -> Int? {
        guard let found = section(atY: point.y), point.x >= inset, point.x < inset + CGFloat(perLine) * cell.width,
              point.y < sectionTop[found] + header else { return nil }
        return found
    }

    public var contentSize: CGSize {
        if grouped {
            let bottom = sectionTop.last.map { $0 + header + CGFloat(lines(in: sections.count - 1)) * cell.height } ?? inset
            return CGSize(width: 2 * inset + CGFloat(perLine) * cell.width, height: bottom + inset)
        }
        switch flow {
        case .rows: return CGSize(width: 2 * inset + CGFloat(perLine) * cell.width, height: 2 * inset + CGFloat(lines) * cell.height)
        case .columns: return CGSize(width: 2 * inset + CGFloat(lines) * cell.width, height: 2 * inset + CGFloat(perLine) * cell.height)
        }
    }

    private func position(of index: Int) -> (column: Int, row: Int) {
        flow == .rows ? (index % perLine, index / perLine) : (index / perLine, index % perLine)
    }

    private func index(column: Int, row: Int) -> Int {
        flow == .rows ? row * perLine + column : column * perLine + row
    }

    private var columns: Int { flow == .rows ? perLine : lines }
    private var rows: Int { flow == .rows ? lines : perLine }

    public func frame(at index: Int) -> CGRect {
        if grouped {
            guard (0..<count).contains(index) else { return .zero }
            let found = section(of: index), local = index - sectionStart[found]
            return CGRect(x: inset + CGFloat(local % perLine) * cell.width,
                          y: sectionTop[found] + header + CGFloat(local / perLine) * cell.height, width: cell.width, height: cell.height)
        }
        let place = position(of: index)
        return CGRect(x: inset + CGFloat(place.column) * cell.width, y: inset + CGFloat(place.row) * cell.height,
                      width: cell.width, height: cell.height)
    }

    public func index(at point: CGPoint) -> Int? {
        if grouped {
            guard let found = section(atY: point.y) else { return nil }
            let below = point.y - sectionTop[found] - header
            let column = ((point.x - inset) / cell.width).rounded(.down)
            guard below >= 0, column >= 0, column < CGFloat(perLine) else { return nil }
            let local = Int((below / cell.height).rounded(.down)) * perLine + Int(column)
            return local < sections[found] ? sectionStart[found] + local : nil
        }
        let x = ((point.x - inset) / cell.width).rounded(.down), y = ((point.y - inset) / cell.height).rounded(.down)
        guard x >= 0, y >= 0, x < CGFloat(columns), y < CGFloat(rows) else { return nil }
        let found = index(column: Int(x), row: Int(y))
        return found < count ? found : nil
    }

    /// The items whose cells touch the rectangle, in ascending order.
    public func indexes(in rect: CGRect) -> [Int] {
        guard count > 0, rect.width >= 0, rect.height >= 0, !rect.isNull, !rect.isInfinite else { return [] }
        if grouped {
            let first = max(0, Int(((rect.minX - inset) / cell.width).rounded(.down)))
            let last = min(perLine - 1, Int(((rect.maxX - inset) / cell.width).rounded(.up)) - 1)
            guard first <= last else { return [] }
            var found: [Int] = []
            for group in sections.indices where sections[group] > 0 {
                let top = sectionTop[group] + header
                let bottom = top + CGFloat(lines(in: group)) * cell.height
                guard bottom > rect.minY, top < rect.maxY || rect.height == 0 && top <= rect.minY else { continue }
                let firstRow = max(0, Int(((rect.minY - top) / cell.height).rounded(.down)))
                let lastRow = min(lines(in: group) - 1, Int(((rect.maxY - top) / cell.height).rounded(.up)) - 1)
                guard firstRow <= lastRow else { continue }
                for row in firstRow...lastRow { for column in first...last {
                    let local = row * perLine + column
                    if local < sections[group] { found.append(sectionStart[group] + local) }
                } }
            }
            return found
        }
        func span(_ low: CGFloat, _ high: CGFloat, side: CGFloat, limit: Int) -> ClosedRange<Int>? {
            let first = max(0, Int(((low - inset) / side).rounded(.down)))
            let last = min(limit - 1, Int(((high - inset) / side).rounded(.up)) - 1)
            return first <= last ? first...last : nil
        }
        guard let across = span(rect.minX, rect.maxX, side: cell.width, limit: columns),
              let down = span(rect.minY, rect.maxY, side: cell.height, limit: rows) else { return [] }
        var found: [Int] = []
        found.reserveCapacity(across.count * down.count)
        for row in down { for column in across {
            let item = index(column: column, row: row)
            if item < count { found.append(item) }
        } }
        return flow == .rows ? found : found.sorted()
    }

    /// The item an arrow key leads to, or nil at an edge. Arrows do not wrap to another line; one
    /// that points at the empty end of the last line lands on the last item.
    public func neighbor(of index: Int, _ direction: Direction) -> Int? {
        guard (0..<count).contains(index) else { return nil }
        if grouped { return groupedNeighbor(of: index, direction) }
        let place = position(of: index)
        var column = place.column, row = place.row
        switch direction {
        case .left: column -= 1
        case .right: column += 1
        case .up: row -= 1
        case .down: row += 1
        }
        guard column >= 0, row >= 0, column < columns, row < rows else { return nil }
        let target = self.index(column: column, row: row)
        if target < count { return target }
        // Only a move onto the last, incomplete line can fall past the end.
        let alongFlow = flow == .rows ? direction == .down : direction == .right
        return alongFlow && count - 1 != index ? count - 1 : nil
    }

    /// Across groups: down from a group's last row goes to the first row of the next group with
    /// items, at the nearest column; up from a first row, to the last row of the group before.
    private func groupedNeighbor(of index: Int, _ direction: Direction) -> Int? {
        let found = section(of: index), local = index - sectionStart[found]
        let column = local % perLine, row = local / perLine
        switch direction {
        case .left: return column > 0 ? index - 1 : nil
        case .right: return column + 1 < perLine && local + 1 < sections[found] ? index + 1 : nil
        case .down:
            if row + 1 < lines(in: found) { return sectionStart[found] + min((row + 1) * perLine + column, sections[found] - 1) }
            guard let next = ((found + 1)..<sections.count).first(where: { sections[$0] > 0 }) else { return nil }
            return sectionStart[next] + min(column, sections[next] - 1)
        case .up:
            if row > 0 { return index - perLine }
            guard let previous = (0..<found).reversed().first(where: { sections[$0] > 0 }) else { return nil }
            let lastRow = lines(in: previous) - 1
            return sectionStart[previous] + min(lastRow * perLine + column, sections[previous] - 1)
        }
    }

    /// The item one screenful before or after, staying in the same position across the flow.
    public func page(from index: Int, forward: Bool, viewport: CGSize) -> Int {
        guard (0..<count).contains(index) else { return max(0, min(count - 1, index)) }
        if grouped {
            // Row by row, across groups, until a screenful is passed.
            let start = frame(at: index).minY
            var target = index
            while let next = neighbor(of: target, forward ? .down : .up) {
                target = next
                if abs(frame(at: target).minY - start) >= viewport.height { break }
            }
            return target
        }
        let room = flow == .rows ? viewport.height : viewport.width
        let side = flow == .rows ? cell.height : cell.width
        let step = max(1, Int((room / side).rounded(.down))) * perLine
        var target = index
        if forward { while target + perLine < count, target - index < step { target += perLine } }
        else { while target - perLine >= 0, index - target < step { target -= perLine } }
        return target
    }
}
