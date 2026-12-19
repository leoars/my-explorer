// SPDX-License-Identifier: Apache-2.0
import Foundation

/// A place inside a ZIP of this Mac, browsed as a folder: the ZIP itself (`key` empty), a folder
/// ("docs/") or a file ("docs/a.txt") in it.
///
/// The address is the ZIP's path followed by the key, as in a folder, so names and parents read
/// naturally; the host says how many of its parts are the ZIP's, for nothing to be looked up.
public struct ArchiveLocation: Equatable, Sendable {
    public static let scheme = "myexplorer-zip"
    public let archive: URL
    public let key: String

    public init(archive: URL, key: String = "") { self.archive = archive.standardizedFileURL; self.key = key }

    public var url: URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = String(archive.path.split(separator: "/").count)
        components.path = archive.path + "/" + key
        return components.url!
    }

    public static func parse(_ url: URL) -> ArchiveLocation? {
        guard url.scheme == scheme, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil, url.port == nil,
              let count = url.host.flatMap({ Int($0) }), count > 0,
              let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path, path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        let parts = path.split(separator: "/")
        guard parts.count >= count, parts.allSatisfy({ $0 != "." && $0 != ".." }) else { return nil }
        let key = parts.dropFirst(count).joined(separator: "/")
        return ArchiveLocation(archive: URL(fileURLWithPath: "/" + parts.prefix(count).joined(separator: "/"), isDirectory: false),
                               key: key.isEmpty ? "" : key + (path.hasSuffix("/") ? "/" : ""))
    }

    /// Where a path of this Mac leads when it goes through a ZIP ("/a/b.zip", "/a/b.zip/docs"):
    /// the folder in it. Nil when no part of the path is a ZIP file.
    public static func resolve(_ url: URL) -> URL? {
        guard url.isFileURL else { return nil }
        let parts = url.standardizedFileURL.path.split(separator: "/").map(String.init)
        for index in parts.indices where isArchiveName(parts[index]) {
            let path = "/" + parts[...index].joined(separator: "/")
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            let key = parts[(index + 1)...].joined(separator: "/")
            return ArchiveLocation(archive: URL(fileURLWithPath: path, isDirectory: false), key: key.isEmpty ? "" : key + "/").url
        }
        return nil
    }

    public static func isArchiveName(_ name: String) -> Bool { (name as NSString).pathExtension.lowercased() == "zip" }

    var parent: URL {
        guard !key.isEmpty else { return archive.deletingLastPathComponent() }
        let parts = key.split(separator: "/").dropLast()
        return ArchiveLocation(archive: archive, key: parts.isEmpty ? "" : parts.joined(separator: "/") + "/").url
    }
}

extension URL {
    /// The file or folder of this Mac that holds the place: the ZIP for a place inside one.
    public var explorerLocalItem: URL? { isFileURL ? self : ArchiveLocation.parse(self)?.archive }

    /// The identity of the row that stands for the place in the folder above it: for the top of a
    /// ZIP, the file's own.
    public var explorerListedIdentity: String {
        guard let location = ArchiveLocation.parse(self), location.key.isEmpty else { return explorerIdentity }
        return location.archive.explorerIdentity
    }

    /// The place after `ancestor` (the place itself, a folder above it or the ZIP it is in) took
    /// another name.
    public func explorerRenaming(_ ancestor: URL, to name: String) -> URL {
        let index = (ArchiveLocation.parse(ancestor).map { $0.archive.path + "/" + $0.key } ?? ancestor.standardizedFileURL.path)
            .split(separator: "/").count - 1
        func renamed(_ path: String) -> String {
            var parts = path.split(separator: "/").map(String.init)
            if parts.indices.contains(index) { parts[index] = name }
            return parts.joined(separator: "/")
        }
        guard let location = ArchiveLocation.parse(self) else {
            return URL(fileURLWithPath: "/" + renamed(standardizedFileURL.path), isDirectory: true)
        }
        let count = location.archive.path.split(separator: "/").count
        let parts = renamed(location.archive.path + "/" + location.key).split(separator: "/")
        let key = parts.dropFirst(count).joined(separator: "/")
        return ArchiveLocation(archive: URL(fileURLWithPath: "/" + parts.prefix(count).joined(separator: "/")),
                               key: key.isEmpty ? "" : key + "/").url
    }
}

extension FileEntry {
    /// The place that opens in the list: the folder itself, or the inside of a ZIP. Nil for other
    /// files. A ZIP stays a file for every other command.
    public var browsingURL: URL? {
        if canNavigate { return url }
        guard url.isFileURL, !isDirectory, !isSymbolicLink, !isAlias, ArchiveLocation.isArchiveName(url.lastPathComponent) else { return nil }
        return ArchiveLocation(archive: url).url
    }
}
