// SPDX-License-Identifier: Apache-2.0
import Foundation
import Darwin
import CArchive

/// What an archive holds, read from its headers alone: nothing is extracted.
public struct ArchiveListing: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let path: String
        public let isDirectory: Bool
        public let isLink: Bool
        /// Nil when the archive does not say (some streams only know it after the data).
        public let size: Int64?
        public let modified: Date?
    }
    /// The first entries, in the order of their paths.
    public let entries: [Entry]
    /// Every entry met, listed or not.
    public let totalEntries: Int
    /// The sizes of the files met, added up; nil when the archive gives none.
    public let totalBytes: Int64?
    /// False when reading stopped early (too long, or a damaged archive): there may be more.
    public let complete: Bool
    public let encrypted: Bool
}

public enum ArchiveListingReader {
    public static let entryLimit = 5_000
    private static let extensions: Set<String> = [
        "zip", "jar", "war", "ear", "aar", "apk", "ipa", "whl", "xpi", "vsix", "nupkg",
        "tar", "tgz", "tbz", "tbz2", "txz", "7z", "rar", "cpio", "cab", "iso"
    ]
    private static let compressedTar = [".tar.gz", ".tar.bz2", ".tar.xz", ".tar.z", ".tar.lzma", ".tar.lz"]

    public static func isArchive(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return extensions.contains(url.pathExtension.lowercased()) || compressedTar.contains(where: name.hasSuffix)
    }

