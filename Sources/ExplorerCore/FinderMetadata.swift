// SPDX-License-Identifier: Apache-2.0
import Foundation

/// What the Finder keeps beside a file's name: the Locked checkbox (the user immutable flag) and
/// the Spotlight comment (an extended attribute that Spotlight indexes). Neither follows links.
public enum FinderMetadata {
    public struct Failure: Error, Sendable, Equatable {
        public enum Reason: Sendable { case notLocal, systemLocked, io }
        public let reason: Reason
        public init(_ reason: Reason) { self.reason = reason }
    }

    static let commentAttribute = "com.apple.metadata:kMDItemFinderComment"

    /// Locked as the Finder shows it (by the person, or by the system, which only the system undoes).
    public static func isLocked(_ url: URL) -> Bool {
        var info = stat()
        guard url.isFileURL, lstat(url.path, &info) == 0 else { return false }
        return info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) != 0
    }

    /// Locked by the person and nothing else in the way: their own item, with the user lock and not
    /// the system's. This alone the Trash can take after asking, as the Finder does; anything else
    /// (another owner, a system lock) stays for the administrator's password.
    public static func isLockedOnlyByPerson(_ url: URL) -> Bool {
        var info = stat()
        guard url.isFileURL, lstat(url.path, &info) == 0, info.st_uid == getuid() else { return false }
        return info.st_flags & UInt32(UF_IMMUTABLE) != 0 && info.st_flags & UInt32(SF_IMMUTABLE | SF_APPEND | UF_APPEND) == 0
    }

    /// Locked by the system (SF_IMMUTABLE): shown, never changed here.
    public static func isSystemLocked(_ url: URL) -> Bool {
        var info = stat()
        guard url.isFileURL, lstat(url.path, &info) == 0 else { return false }
        return info.st_flags & UInt32(SF_IMMUTABLE) != 0
    }

    /// Sets or clears the person's lock, keeping every other flag.
    public static func setLocked(_ locked: Bool, _ url: URL) throws {
        guard url.isFileURL else { throw Failure(.notLocal) }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw Failure(.io) }
        if info.st_flags & UInt32(SF_IMMUTABLE) != 0 { throw Failure(.systemLocked) }
        let flags = locked ? info.st_flags | UInt32(UF_IMMUTABLE) : info.st_flags & ~UInt32(UF_IMMUTABLE)
        guard flags != info.st_flags else { return }
        guard lchflags(url.path, flags) == 0 else { throw Failure(.io) }
    }

    /// The Spotlight comment, or "" when there is none (or it cannot be read).
    public static func comment(_ url: URL) -> String {
        guard url.isFileURL else { return "" }
        let size = getxattr(url.path, commentAttribute, nil, 0, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return "" }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(url.path, commentAttribute, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }
        guard read == size else { return "" }
        if let text = try? PropertyListSerialization.propertyList(from: data, format: nil) as? String { return text }
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Writes the comment as the Finder does (a binary property list with one string); an empty
    /// comment removes the attribute.
    public static func setComment(_ text: String, _ url: URL) throws {
        guard url.isFileURL else { throw Failure(.notLocal) }
        if text.isEmpty {
            guard removexattr(url.path, commentAttribute, XATTR_NOFOLLOW) == 0 || errno == ENOATTR else { throw Failure(.io) }
            return
        }
        guard let data = try? PropertyListSerialization.data(fromPropertyList: text, format: .binary, options: 0) else { throw Failure(.io) }
        let result = data.withUnsafeBytes { setxattr(url.path, commentAttribute, $0.baseAddress, data.count, 0, XATTR_NOFOLLOW) }
        guard result == 0 else { throw Failure(.io) }
    }

    /// What Properties saves: the lock and the comment, each only when given, and only if the item
    /// is still the one read (same inode and volume). A locked item takes no comment, so a comment
    /// on one unlocks it, writes, and locks it again as asked.
    public static func apply(_ url: URL, locked: Bool?, comment: String?, inode: UInt64, device: Int32) throws {
        var info = stat()
        guard url.isFileURL, lstat(url.path, &info) == 0, info.st_ino == inode, info.st_dev == device else { throw Failure(.io) }
        let lockedNow = isLocked(url)
        guard let comment else { if let locked { try setLocked(locked, url) }; return }
        if lockedNow { try setLocked(false, url) }
        do { try setComment(comment, url) }
        catch { if lockedNow { try? setLocked(true, url) }; throw error }
        try setLocked(locked ?? lockedNow, url)
    }
}
