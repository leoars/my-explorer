// SPDX-License-Identifier: Apache-2.0
import Foundation
import ImageIO
import Darwin
import ExplorerCore

struct PreviewThumbnail: @unchecked Sendable {
    let image: CGImage
}

/// A Markdown file read and parsed off the main thread, with its text for the source view.
struct MarkdownPayload: Sendable {
    let source: String
    let document: MarkdownDocument
}

/// A file of code, JSON or HTML read off the main thread.
struct TextPayload: Sendable {
    let kind: TextPreviewKind
    let source: String
    /// A JSON file laid out again; nil when it is shown as written.
    let formatted: String?
    /// The line where a JSON file stops being JSON.
    let invalidLine: Int?
    /// The file is a binary property list, shown as the XML it was written out as.
    var converted = false
    /// What a property list is colored as: XML, JSON, or nothing for the old text format.
    var language: String?
}

/// A file shown as a table: the records of a CSV file, with its text, or what an archive holds.
enum TablePayload: Sendable {
    case delimited(DelimitedTable, source: String)
    case archive(ArchiveListing)
}

enum PreviewPreparation: Sendable {
    case image(PreviewThumbnail), quickLook(URL), markdown(URL, MarkdownPayload), text(URL, TextPayload), table(URL, TablePayload), needsDownload, unavailable
}