    /// The file as libarchive reads it: a little at a time, so that reading can be given up
    /// between two pieces. The library's own file reader cannot be interrupted while it skips a
    /// member of a compressed stream, which may be gigabytes made out of a few kilobytes.
    private final class Source {
        static let size = 8_192
        let descriptor: Int32
        let length: Int64
        let deadline: Date
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Source.size, alignment: 16)
        var stopped = false
        init(descriptor: Int32, length: Int64, deadline: Date) { self.descriptor = descriptor; self.length = length; self.deadline = deadline }
        deinit { buffer.deallocate() }
    }

    /// The name of an entry. Archives made by old programs have names in the encoding of the
    /// system that made them, which the archive does not record: such a name is read in the
    /// encoding that fits it best among the common ones, rather than shown with holes in it.
    static func name(_ raw: UnsafePointer<CChar>) -> String {
        if let name = String(validatingCString: raw) { return name }
        let data = Data(bytes: raw, count: strlen(raw))
        let suggested: [String.Encoding] = [.shiftJIS, .windowsCP1252, String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.EUC_KR.rawValue))),
                                            String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))]
        var guessed: NSString?
        let encoding = NSString.stringEncoding(for: data, encodingOptions: [
            .suggestedEncodingsKey: suggested.map { NSNumber(value: $0.rawValue) }, .useOnlySuggestedEncodingsKey: true, .allowLossyKey: false
        ], convertedString: &guessed, usedLossyConversion: nil)
        if encoding != 0, let guessed { return guessed as String }
        // Every byte is a character in Latin-1.
        return String(data: data, encoding: .isoLatin1) ?? String(cString: raw)
    }

    /// Nil when the file cannot be read as an archive at all. A compressed stream has to be read
    /// through to be listed, so the reading gives up after `timeLimit` and says it is not complete.
    public static func read(_ url: URL, entryLimit: Int = entryLimit, timeLimit: TimeInterval = 4) -> ArchiveListing? {
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, let reader = archive_read_new() else { return nil }
        defer { archive_read_free(reader) }
        // Only the compressions the system library undoes itself. For the others (zstd, lz4,
        // lzop, lrzip, grzip) it would run a program found in PATH and hand it the file.
        for filter in [archive_read_support_filter_gzip, archive_read_support_filter_bzip2, archive_read_support_filter_xz,
                       archive_read_support_filter_lzma, archive_read_support_filter_lzip, archive_read_support_filter_compress] {
            _ = filter(reader)
        }
        // Only formats that are archives: the "raw" and "mtree" readers would take any file.
        for support in [archive_read_support_format_zip, archive_read_support_format_tar, archive_read_support_format_gnutar,
                        archive_read_support_format_7zip, archive_read_support_format_rar, archive_read_support_format_rar5,
                        archive_read_support_format_cpio, archive_read_support_format_cab, archive_read_support_format_iso9660] {
            _ = support(reader)
        }
        let deadline = Date().addingTimeInterval(timeLimit)
        let source = Source(descriptor: descriptor, length: info.st_size, deadline: deadline)
        archive_read_set_callback_data(reader, Unmanaged.passUnretained(source).toOpaque())
        archive_read_set_read_callback(reader) { _, data, buffer in
            guard let data else { return -1 }
            let source = Unmanaged<Source>.fromOpaque(data).takeUnretainedValue()
            if Task.isCancelled || Date() > source.deadline { source.stopped = true; return -1 }
            buffer?.pointee = UnsafeRawPointer(source.buffer)
            while true {
                let count = Darwin.read(source.descriptor, source.buffer, Source.size)
                if count < 0, errno == EINTR { continue }
                return count
            }
        }
        archive_read_set_skip_callback(reader) { _, data, request in
            guard let data else { return 0 }
            let source = Unmanaged<Source>.fromOpaque(data).takeUnretainedValue()
            // Never past the end: a file may be sought beyond it, and an archive that breaks off
            // inside a member would then pass for one that ends there.
            let position = lseek(source.descriptor, 0, SEEK_CUR)
            guard position >= 0 else { return 0 }
            let step = max(0, min(request, source.length - position))
            return step > 0 && lseek(source.descriptor, step, SEEK_CUR) >= 0 ? step : 0
        }
        archive_read_set_seek_callback(reader) { _, data, offset, whence in
            guard let data else { return Int64(ARCHIVE_FATAL) }
            let source = Unmanaged<Source>.fromOpaque(data).takeUnretainedValue()
            let position = lseek(source.descriptor, offset, whence)
            return position >= 0 ? position : Int64(ARCHIVE_FATAL)
        }
        // `source` lives until the reader is freed: the defers run in reverse order.
        return withExtendedLifetime(source) { () -> ArchiveListing? in
            guard archive_read_open1(reader) == ARCHIVE_OK else { return nil }
            var entries: [ArchiveListing.Entry] = []
            var total = 0, bytes: Int64 = 0
            var sized = false, complete = true, encrypted = false
            while true {
                if Task.isCancelled { return nil }
                if Date() > deadline { complete = false; break }
                var entry: OpaquePointer?
                let result = archive_read_next_header(reader, &entry)
                if result == ARCHIVE_EOF { break }
                if result == ARCHIVE_RETRY { continue }
                guard result == ARCHIVE_OK || result == ARCHIVE_WARN, let entry else {
                    if Task.isCancelled { return nil }
                    // Not an archive at all, unless it was this reading that gave up; one that
                    // breaks off shows what was read so far.
                    if total == 0, !source.stopped { return nil }
                    complete = false
                    break
                }
                // An entry without a name, or the folder the archive was made from, is no item.
                let converted = archive_entry_pathname_utf8(entry)
                guard let raw = converted ?? archive_entry_pathname(entry),
                      raw.pointee != 0, strcmp(raw, ".") != 0, strcmp(raw, "./") != 0 else { continue }
                total += 1
                if archive_entry_is_encrypted(entry) != 0 { encrypted = true }
                let type = archive_entry_filetype(entry)
                let size: Int64? = archive_entry_size_is_set(entry) != 0 && type == UInt32(S_IFREG) ? max(0, archive_entry_size(entry)) : nil
                if let size {
                    sized = true
                    bytes = bytes.addingReportingOverflow(size).overflow ? .max : bytes + size
                }
                if entries.count < entryLimit {
                var path = name(raw)
                // A name is only shown, never used as a path; still, nothing in it may break the line.
                path = String(String.UnicodeScalarView(path.unicodeScalars.map { $0.properties.generalCategory == .control ? " " : $0 }))
                while path.count > 1, path.hasSuffix("/") { path.removeLast() }
                if path.hasPrefix("./"), path.count > 2 { path.removeFirst(2) }
                let seconds = archive_entry_mtime_is_set(entry) != 0 ? archive_entry_mtime(entry) : 0
                entries.append(ArchiveListing.Entry(path: path, isDirectory: type == UInt32(S_IFDIR), isLink: type == UInt32(S_IFLNK), size: size,
                                                    modified: seconds > 0 ? Date(timeIntervalSince1970: TimeInterval(seconds)) : nil))
                }
                // Stepping over the data here, and not on the way to the next header, tells an
                // archive that breaks off inside a file from one that ends.
                let skipped = archive_read_data_skip(reader)
                if skipped != ARCHIVE_OK, skipped != ARCHIVE_WARN, skipped != ARCHIVE_EOF {
                    if Task.isCancelled { return nil }
                    complete = false
                    break
                }
            }
            if total == 0, complete {
                // The tar reader takes a file that starts with empty blocks (a UDF disk image,
                // for one) for an archive with nothing in it. Only a ZIP or a 7z is truly empty.
                let format = archive_format(reader) & ARCHIVE_FORMAT_BASE_MASK
                guard format == ARCHIVE_FORMAT_ZIP || format == ARCHIVE_FORMAT_7ZIP else { return nil }
            }
            if archive_read_has_encrypted_entries(reader) > 0 { encrypted = true }
            entries.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            return ArchiveListing(entries: entries, totalEntries: total, totalBytes: sized ? bytes : nil, complete: complete, encrypted: encrypted)
        }
    }
}
