// SPDX-License-Identifier: Apache-2.0
import Foundation
import Darwin
import CArchive

public struct ArchiveFailure: Error, Sendable {
    public enum Reason: String, Sendable {
        case invalidSelection, destinationExists, invalidDestination, unsafeEntry, unsupportedEntry
        case unsupportedArchive, encryptedArchive, corruptArchive, limitExceeded, cancelled, io
    }
    public let reason: Reason
    public let detail: String
    public init(_ reason: Reason, detail: String = "") { self.reason = reason; self.detail = detail }
}

/// The name of the ZIP a selection goes into.
public enum ArchiveNaming {
    /// The name the items share, without the extension of files: "Report.pdf" and "Report.docx"
    /// give "Report". A folder keeps its whole name (a dot there is no extension). Nil when the
    /// items have different names. Names differing only in case are the same, as on the disk.
    public static func sharedStem(of items: [(name: String, isDirectory: Bool)]) -> String? {
        let stems = items.map { $0.isDirectory ? $0.name : ($0.name as NSString).deletingPathExtension }
        guard let first = stems.first, !first.isEmpty, stems.allSatisfy({ key($0) == key(first) }) else { return nil }
        return first
    }
    static func key(_ name: String) -> String { name.precomposedStringWithCanonicalMapping.lowercased() }

    /// Whether a selection may go into `zip`: nothing there yet, or a regular file that is not
    /// itself one of the items.
    public static func canHold(_ urls: [URL], in zip: URL) -> Bool {
        var info = stat()
        guard lstat(zip.path, &info) == 0 else { return errno == ENOENT }
        guard info.st_mode & S_IFMT == S_IFREG else { return false }
        return !urls.contains { url in
            var source = stat()
            return lstat(url.path, &source) == 0 && source.st_dev == info.st_dev && source.st_ino == info.st_ino
        }
    }
}

/// ZIP/ZIP64. Never follows archive links or writes outside staging. An existing destination is
/// replaced only by `add`, whole and at the end: until then, and on any failure, it stays as it was.
public struct ArchiveService: Sendable {
    public struct Limits: Sendable {
        public let entries: Int
        public let totalBytes: Int64
        public let fileBytes: Int64
        public let depth: Int
        public init(entries: Int = 10_000, totalBytes: Int64 = 2_147_483_648,
                    fileBytes: Int64 = 1_073_741_824, depth: Int = 64) {
            self.entries = max(0, entries); self.totalBytes = max(0, totalBytes)
            self.fileBytes = max(0, fileBytes); self.depth = max(0, depth)
        }
    }
    public let limits: Limits
    public init(limits: Limits = Limits()) { self.limits = limits }

