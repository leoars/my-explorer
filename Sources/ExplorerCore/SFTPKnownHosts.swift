// SPDX-License-Identifier: Apache-2.0
import Foundation

/// The keys of the SFTP servers the person trusted, by "server:port": the key's type, its SHA256
/// fingerprint and when it was trusted. Kept in Application Support (in the container, in the
/// App Store version), written whole and atomically.
public final class SFTPKnownHosts: @unchecked Sendable {
    public enum Verdict: Equatable, Sendable {
        case trusted
        /// Never seen: the person is asked.
        case unknown
        /// Another key than the one trusted (another type counts too): the connection stops.
        case changed(expected: String)
    }
    public struct Entry: Codable, Equatable, Sendable {
        public let type: String
        public let fingerprint: String
        public let trusted: Date
    }

    /// A smoke run points it at a file of its own, before anything connects.
    nonisolated(unsafe) public static var shared = SFTPKnownHosts(file: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/MyExplorer/SFTPKnownHosts.json"))

    private let file: URL
    private let lock = NSLock()
    public init(file: URL) { self.file = file }

    public static func name(host: String, port: Int) -> String {
        // An IPv6 address keeps its brackets apart from the port.
        (host.contains(":") ? "[\(host.lowercased())]" : host.lowercased()) + ":\(port)"
    }

    public func check(host: String, port: Int, type: String, fingerprint: String) -> Verdict {
        guard let entry = lock.withLock({ read()[Self.name(host: host, port: port)] }) else { return .unknown }
        return entry.type == type && entry.fingerprint == fingerprint ? .trusted : .changed(expected: entry.fingerprint)
    }

    public func entry(host: String, port: Int) -> Entry? {
        lock.withLock { read()[Self.name(host: host, port: port)] }
    }

    public func trust(host: String, port: Int, type: String, fingerprint: String, now: Date = Date()) throws {
        try lock.withLock {
            var all = read()
            all[Self.name(host: host, port: port)] = Entry(type: type, fingerprint: fingerprint, trusted: now)
            try write(all)
        }
    }

    public func forget(host: String, port: Int) throws {
        try lock.withLock {
            var all = read()
            guard all.removeValue(forKey: Self.name(host: host, port: port)) != nil else { return }
            try write(all)
        }
    }

    /// Forgets every server (a test's own file, at its end).
    public func removeAll() throws {
        try lock.withLock {
            guard FileManager.default.fileExists(atPath: file.path) else { return }
            try FileManager.default.removeItem(at: file)
        }
    }

    private func read() -> [String: Entry] {
        guard let data = try? Data(contentsOf: file) else { return [:] }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([String: Entry].self, from: data)) ?? [:]
    }

    private func write(_ all: [String: Entry]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(all).write(to: file, options: .atomic)
    }
}

/// The paths of an SFTP connection as the app keeps them: a key relative to the connection's
/// start (no leading slash, folders ending in "/"), as for the clouds, so that a parent, a
/// favorite and an alias work the same way.
public enum SFTPPaths {
    /// The server's absolute path of `key`, under `root` (the start path, or the home folder).
    public static func absolute(key: String, root: String) throws -> String {
        var path = root.isEmpty ? "/" : root
        for name in key.split(separator: "/") { path = try RemotePath.join(path, String(name)) }
        return path
    }

    /// The key of an absolute path under `root`, or nil when it lies outside it.
    public static func key(absolute: String, root: String, isDirectory: Bool) -> String? {
        let base = root.split(separator: "/"), parts = absolute.split(separator: "/")
        guard parts.starts(with: base) else { return nil }
        let rest = parts.dropFirst(base.count).joined(separator: "/")
        return rest.isEmpty ? "" : rest + (isDirectory ? "/" : "")
    }
}
