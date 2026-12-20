// SPDX-License-Identifier: Apache-2.0
import Foundation

/// An object or array of a laid-out JSON text that takes more than one line, and so can be
/// collapsed. The offsets count UTF-16 units, as the text view that shows it does.
public struct JSONFoldRegion: Equatable, Sendable {
    /// Where the opening bracket is.
    public let open: Int
    /// Where the closing bracket is.
    public let close: Int
    /// How many objects and arrays it is inside of; 0 for a value at the top.
    public let depth: Int

    public init(open: Int, close: Int, depth: Int) {
        self.open = open
        self.close = close
        self.depth = depth
    }
}

public enum JSONFolds {
    /// Past this many levels a document gets none: its text is shown whole.
    public static let regionLimit = 200_000

    /// The objects and arrays of `text` that span lines, in the order they open. `text` is valid
    /// JSON (or JSON Lines) as `JSONFormatter` lays it out; brackets inside strings are not levels.
    public static func regions(in text: String, limit: Int = regionLimit) -> [JSONFoldRegion] {
        var regions: [JSONFoldRegion] = []
        // For each open container: its place in `regions` if it got one yet, and where it opened.
        var stack: [(open: Int, line: Int)] = []
        var slots: [Int] = []
        var inString = false, escaped = false
        var line = 0, offset = 0
        for unit in text.utf16 {
            defer { offset += 1 }
            if inString {
                if escaped { escaped = false } else if unit == 0x5C { escaped = true } else if unit == 0x22 { inString = false }
                continue
            }
            switch unit {
            case 0x22:
                inString = true
            case 0x0A:
                line += 1
            case 0x7B, 0x5B:
                stack.append((offset, line))
                // Kept in opening order: the slot is taken now and filled when it closes.
                slots.append(regions.count)
                regions.append(JSONFoldRegion(open: offset, close: -1, depth: stack.count - 1))
            case 0x7D, 0x5D:
                guard let opened = stack.popLast(), let slot = slots.popLast() else { return [] }
                regions[slot] = JSONFoldRegion(open: opened.open, close: opened.line == line ? -1 : offset, depth: stack.count)
            default:
                break
            }
        }
        guard stack.isEmpty else { return [] }
        regions.removeAll { $0.close < 0 }
        return regions.count <= limit ? regions : []
    }
}
