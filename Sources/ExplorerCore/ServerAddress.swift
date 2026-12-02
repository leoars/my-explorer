// SPDX-License-Identifier: Apache-2.0
import Foundation

/// An address for Go › Connect to Server: what the system mounts (SMB, NFS, WebDAV, FTP), and
/// what it does not with the reason. Server history never contains identities, passwords,
/// queries or fragments.
public struct ServerAddress: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case smb, nfs, webdav, webdavSecure, ftp
        /// FTP is mounted read-only and without encryption.
        public var isReadOnlyUnencrypted: Bool { self == .ftp }
    }
    public enum Unsupported: Equatable, Sendable {
        /// macOS no longer has an AFP client.
        case afp
    }
    public enum Result: Equatable, Sendable {
        case accepted(ServerAddress)
        /// Not mounted by the system: the app connects itself, after the person fills in the rest.
        case sftp(SFTPAddress)
        case unsupported(Unsupported)
        case invalid
    }

    public let url: URL
    public let kind: Kind

    public static func parse(_ text: String) -> ServerAddress? {
        if case .accepted(let address) = check(text) { return address }
        return nil
    }

    public static func check(_ text: String) -> Result {
        guard let parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parts.scheme?.lowercased() else { return .invalid }
        let kind: Kind
        switch scheme {
        case "smb", "cifs": kind = .smb
        case "nfs": kind = .nfs
        case "http": kind = .webdav
        case "https": kind = .webdavSecure
        case "ftp": kind = .ftp
        case "afp": return .unsupported(.afp)
        case "sftp", "ssh": return SFTPAddress.parse(parts).map(Result.sftp) ?? .invalid
        default: return .invalid
        }
        guard let host = parts.host, !host.isEmpty, !host.contains(where: { $0.isWhitespace || $0.isNewline }),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true else { return .invalid }
        let pieces = parts.percentEncodedPath.split(separator: "/")
        // An SMB address names a share at most; the others may go deeper (an NFS export, a
        // WebDAV folder, an FTP directory).
        guard kind != .smb || pieces.count <= 1, pieces.allSatisfy({
            guard let name = String($0).removingPercentEncoding else { return false }
            return !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
        }) else { return .invalid }
        var normalized = parts
        normalized.scheme = kind == .smb ? "smb" : scheme
        normalized.host = host.lowercased()
        normalized.percentEncodedPath = pieces.isEmpty ? "" : "/" + pieces.joined(separator: "/")
        guard let url = normalized.url else { return .invalid }
        return .accepted(ServerAddress(url: url, kind: kind))
    }
}

/// "sftp://name@server:port/path": the name and the path may be left out; a password in the
/// address is refused, since it would be kept as text.
public struct SFTPAddress: Equatable, Sendable {
    public init(host: String, port: Int, username: String?, path: String) {
        self.host = host; self.port = port; self.username = username; self.path = path
    }
    public let host: String
    public let port: Int
    public let username: String?
    /// An absolute path, or empty for the account's home.
    public let path: String

    static func parse(_ parts: URLComponents) -> SFTPAddress? {
        guard let host = parts.host, !host.isEmpty, !host.contains(where: { $0.isWhitespace || $0.isNewline }),
              parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        let user = parts.user // already decoded
        if let user, user.isEmpty || user.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "\0" }) { return nil }
        // URLComponents.path is already decoded.
        let path = parts.path
        guard !path.contains("\0") else { return nil }
        let pieces = path.split(separator: "/")
        guard pieces.allSatisfy({ $0 != "." && $0 != ".." }) else { return nil }
        return SFTPAddress(host: host.lowercased(), port: parts.port ?? 22, username: user,
                           path: pieces.isEmpty ? "" : "/" + pieces.joined(separator: "/"))
    }
}

/// The address of an SMB share; kept for what reads only SMB.
public enum SMBAddress {
    public static func parse(_ text: String) -> URL? {
        guard let address = ServerAddress.parse(text), address.kind == .smb else { return nil }
        return address.url
    }
}
