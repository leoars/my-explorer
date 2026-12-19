// SPDX-License-Identifier: Apache-2.0
import Foundation

/// An item of a remote file system, as a listing gives it.
public struct RemoteItem: Equatable, Sendable {
    public let name: String
    public let isDirectory: Bool
    public let isSymbolicLink: Bool
    public let size: Int64?
    public let modified: Date?
    /// The permission bits (0o755 and the like), when the server tells them.
    public let permissions: UInt32?
    public init(name: String, isDirectory: Bool, isSymbolicLink: Bool = false, size: Int64? = nil, modified: Date? = nil,
                permissions: UInt32? = nil) {
        self.name = name; self.isDirectory = isDirectory; self.isSymbolicLink = isSymbolicLink; self.size = size; self.modified = modified
        self.permissions = permissions.map { $0 & 0o7777 }
    }
    /// "rwxr-xr-x", as ls writes the permission bits.
    public var permissionText: String? {
        permissions.map { bits in
            String([0o400, 0o200, 0o100, 0o40, 0o20, 0o10, 0o4, 0o2, 0o1].enumerated().map { index, bit in
                bits & UInt32(bit) == 0 ? "-" : Array("rwx")[index % 3]
            })
        }
    }
}

/// What a remote file system can do; the app asks for the capability, not for the provider.
public struct RemoteCapabilities: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let list = RemoteCapabilities(rawValue: 1 << 0)
    public static let download = RemoteCapabilities(rawValue: 1 << 1)
    public static let upload = RemoteCapabilities(rawValue: 1 << 2)
    public static let makeFolder = RemoteCapabilities(rawValue: 1 << 3)
    /// Rename or move within the same server.
    public static let rename = RemoteCapabilities(rawValue: 1 << 4)
    /// Deleting is final: there is no Trash on the server.
    public static let delete = RemoteCapabilities(rawValue: 1 << 5)
    public static let all: RemoteCapabilities = [.list, .download, .upload, .makeFolder, .rename, .delete]
}

/// Progress of a transfer, in bytes.
public typealias RemoteProgress = @Sendable (_ done: Int64, _ total: Int64) -> Void

/// A file system on another machine, addressed by absolute paths of that machine ("/home/a/b").
public protocol RemoteFileSystem: Sendable {
    var capabilities: RemoteCapabilities { get }
    /// Where a relative path starts: the home folder of the account.
    func home() async throws -> String
    func list(_ path: String) async throws -> [RemoteItem]
    func item(at path: String) async throws -> RemoteItem
    /// The item, or nil when nothing is there (any other failure is thrown). Links are not followed.
    func itemIfPresent(at path: String) async throws -> RemoteItem?
    /// Sets the modification date; a server that refuses it is not an error worth stopping for.
    func setModified(_ path: String, _ date: Date) async throws
    /// Downloads to `destination`, a new local file; a transfer stopped midway leaves nothing.
    func download(_ path: String, to destination: URL, progress: RemoteProgress?) async throws
    /// Uploads under a temporary name next to `path`, then renames it into place; an existing
    /// `path` is replaced only with `replacing`.
    func upload(_ source: URL, to path: String, replacing: Bool, progress: RemoteProgress?) async throws
    func makeFolder(_ path: String) async throws
    func rename(_ path: String, to destination: String, replacing: Bool) async throws
    /// A folder goes with everything inside it only with `recursive`.
    func delete(_ path: String, recursive: Bool) async throws
    /// Ends the connection; later calls fail.
    func close() async
    /// A ZIP of this Mac: its links are left out of copies, and names differing only in case are one.
    var isArchive: Bool { get }
    /// The mark of a ZIP that came from the Internet, for the folders made from it (its files get it
    /// in `download`).
    var quarantine: FileQuarantine? { get }
    /// The files about to be downloaded, for a file system that reads them better together.
    func prepareDownloads(_ paths: [String]) async throws
    /// The end of an operation: a file system that only planned its changes (a ZIP) makes them now.
    func commit(progress: RemoteProgress?) async throws
}

extension RemoteFileSystem {
    public var isArchive: Bool { false }
    public var quarantine: FileQuarantine? { nil }
    public func prepareDownloads(_ paths: [String]) async throws {}
    public func commit(progress: RemoteProgress?) async throws {}
}

public enum RemotePath {
    /// `path` joined with `name`, never leaving with ".." or a "/" in the name.
    public static func join(_ path: String, _ name: String) throws -> String {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        return path.hasSuffix("/") ? path + name : path + "/" + name
    }
    public static func parent(_ path: String) -> String {
        let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        guard let cut = trimmed.lastIndex(of: "/") else { return "." }
        return cut == trimmed.startIndex ? "/" : String(trimmed[..<cut])
    }
    public static func name(_ path: String) -> String {
        let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        return trimmed.split(separator: "/").last.map(String.init) ?? trimmed
    }
}