/// One image decoder and a bounded LRU cache shared by rebuilt preview panes.
/// No file contents are read before the local-availability check.
actor PreviewImageLoader {
    static let shared = PreviewImageLoader()
    private struct Key: Hashable {
        let url: URL
        let edge: Int
        let size: Int64
        let device: Int32
        let inode: UInt64
        let modified: Int64
        let modifiedNanos: Int64
        let changed: Int64
        let changedNanos: Int64
    }
    private struct Cached {
        let key: Key
        let thumbnail: PreviewThumbnail
        let cost: Int
    }
    private var cache: [Cached] = []
    private var cacheCost = 0
    var cachedByteCount: Int { cacheCost }
    var cachedItemCount: Int { cache.count }
    private let fileAccess: @Sendable (URL, Bool) -> MediaFileAvailability

    init(fileAccess: @escaping @Sendable (URL, Bool) -> MediaFileAvailability = { MediaFileAccess.availability(of: $0, isAlias: $1) }) {
        self.fileAccess = fileAccess
    }
    private let maximumCost = 32 * 1024 * 1024

    /// Protected folders are being locked: nothing decoded from them stays in memory.
    func removeAll() { cache.removeAll(); cacheCost = 0 }
    private(set) var decodeCount = 0

    /// A Markdown file that `prepare` passed to Quick Look is read and parsed here instead, outside
    /// the actor, so a slow volume or a large file does not hold up the images of other panes.
    /// Too large, unreadable or not UTF-8: it stays with Quick Look, as before.
    nonisolated static func markdown(_ prepared: PreviewPreparation, entry: FileEntry) -> PreviewPreparation {
        guard case .quickLook(let url) = prepared, MarkdownFile.isMarkdown(url) || MarkdownFile.isMarkdown(entry.url) else { return prepared }
        guard case .text(let text) = MarkdownFile.load(url) else { return prepared }
        guard !Task.isCancelled else { return .unavailable }
        return .markdown(url, MarkdownPayload(source: text, document: MarkdownDocument.parse(text)))
    }

    /// Code, JSON and HTML that `prepare` passed to Quick Look are read here instead, as Markdown
    /// is. Too large, unreadable, not UTF-8 or with a NUL in it: it stays with Quick Look. A `.ts`
    /// file that is video (an MPEG transport stream) is left to the player.
    nonisolated static func text(_ prepared: PreviewPreparation, entry: FileEntry) -> PreviewPreparation {
        guard case .quickLook(let url) = prepared, let kind = TextPreviewFile.kind(of: url) ?? TextPreviewFile.kind(of: entry.url) else { return prepared }
        if TextPreviewFile.mayBeTransportStream(url), TextPreviewFile.isTransportStream(url) { return prepared }
        if kind == .propertyList {
            // Often binary: read as bytes and written out as XML.
            guard case .success(let data) = MarkdownFile.loadData(url), let list = PropertyListText.xml(from: data) else { return prepared }
            guard !Task.isCancelled else { return .unavailable }
            return .text(url, TextPayload(kind: kind, source: list.text, formatted: nil, invalidLine: nil, converted: list.converted, language: list.language))
        }
        guard case .text(let text) = MarkdownFile.load(url), !text.utf8.contains(0) else { return prepared }
        guard !Task.isCancelled else { return .unavailable }
        var formatted: String?, invalidLine: Int?
        if case .json(let lines) = kind {
            switch JSONFormatter.format(text, lines: lines) {
            case .formatted(let result): formatted = result
            // JSON with comments, as editors write their settings: shown as written, without
            // calling it invalid.
            case .invalid(let line): invalidLine = !lines && JSONFormatter.isJSONWithComments(text) ? nil : line
            case .tooLarge: break
            }
        }
        guard !Task.isCancelled else { return .unavailable }
        return .text(url, TextPayload(kind: kind, source: text, formatted: formatted, invalidLine: invalidLine))
    }

    /// A CSV or TSV file becomes a table, and an archive the list of what it holds, read from its
    /// headers. What cannot be read that way stays with Quick Look.
    nonisolated static func table(_ prepared: PreviewPreparation, entry: FileEntry) -> PreviewPreparation {
        guard case .quickLook(let url) = prepared else { return prepared }
        if DelimitedText.isDelimited(url) || DelimitedText.isDelimited(entry.url) {
            guard case .text(let text) = MarkdownFile.load(url), !text.utf8.contains(0),
                  let table = DelimitedText.parse(text, delimiter: DelimitedText.delimiter(for: url) ?? DelimitedText.delimiter(for: entry.url)) else { return prepared }
            return Task.isCancelled ? .unavailable : .table(url, .delimited(table, source: text))
        }
        if ArchiveListingReader.isArchive(url) || ArchiveListingReader.isArchive(entry.url) {
            guard let listing = ArchiveListingReader.read(url) else { return Task.isCancelled ? .unavailable : prepared }
            return .table(url, .archive(listing))
        }
        return prepared
    }

    /// A Jupyter notebook is shown as the Markdown its cells make, with the file's own text as
    /// its source. `imageNote` stands for an output that is a picture.
    nonisolated static func notebook(_ prepared: PreviewPreparation, entry: FileEntry, imageNote: String) -> PreviewPreparation {
        guard case .quickLook(let url) = prepared, NotebookDocument.isNotebook(url) || NotebookDocument.isNotebook(entry.url) else { return prepared }
        guard case .text(let text) = MarkdownFile.load(url), let document = NotebookDocument.document(from: text, imageNote: imageNote) else {
            return Task.isCancelled ? .unavailable : prepared
        }
        return .markdown(url, MarkdownPayload(source: text, document: document))
    }

    func prepare(_ entry: FileEntry, image: Bool, maximumEdge: Int) -> PreviewPreparation {
        guard !Task.isCancelled else { return .unavailable }
        let url: URL
        switch fileAccess(entry.url, entry.isAlias) {
        case .available(let resolvedURL): url = resolvedURL
        case .needsDownload: return .needsDownload
        case .unavailable: return .unavailable
        }
        guard !Task.isCancelled else { return .unavailable }
        guard image else { return .quickLook(url) }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return .unavailable }
        let edge = min(1600, max(320, maximumEdge))
        let key = Key(url: url, edge: edge, size: info.st_size, device: info.st_dev, inode: info.st_ino,
                      modified: Int64(info.st_mtimespec.tv_sec), modifiedNanos: Int64(info.st_mtimespec.tv_nsec),
                      changed: Int64(info.st_ctimespec.tv_sec), changedNanos: Int64(info.st_ctimespec.tv_nsec))
        if let index = cache.firstIndex(where: { $0.key == key }) {
            let hit = cache.remove(at: index)
            cache.append(hit)
            return .image(hit.thumbnail)
        }
        return autoreleasepool {
            // An SVG is a picture this decoder does not read and Quick Look does. Any other file
            // it cannot read is a damaged picture: there is no preview of it.
            let vector = ["svg", "svgz"].contains(url.pathExtension.lowercased()) || ["svg", "svgz"].contains(entry.url.pathExtension.lowercased())
            let unreadable: PreviewPreparation = vector ? .quickLook(url) : .unavailable
            guard !Task.isCancelled else { return .unavailable }
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return unreadable }
            guard !Task.isCancelled else { return .unavailable }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: edge,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceShouldAllowFloat: false
            ]
            decodeCount += 1
            guard let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return Task.isCancelled ? .unavailable : unreadable
            }
            guard !Task.isCancelled else { return .unavailable }
            let thumbnail = PreviewThumbnail(image: decoded)
            let cost = decoded.bytesPerRow * decoded.height
            if cost <= maximumCost {
                while cacheCost + cost > maximumCost || cache.count >= 32 {
                    cacheCost -= cache.removeFirst().cost
                }
                cache.append(Cached(key: key, thumbnail: thumbnail, cost: cost))
                cacheCost += cost
            }
            return .image(thumbnail)
        }
    }
}
