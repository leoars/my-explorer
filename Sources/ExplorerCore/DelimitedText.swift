// SPDX-License-Identifier: Apache-2.0
import Foundation

/// A CSV or TSV file as a table: its first record names the columns.
public struct DelimitedTable: Equatable, Sendable {
    public let header: [String]
    /// The records after the first, up to the limit asked for; a record may be shorter or longer
    /// than the header.
    public let rows: [[String]]
    /// The widest record kept, header included, within the column limit.
    public let columnCount: Int
    /// How many records the file has after the first, kept or not.
    public let totalRows: Int
    public let delimiter: Character
    /// Some record has more fields than the column limit: the rest of it is not shown.
    public let columnsCut: Bool
}

/// Reads delimited text the way spreadsheets write it (RFC 4180): fields set apart by a
/// delimiter, records by a line break, a field in double quotes when it holds either, and a
/// quote inside it written twice.
public enum DelimitedText {
    public static let rowLimit = 5_000
    public static let columnLimit = 256
    public static let cellLimit = 2_000
    private static let candidates: [Character] = [",", ";", "\t", "|"]

    public static func isDelimited(_ url: URL) -> Bool {
        ["csv", "tsv", "tab"].contains(url.pathExtension.lowercased())
    }

    /// A `.tsv` is set apart by tabs whatever else is in it.
    public static func delimiter(for url: URL) -> Character? {
        ["tsv", "tab"].contains(url.pathExtension.lowercased()) ? "\t" : nil
    }

    /// The delimiter that splits the first records into the same number of fields, more than one.
    public static func detectDelimiter(_ text: String) -> Character {
        let bytes = Array(text.utf8)
        var best: (delimiter: Character, score: Int) = (",", 0)
        for candidate in candidates {
            var counts: [Int: Int] = [:]
            scan(bytes, delimiter: candidate.asciiValue!, recordLimit: 20, fieldLimit: 0) { _, count in counts[count, default: 0] += 1 }
            guard let modal = counts.max(by: { ($0.value, $0.key) < ($1.value, $1.key) }), modal.key > 1 else { continue }
            let score = modal.value * 1_000 + modal.key
            if score > best.score { best = (candidate, score) }
        }
        return best.delimiter
    }

    /// Nil when the text has no record at all.
    public static func parse(_ text: String, delimiter: Character? = nil, rowLimit: Int = rowLimit,
                             columnLimit: Int = columnLimit, cellLimit: Int = cellLimit) -> DelimitedTable? {
        // Excel may write the delimiter in a first line of its own, "sep=;": it is not a record.
        var text = text
        var declared: Character?
        if let line = text.split(maxSplits: 1, omittingEmptySubsequences: false, whereSeparator: \.isNewline).first,
           line.count == 5, line.lowercased().hasPrefix("sep="), let last = line.last, last.isASCII, last != "\"" {
            declared = last
            text = String(text.dropFirst(5).drop(while: \.isNewline))
        }
        let delimiter = declared ?? delimiter.flatMap { $0.isASCII ? $0 : nil } ?? detectDelimiter(text)
        var header: [String]?
        var rows: [[String]] = []
        var total = 0, columns = 0
        var cut = false
        func cells(_ fields: [[UInt8]]) -> [String] {
            fields.map { field in
                // Cut by bytes first: counting the characters of a field of megabytes is slow.
                let cell = String(decoding: field.prefix(cellLimit * 4 + 4), as: UTF8.self)
                return cell.count > cellLimit || field.count > cellLimit * 4 + 4 ? String(cell.prefix(cellLimit)) + "…" : cell
            }
        }
        scan(Array(text.utf8), delimiter: delimiter.asciiValue!, recordLimit: .max, fieldLimit: columnLimit) { fields, count in
            if Task.isCancelled { return }
            if count > columnLimit { cut = true }
            if header == nil {
                header = cells(fields)
                columns = header!.count
            } else {
                total += 1
                guard rows.count < rowLimit else { return }
                let row = cells(fields)
                columns = max(columns, row.count)
                rows.append(row)
            }
        }
        guard let header else { return nil }
        return DelimitedTable(header: header, rows: rows, columnCount: columns, totalRows: total, delimiter: delimiter, columnsCut: cut)
    }

    /// Calls `record` with the first `fieldLimit` fields of each record, quotes removed, and with
    /// how many fields it has in all. An empty line is no record.
    private static func scan(_ bytes: [UInt8], delimiter: UInt8, recordLimit: Int, fieldLimit: Int, record: ([[UInt8]], Int) -> Void) {
        var fields: [[UInt8]] = []
        var fieldCount = 0, records = 0
        var index = 0
        // Whether the record is more than an empty line.
        var blank = true
        let count = bytes.count
        func end() {
            if !(fieldCount == 1 && blank) {
                record(fields, fieldCount)
                records += 1
            }
            fields.removeAll(keepingCapacity: true)
            fieldCount = 0
            blank = true
        }
        while index < count, records < recordLimit {
            // One field; past the limit it is only stepped over.
            let keep = fieldCount < fieldLimit
            if bytes[index] == 0x22 {
                blank = false
                var unquoted: [UInt8] = []
                index += 1
                while index < count {
                    if bytes[index] == 0x22 {
                        if index + 1 < count, bytes[index + 1] == 0x22 {
                            if keep { unquoted.append(0x22) }
                            index += 2
                            continue
                        }
                        index += 1
                        break
                    }
                    if keep { unquoted.append(bytes[index]) }
                    index += 1
                }
                // Whatever follows the closing quote up to the delimiter belongs to the field.
                while index < count, bytes[index] != delimiter, bytes[index] != 0x0A, bytes[index] != 0x0D {
                    if keep { unquoted.append(bytes[index]) }
                    index += 1
                }
                if keep { fields.append(unquoted) }
            } else {
                let start = index
                while index < count, bytes[index] != delimiter, bytes[index] != 0x0A, bytes[index] != 0x0D { index += 1 }
                if index > start { blank = false }
                if keep { fields.append(Array(bytes[start..<index])) }
            }
            fieldCount += 1
            // What ends it.
            if index >= count { end(); break }
            if bytes[index] == delimiter {
                index += 1
                // A delimiter at the very end leaves one last, empty field.
                if index >= count {
                    if fieldCount < fieldLimit { fields.append([]) }
                    fieldCount += 1
                    end()
                }
                continue
            }
            if bytes[index] == 0x0D, index + 1 < count, bytes[index + 1] == 0x0A { index += 1 }
            index += 1
            end()
        }
    }
}