    public func compress(urls: [URL], to destination: URL) async throws -> URL {
        try cancelled()
        let worker = Task.detached(priority: .userInitiated) { try compressSynchronously(urls, to: destination) }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    /// Adds items to an existing ZIP. An entry of the same name is replaced; a folder already there
    /// is merged, and everything else in the ZIP is kept.
    public func add(urls: [URL], to archive: URL, journal: ArchiveJournal? = nil) async throws -> URL {
        try cancelled()
        let worker = Task.detached(priority: .userInitiated) {
            try rewriteSynchronously(archive, adding: urls.map { ($0, $0.lastPathComponent) }, journal: journal)
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    /// `add` when the ZIP is already there, `compress` when it is not.
    public func compressOrAdd(urls: [URL], to destination: URL, journal: ArchiveJournal? = nil) async throws -> URL {
        var info = stat()
        if lstat(destination.path, &info) == 0 { return try await add(urls: urls, to: destination, journal: journal) }
        return try await compress(urls: urls, to: destination)
    }

    public func extract(archiveURL: URL, to destination: URL) async throws -> URL {
        try cancelled()
        let worker = Task.detached(priority: .userInitiated) { try extractSynchronously(archiveURL, to: destination) }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    // MARK: A ZIP browsed as a folder (`ArchiveFileSystem`)

    /// Tells whether a ZIP is still the one that was read.
    struct Stamp: Equatable, Sendable {
        let device: Int32, inode: UInt64, size: Int64, seconds: Int, nanoseconds: Int
        init(_ info: stat) {
            device = info.st_dev; inode = info.st_ino; size = info.st_size
            seconds = info.st_mtimespec.tv_sec; nanoseconds = info.st_mtimespec.tv_nsec
        }
    }
    struct IndexEntry: Sendable {
        let path: String, isDirectory: Bool, isLink: Bool, size: Int64, modified: Date?, permissions: UInt32
    }
    /// What a ZIP becomes: the entries kept (old name to new), and the files and folders added.
    struct Rewrite: Sendable {
        var kept: [String: String] = [:]
        var files: [(url: URL, name: String)] = []
        var folders: [(name: String, modified: Date?)] = []
        var totalBytes: Int64 = 0
    }

    private func detached<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try cancelled()
        let worker = Task.detached(priority: .userInitiated, operation: work)
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    func checkName(_ path: String) throws { _ = try checkedPath(path) }

    /// Everything in the ZIP, without reading the contents. Links are listed, never followed.
    func index(of archive: URL) async throws -> (entries: [IndexEntry], stamp: Stamp) {
        try await detached {
            let input = try openArchive(archive, allowingLinks: true)
            defer { close(input.descriptor) }
            var entries: [IndexEntry] = []
            try forEachEntry(of: input, allowingLinks: true) { _, entry in
                let seconds = archive_entry_mtime_is_set(entry.handle) != 0 ? archive_entry_mtime(entry.handle) : 0
                entries.append(IndexEntry(path: entry.path, isDirectory: entry.isDirectory, isLink: entry.isLink, size: entry.size,
                                          modified: seconds > 0 ? Date(timeIntervalSince1970: TimeInterval(seconds)) : nil,
                                          permissions: UInt32(archive_entry_perm(entry.handle) & 0o777)))
            }
            return (entries, Stamp(input.info))
        }
    }

    /// Copies files out of the ZIP to new files, in one reading.
    func copyOut(_ wanted: [String: URL], of archive: URL, read: Stamp) async throws {
        try await detached {
            let input = try openArchive(archive, allowingLinks: true)
            defer { close(input.descriptor) }
            guard Stamp(input.info) == read else { throw ArchiveFailure(.io, detail: "The ZIP changed meanwhile") }
            let quarantine = FileQuarantine(descriptor: input.descriptor)
            var bytes: Int64 = 0, missing = Set(wanted.keys)
            try forEachEntry(of: input, allowingLinks: true) { reader, entry in
                guard missing.remove(entry.path) != nil, let target = wanted[entry.path] else { return }
                guard !entry.isDirectory, !entry.isLink else { throw ArchiveFailure(.unsupportedEntry) }
                try writeFile(entry, from: reader, to: target, total: &bytes, quarantine: quarantine)
            }
            guard missing.isEmpty else { throw ArchiveFailure(.corruptArchive) }
        }
    }

    func rewrite(_ archive: URL, read: Stamp, plan: Rewrite, journal: ArchiveJournal? = nil, progress: RemoteProgress?) async throws {
        try await detached {
            _ = try rewriteSynchronously(archive, read: read, adding: plan.files, folders: plan.folders, journal: journal,
                                         progress: progress.map { report in { report($0, plan.totalBytes) } }) { plan.kept[$0] }
        }
    }

    private func cancelled() throws {
        if Task.isCancelled { throw ArchiveFailure(.cancelled) }
    }

    private func stage(for destination: URL, replacing: Bool = false) throws -> URL {
        try cancelled()
        guard !LocalTransferRecovery.isProtected(destination) else { throw ArchiveFailure(.invalidDestination) }
        guard destination.isFileURL, !destination.lastPathComponent.isEmpty,
              destination.path != "/" else { throw ArchiveFailure(.invalidDestination) }
        var info = stat()
        if lstat(destination.path, &info) == 0 {
            guard replacing else { throw ArchiveFailure(.destinationExists) }
        } else if replacing || errno != ENOENT { throw io("destination") }
        let parent = destination.deletingLastPathComponent()
        guard stat(parent.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw ArchiveFailure(.invalidDestination)
        }
        let staging = parent.appendingPathComponent(".my-explorer-archive-\(UUID().uuidString)")
        guard mkdir(staging.path, 0o700) == 0 else { throw io("staging") }
        return staging
    }

    private func publish(_ staged: URL, to destination: URL) throws -> URL {
        try cancelled()
        guard !LocalTransferRecovery.isProtected(destination) else { throw ArchiveFailure(.invalidDestination) }
        guard renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST || errno == ENOTEMPTY { throw ArchiveFailure(.destinationExists) }
            throw io("publish")
        }
        return destination
    }

    /// Puts the rewritten ZIP in the place of the one it was made from, if that one is still the
    /// file that was read, unchanged. With a journal, the former file is kept aside for Undo.
    private func publish(_ staged: URL, replacing archive: URL, read: Stamp, journal: ArchiveJournal?) throws -> URL {
        try cancelled()
        var now = stat()
        guard lstat(archive.path, &now) == 0, Stamp(now) == read else {
            throw ArchiveFailure(.io, detail: "The ZIP changed meanwhile")
        }
        guard let journal else {
            guard rename(staged.path, archive.path) == 0 else { throw io("publish") }
            return archive
        }
        let root = try LocalTransferService.recoveryRoot(in: archive.deletingLastPathComponent())
        let backup = root.appendingPathComponent("previous.zip")
        var kept = false
        defer { if !kept { try? FileManager.default.removeItem(at: root) } }
        // A second name for the same file: at no moment is the ZIP missing from its place.
        if link(archive.path, backup.path) == 0 {
            guard ArchiveChange.stamp(backup) == read else { throw ArchiveFailure(.io, detail: "The ZIP changed meanwhile") }
            guard rename(staged.path, archive.path) == 0 else { throw io("publish") }
        } else {
            // Disks without hard links (exFAT): moved aside, and back if the new one cannot take its place.
            guard rename(archive.path, backup.path) == 0 else { throw io("keep the former ZIP") }
            guard rename(staged.path, archive.path) == 0 else {
                let failure = io("publish")
                if rename(backup.path, archive.path) != 0 {
                    kept = true
                    throw LocalTransferFailure(.recoveryRequired, recoveryLocations: [backup])
                }
                throw failure
            }
        }
        kept = true
        guard let after = ArchiveChange.stamp(archive) else { throw LocalTransferFailure(.recoveryRequired, recoveryLocations: [backup]) }
        journal.add(ArchiveChange(archive: archive, root: root, backup: backup, before: read, after: after))
        return archive
    }

    private func io(_ operation: String) -> ArchiveFailure {
        ArchiveFailure(.io, detail: "\(operation): \(String(cString: strerror(errno)))")
    }

    private func libraryFailure(_ handle: OpaquePointer, reason: ArchiveFailure.Reason) -> ArchiveFailure {
        ArchiveFailure(reason, detail: archive_error_string(handle).map { String(cString: $0) } ?? "libarchive")
    }

    private func checkedPath(_ name: String) throws -> [String] {
        guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\\"), !name.contains(":"),
              !name.utf8.contains(0) else { throw ArchiveFailure(.unsafeEntry) }
        let components = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let parts = components.last == "" ? Array(components.dropLast()) : components
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw ArchiveFailure(.unsafeEntry)
        }
        guard parts.count <= limits.depth else { throw ArchiveFailure(.limitExceeded) }
        return parts
    }

    private func checkSources(_ urls: [URL], destination: URL) throws {
        guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { throw ArchiveFailure(.invalidSelection) }
        for url in urls {
            do { try LocalTransferRecovery.assertExportable(url) }
            catch { throw ArchiveFailure(Task.isCancelled ? .cancelled : .unsupportedEntry) }
        }
        // Staging inside a selected directory would cause the ZIP to recursively include itself.
        let outputPath = destination.deletingLastPathComponent().resolvingSymlinksInPath().path
        for url in urls {
            let source = url.resolvingSymlinksInPath().path
            if outputPath == source || outputPath.hasPrefix(source + "/") {
                throw ArchiveFailure(.invalidDestination)
            }
        }
    }

    private func compressSynchronously(_ urls: [URL], to destination: URL) throws -> URL {
        try checkSources(urls, destination: destination)
        let staging = try stage(for: destination)
        defer { try? FileManager.default.removeItem(at: staging) }
        let payload = staging.appendingPathComponent("payload.zip")
        let packer = try Packer(service: self, payload: payload)
        for url in urls { try packer.append(url, as: url.lastPathComponent) }
        try packer.finish()
        return try publish(payload, to: destination)
    }

    /// Writes the ZIP anew beside itself and swaps it in: `adding` and `folders` first, then every
    /// entry they do not take the place of, under the name `keeping` gives it (nil leaves it out).
    /// Links already in the ZIP stay as they are. `read`: the ZIP the changes were planned on.
    private func rewriteSynchronously(_ archive: URL, read: Stamp? = nil, adding: [(url: URL, name: String)],
                                      folders: [(name: String, modified: Date?)] = [], journal: ArchiveJournal? = nil,
                                      progress: ((Int64) -> Void)? = nil,
                                      keeping: (String) -> String? = { $0 }) throws -> URL {
        if !adding.isEmpty { try checkSources(adding.map(\.url), destination: archive) }
        guard ArchiveNaming.canHold(adding.map(\.url), in: archive) else { throw ArchiveFailure(.invalidDestination) }
        let input = try openArchive(archive, allowingLinks: true)
        defer { close(input.descriptor) }
        let stamp = Stamp(input.info)
        guard read == nil || read == stamp else { throw ArchiveFailure(.io, detail: "The ZIP changed meanwhile") }
        let staging = try stage(for: archive, replacing: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let payload = staging.appendingPathComponent("payload.zip")
        let packer = try Packer(service: self, payload: payload, progress: progress)
        for folder in folders { try packer.folder(folder.name, modified: folder.modified) }
        for item in adding { try packer.append(item.url, as: item.name) }
        try forEachEntry(of: input, allowingLinks: true) { reader, entry in
            // The same name in another case, or composed otherwise, is the same file on the disk.
            guard let name = keeping(entry.path), !packer.replaces(name) else { return }
            try packer.copy(entry, as: name, from: reader)
        }
        try packer.finish(attributesOf: input.descriptor)
        return try publish(payload, replacing: archive, read: stamp, journal: journal)
    }

    /// A ZIP being written to a new file, within the limits.
    private final class Packer {
        private let service: ArchiveService
        private let output: Int32
        private let writer: OpaquePointer
        private var count = 0, bytes: Int64 = 0
        private var names = Set<String>()
        /// The names written so far, as the disk compares them, and whether each is a folder.
        private var kinds: [String: Bool] = [:]

        private let progress: ((Int64) -> Void)?
        private var reported: Int64 = 0

        init(service: ArchiveService, payload: URL, progress: ((Int64) -> Void)? = nil) throws {
            let output = open(payload.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard output >= 0 else { throw service.io("create ZIP") }
            guard let writer = archive_write_new() else { close(output); throw ArchiveFailure(.io) }
            self.service = service; self.output = output; self.writer = writer; self.progress = progress
            guard archive_write_set_format_zip(writer) == ARCHIVE_OK,
                  archive_write_open_fd(writer, output) == ARCHIVE_OK else { throw service.libraryFailure(writer, reason: .io) }
        }
        deinit { archive_write_free(writer); close(output) }

        /// `attributesOf`: the ZIP this one takes the place of, whose permissions and extended
        /// attributes (tags, comments) it keeps when the volume has them.
        func finish(attributesOf original: Int32? = nil) throws {
            guard archive_write_close(writer) == ARCHIVE_OK else { throw service.libraryFailure(writer, reason: .io) }
            if let original {
                _ = fcopyfile(original, output, nil, copyfile_flags_t(COPYFILE_SECURITY | COPYFILE_XATTR))
                // copyfile puts a quarantine of its own in place of the original one.
                try FileQuarantine(descriptor: original)?.mark(descriptor: output)
            }
            guard fsync(output) == 0 else { throw service.io("flush ZIP") }
        }

        func append(_ url: URL, as name: String) throws {
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else {
                if errno == ELOOP { throw ArchiveFailure(.unsupportedEntry) }
                throw service.io("open source")
            }
            defer { close(fd) }
            try append(fd, name: name, sourceURL: url)
        }

        /// Whether something already written takes the place of an entry of the old ZIP: the same
        /// name, or a file where the entry had a folder above it.
        func replaces(_ name: String) -> Bool {
            let parts = ArchiveNaming.key(name).split(separator: "/")
            if kinds[parts.joined(separator: "/")] != nil { return true }
            return (1..<max(1, parts.count)).contains { kinds[parts.prefix($0).joined(separator: "/")] == false }
        }

        /// Counts bytes written, telling of them now and then.
        private func wrote(_ n: Int) throws {
            bytes += Int64(n)
            guard bytes <= service.limits.totalBytes else { throw ArchiveFailure(.limitExceeded) }
            if let progress, bytes - reported >= 1 << 22 { reported = bytes; progress(bytes) }
        }

        func folder(_ name: String, modified: Date?) throws {
            _ = try service.checkedPath(name)
            count += 1
            guard count <= service.limits.entries else { throw ArchiveFailure(.limitExceeded) }
            kinds[ArchiveNaming.key(name)] = true
            guard let entry = archive_entry_new() else { throw ArchiveFailure(.io) }
            defer { archive_entry_free(entry) }
            archive_entry_set_pathname_utf8(entry, name)
            archive_entry_set_filetype(entry, UInt32(S_IFDIR))
            archive_entry_set_perm(entry, 0o755)
            archive_entry_set_size(entry, 0)
            archive_entry_set_mtime(entry, time_t((modified ?? Date()).timeIntervalSince1970), 0)
            guard archive_write_header(writer, entry) == ARCHIVE_OK,
                  archive_write_finish_entry(writer) == ARCHIVE_OK else { throw service.libraryFailure(writer, reason: .io) }
        }

        func copy(_ entry: Entry, as name: String, from reader: OpaquePointer) throws {
            count += 1
            guard count <= service.limits.entries else { throw ArchiveFailure(.limitExceeded) }
            archive_entry_set_pathname_utf8(entry.handle, name + (entry.isDirectory ? "/" : ""))
            guard archive_write_header(writer, entry.handle) == ARCHIVE_OK else { throw service.libraryFailure(writer, reason: .io) }
            var remaining = entry.size
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                try service.cancelled()
                let n = archive_read_data(reader, &buffer, buffer.count)
                guard n >= 0 else { throw service.libraryFailure(reader, reason: .corruptArchive) }
                if n == 0 { break }
                remaining -= Int64(n)
                guard remaining >= 0 else { throw ArchiveFailure(.corruptArchive) }
                guard archive_write_data(writer, buffer, n) == n else { throw service.libraryFailure(writer, reason: .io) }
                try wrote(n)
            }
            guard remaining == 0 else { throw ArchiveFailure(.corruptArchive) }
            guard archive_write_finish_entry(writer) == ARCHIVE_OK else { throw service.libraryFailure(writer, reason: .io) }
        }

        func append(_ descriptor: Int32, name: String, sourceURL: URL) throws {
            try service.cancelled()
            guard !LocalTransferRecovery.isProtected(sourceURL) else { throw ArchiveFailure(.unsupportedEntry) }
            _ = try service.checkedPath(name)
            count += 1
            guard count <= service.limits.entries else { throw ArchiveFailure(.limitExceeded) }
            guard names.insert(name).inserted else { throw ArchiveFailure(.invalidSelection) }
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { throw service.io("source metadata") }
            let type = info.st_mode & S_IFMT
            guard type == S_IFREG || type == S_IFDIR else { throw ArchiveFailure(.unsupportedEntry) }
            kinds[ArchiveNaming.key(name)] = type == S_IFDIR
            guard info.st_size >= 0, type == S_IFDIR || info.st_size <= service.limits.fileBytes else {
                throw ArchiveFailure(.limitExceeded)
            }
            guard let entry = archive_entry_new() else { throw ArchiveFailure(.io) }
            defer { archive_entry_free(entry) }
            archive_entry_set_pathname_utf8(entry, name)
            archive_entry_set_filetype(entry, UInt32(type))
            // Preserve ordinary permission bits (including executable scripts), never set-ID bits.
            archive_entry_set_perm(entry, info.st_mode & 0o777)
            archive_entry_set_size(entry, type == S_IFDIR ? 0 : info.st_size)
            archive_entry_set_mtime(entry, info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
            guard archive_write_header(writer, entry) == ARCHIVE_OK else { throw service.libraryFailure(writer, reason: .io) }
            if type == S_IFREG {
                var remaining = info.st_size
                var buffer = [UInt8](repeating: 0, count: 65_536)
                while remaining > 0 {
                    try service.cancelled()
                    let n = read(descriptor, &buffer, min(buffer.count, Int(remaining)))
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { throw service.io("source changed or unreadable") }
                    try wrote(n)
                    guard archive_write_data(writer, buffer, n) == n else { throw service.libraryFailure(writer, reason: .io) }
                    remaining -= Int64(n)
                }
            } else {
                let directoryDescriptor = dup(descriptor)
                guard directoryDescriptor >= 0 else { throw service.io("source directory") }
                guard let directory = fdopendir(directoryDescriptor) else {
                    close(directoryDescriptor)
                    throw service.io("source directory")
                }
                defer { closedir(directory) }
                var children: [String] = []
                errno = 0
                while let record = readdir(directory) {
                    try service.cancelled()
                    let child = withUnsafePointer(to: &record.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                    }
                    if child != "." && child != ".." { children.append(child) }
                    guard children.count <= service.limits.entries else { throw ArchiveFailure(.limitExceeded) }
                    errno = 0
                }
                guard errno == 0 else { throw service.io("enumerate source") }
                for child in children.sorted() {
                    let fd = openat(descriptor, child, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                    guard fd >= 0 else {
                        if errno == ELOOP { throw ArchiveFailure(.unsupportedEntry) }
                        throw service.io("open source")
                    }
                    defer { close(fd) }
                    try append(fd, name: name + "/" + child, sourceURL: sourceURL.appendingPathComponent(child))
                }
            }
            guard archive_write_finish_entry(writer) == ARCHIVE_OK else { throw service.libraryFailure(writer, reason: .io) }
        }
    }

    private struct Entry {
        let handle: OpaquePointer
        let parts: [String]
        let isDirectory: Bool
        let isLink: Bool
        let size: Int64
        var path: String { parts.joined(separator: "/") }
    }

    /// The ZIP open for reading, its envelope checked; the caller closes the descriptor.
    private func openArchive(_ url: URL, allowingLinks: Bool = false) throws -> (descriptor: Int32, info: stat, expected: Int) {
        try cancelled()
        guard !LocalTransferRecovery.isProtected(url) else { throw ArchiveFailure(.unsupportedEntry) }
        guard url.isFileURL else { throw ArchiveFailure(.invalidSelection) }
        let input = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard input >= 0 else { throw io("open ZIP") }
        do {
            var info = stat()
            guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ArchiveFailure(.unsupportedEntry) }
            return (input, info, try validateEnvelope(input, length: info.st_size, allowingLinks: allowingLinks))
        } catch { close(input); throw error }
    }

    /// Reads the ZIP from the start, each entry checked; `body` reads or skips the entry's data.
    private func forEachEntry(of archive: (descriptor: Int32, info: stat, expected: Int), allowingLinks: Bool = false,
                              _ body: (_ reader: OpaquePointer, _ entry: Entry) throws -> Void) throws {
        // libarchive does not recognize a ZIP that is only its closing record: everything was deleted.
        if archive.expected == 0 { return }
        guard let reader = archive_read_new() else { throw ArchiveFailure(.io) }
        defer { archive_read_free(reader) }
        guard archive_read_support_format_zip_seekable(reader) == ARCHIVE_OK,
              archive_read_open_fd(reader, archive.descriptor, 65_536) == ARCHIVE_OK else {
            throw libraryFailure(reader, reason: .corruptArchive)
        }
        var count = 0, total: Int64 = 0
        var seen = Set<String>()
        while true {
            try cancelled()
            var entry: OpaquePointer?
            let result = archive_read_next_header(reader, &entry)
            if result == ARCHIVE_EOF { break }
            guard result == ARCHIVE_OK, let entry else { throw libraryFailure(reader, reason: .corruptArchive) }
            count += 1
            guard count <= limits.entries else { throw ArchiveFailure(.limitExceeded) }
            guard archive_entry_is_encrypted(entry) == 0 else { throw ArchiveFailure(.encryptedArchive) }
            let type = archive_entry_filetype(entry), isLink = type == UInt32(S_IFLNK)
            guard allowingLinks && isLink || archive_entry_symlink(entry) == nil, archive_entry_hardlink(entry) == nil else {
                throw ArchiveFailure(.unsupportedEntry)
            }
            guard let rawName = archive_entry_pathname_utf8(entry) ?? archive_entry_pathname(entry),
                  let name = String(validatingCString: rawName) else { throw ArchiveFailure(.unsafeEntry) }
            let parts = try checkedPath(name)
            let identity = parts.joined(separator: "/")
            guard seen.insert(identity).inserted else { throw ArchiveFailure(.unsafeEntry) }
            guard type == UInt32(S_IFREG) || type == UInt32(S_IFDIR) || allowingLinks && isLink else { throw ArchiveFailure(.unsupportedEntry) }
            let size = isLink ? 0 : archive_entry_size(entry)
            guard size >= 0, size <= limits.fileBytes, total <= limits.totalBytes - size else {
                throw ArchiveFailure(.limitExceeded)
            }
            total += size
            try body(reader, Entry(handle: entry, parts: parts, isDirectory: type == UInt32(S_IFDIR), isLink: isLink, size: size))
        }
        guard count == archive.expected, archive_read_has_encrypted_entries(reader) <= 0,
              archive_read_close(reader) == ARCHIVE_OK else { throw ArchiveFailure(.corruptArchive) }
    }

    private func extractSynchronously(_ archiveURL: URL, to destination: URL) throws -> URL {
        let input = try openArchive(archiveURL)
        defer { close(input.descriptor) }
        let staging = try stage(for: destination)
        defer { try? FileManager.default.removeItem(at: staging) }
        let contents = staging.appendingPathComponent("contents")
        guard mkdir(contents.path, 0o700) == 0 else { throw io("create extraction directory") }
        let quarantine = FileQuarantine(descriptor: input.descriptor)
        var bytes: Int64 = 0
        try forEachEntry(of: input) { reader, entry in
            let target = entry.parts.reduce(contents) { $0.appendingPathComponent($1) }
            do {
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                if entry.isDirectory {
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: 0o700])
                }
            } catch { throw ArchiveFailure(.unsafeEntry, detail: "Conflicting entry paths") }
            if !entry.isDirectory {
                try writeFile(entry, from: reader, to: target, total: &bytes, quarantine: quarantine)
            } else {
                guard entry.size == 0, archive_read_data_skip(reader) == ARCHIVE_OK else { throw ArchiveFailure(.corruptArchive) }
            }
        }
        // The folders too, also those the ZIP only implies: an application is a folder.
        if let quarantine {
            try quarantine.mark(contents)
            let folders = FileManager.default.enumerator(at: contents, includingPropertiesForKeys: [.isDirectoryKey])
            while let item = folders?.nextObject() as? URL {
                try cancelled()
                if try item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true { try quarantine.mark(item) }
            }
        }
        return try publish(contents, to: destination)
    }

    /// The contents of an entry, to a new file with the entry's permissions.
    private func writeFile(_ entry: Entry, from reader: OpaquePointer, to target: URL, total bytes: inout Int64, quarantine: FileQuarantine?) throws {
        let output = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard output >= 0 else { throw ArchiveFailure(.unsafeEntry, detail: "Duplicate or conflicting entry") }
        defer { close(output) }
        var fileBytes: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            try cancelled()
            let n = archive_read_data(reader, &buffer, buffer.count)
            guard n >= 0 else { throw libraryFailure(reader, reason: .corruptArchive) }
            if n == 0 { break }
            fileBytes += Int64(n); bytes += Int64(n)
            guard fileBytes <= entry.size, fileBytes <= limits.fileBytes, bytes <= limits.totalBytes else {
                throw ArchiveFailure(.limitExceeded)
            }
            try buffer.withUnsafeBytes { raw in
                var offset = 0
                while offset < n {
                    let written = write(output, raw.baseAddress!.advanced(by: offset), n - offset)
                    if written < 0 && errno == EINTR { continue }
                    guard written > 0 else { throw io("write extracted file") }
                    offset += written
                }
            }
        }
        guard fileBytes == entry.size else { throw ArchiveFailure(.corruptArchive) }
        // Before the permissions: a read-only file takes no mark.
        try quarantine?.mark(descriptor: output)
        let permissions = archive_entry_perm(entry.handle) & 0o777
        guard fchmod(output, permissions == 0 ? 0o600 : permissions) == 0 else { throw io("file permissions") }
    }

    /// Verify a complete, single-volume ZIP/ZIP64 central directory before any extraction.
    /// Inspect raw names here because ZIP readers may normalize backslashes or embedded NULs.
    private func validateEnvelope(_ fd: Int32, length: Int64, allowingLinks: Bool) throws -> Int {
        guard length >= 22 else { throw ArchiveFailure(.corruptArchive) }
        func readAt(_ offset: Int64, _ count: Int) throws -> [UInt8] {
            guard offset >= 0, offset <= length, count >= 0, Int64(count) <= length - offset else {
                throw ArchiveFailure(.corruptArchive)
            }
            var data = [UInt8](repeating: 0, count: count)
            var done = 0
            while done < count {
                try cancelled()
                let n = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress!.advanced(by: done), count - done, offset + Int64(done)) }
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw ArchiveFailure(.corruptArchive) }
                done += n
            }
            return data
        }
        func u16(_ b: [UInt8], _ n: Int) -> Int { Int(b[n]) | Int(b[n + 1]) << 8 }
        func u32(_ b: [UInt8], _ n: Int) -> Int64 { Int64(u16(b,n)) | Int64(u16(b,n + 2)) << 16 }
        func u64(_ b: [UInt8], _ n: Int) throws -> Int64 {
            guard n >= 0, n <= b.count - 8 else { throw ArchiveFailure(.corruptArchive) }
            let value = UInt64(u32(b, n)) | UInt64(u32(b, n + 4)) << 32
            guard value <= Int64.max else { throw ArchiveFailure(.limitExceeded) }
            return Int64(value)
        }
        let tailSize = Int(min(length, 65_557))
        let tail = try readAt(length - Int64(tailSize), tailSize)
        guard let end = stride(from: tail.count - 22, through: 0, by: -1).first(where: {
            u32(tail, $0) == 0x06054b50 && $0 + 22 + u16(tail, $0 + 20) == tail.count
        }) else { throw ArchiveFailure(.corruptArchive) }
        guard u16(tail, end + 4) == 0, u16(tail, end + 6) == 0,
              u16(tail, end + 8) == u16(tail, end + 10) else { throw ArchiveFailure(.unsupportedArchive) }
        var count = Int64(u16(tail, end + 10))
        var directorySize = u32(tail, end + 12), directoryOffset = u32(tail, end + 16)
        let endOffset = length - Int64(tailSize) + Int64(end)
        var directoryEnd = endOffset
        let locator = endOffset >= 20 ? try readAt(endOffset - 20, 20) : []
        if locator.count == 20 && u32(locator, 0) == 0x07064b50 {
            guard u32(locator, 4) == 0, u32(locator, 16) == 1 else { throw ArchiveFailure(.unsupportedArchive) }
            let recordOffset = try u64(locator, 8)
            let record = try readAt(recordOffset, 56)
            let recordSize = try u64(record, 4)
            guard u32(record, 0) == 0x06064b50, recordSize >= 44,
                  recordOffset <= endOffset - 32, recordSize == endOffset - 32 - recordOffset else {
                throw ArchiveFailure(.corruptArchive)
            }
            guard u32(record, 16) == 0, u32(record, 20) == 0,
                  try u64(record, 24) == u64(record, 32) else { throw ArchiveFailure(.unsupportedArchive) }
            count = try u64(record, 32)
            directorySize = try u64(record, 40)
            directoryOffset = try u64(record, 48)
            directoryEnd = recordOffset
        } else if count == 65_535 || directorySize == 0xffff_ffff || directoryOffset == 0xffff_ffff {
            throw ArchiveFailure(.corruptArchive)
        }
        guard count <= limits.entries else { throw ArchiveFailure(.limitExceeded) }
        guard directoryOffset <= directoryEnd, directorySize == directoryEnd - directoryOffset else {
            throw ArchiveFailure(.corruptArchive)
        }
        var offset = directoryOffset, total: Int64 = 0
        for _ in 0..<Int(count) {
            try cancelled()
            let header = try readAt(offset, 46)
            guard u32(header, 0) == 0x02014b50 else { throw ArchiveFailure(.corruptArchive) }
            guard u16(header, 8) & 0x41 == 0 else { throw ArchiveFailure(.encryptedArchive) }
            let declaredType = UInt32(u32(header, 38) >> 16) & UInt32(S_IFMT)
            guard declaredType == 0 || declaredType == UInt32(S_IFREG) || declaredType == UInt32(S_IFDIR)
                || allowingLinks && declaredType == UInt32(S_IFLNK) else {
                throw ArchiveFailure(.unsupportedEntry)
            }
            var size = u32(header, 24), compressed = u32(header, 20), localOffset = u32(header, 42)
            var disk = Int64(u16(header, 34))
            let nameLength = u16(header, 28), extraLength = u16(header, 30)
            let rawName = try readAt(offset + 46, nameLength)
            let extra = try readAt(offset + 46 + Int64(nameLength), extraLength)
            var extraPosition = 0, zip64: [UInt8]?
            while extraPosition < extra.count {
                guard extraPosition <= extra.count - 4 else { throw ArchiveFailure(.corruptArchive) }
                let identifier = u16(extra, extraPosition), size = u16(extra, extraPosition + 2)
                extraPosition += 4
                guard size <= extra.count - extraPosition else { throw ArchiveFailure(.corruptArchive) }
                if identifier == 1 {
                    guard zip64 == nil else { throw ArchiveFailure(.corruptArchive) }
                    zip64 = Array(extra[extraPosition..<(extraPosition + size)])
                }
                extraPosition += size
            }
            if size == 0xffff_ffff || compressed == 0xffff_ffff || localOffset == 0xffff_ffff || disk == 65_535 {
                guard let zip64 else { throw ArchiveFailure(.corruptArchive) }
                var cursor = 0
                if size == 0xffff_ffff { size = try u64(zip64, cursor); cursor += 8 }
                if compressed == 0xffff_ffff { compressed = try u64(zip64, cursor); cursor += 8 }
                if localOffset == 0xffff_ffff { localOffset = try u64(zip64, cursor); cursor += 8 }
                if disk == 65_535 {
                    guard cursor <= zip64.count - 4 else { throw ArchiveFailure(.corruptArchive) }
                    disk = u32(zip64, cursor)
                }
            }
            guard disk == 0 else { throw ArchiveFailure(.unsupportedArchive) }
            guard size <= limits.fileBytes, size <= limits.totalBytes - total else { throw ArchiveFailure(.limitExceeded) }
            total += size
            guard !rawName.contains(0), !rawName.contains(92), !rawName.contains(58), rawName.first != 47 else {
                throw ArchiveFailure(.unsafeEntry)
            }
            // Non-UTF8 legacy ZIP names are decoded by libarchive; ASCII separators are validated here.
            _ = try checkedPath(String(decoding: rawName, as: UTF8.self))
            let local = try readAt(localOffset, 30)
            let localHeaderSize = Int64(30 + nameLength + u16(local, 28))
            guard u32(local, 0) == 0x04034b50, u16(local, 6) == u16(header, 8),
                  u16(local, 8) == u16(header, 10), u16(local, 26) == nameLength,
                  try readAt(localOffset + 30, nameLength) == rawName,
                  localOffset <= directoryOffset, localHeaderSize <= directoryOffset - localOffset,
                  compressed <= directoryOffset - localOffset - localHeaderSize else { throw ArchiveFailure(.corruptArchive) }
            offset += Int64(46 + nameLength + extraLength + u16(header, 32))
            guard offset <= directoryEnd else { throw ArchiveFailure(.corruptArchive) }
        }
        guard offset == directoryEnd else { throw ArchiveFailure(.corruptArchive) }
        return Int(count)
    }
}
