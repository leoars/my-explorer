// SPDX-License-Identifier: Apache-2.0
import Darwin
import Foundation

/// The mark macOS puts on what came from the Internet. What comes out of a marked ZIP gets the mark
/// too, as with Archive Utility, so that Gatekeeper checks it before it runs.
public struct FileQuarantine: Sendable {
    private static let name = "com.apple.quarantine"
    private let value: Data

    init?(descriptor: Int32) {
        guard let value = Self.read({ fgetxattr(descriptor, Self.name, $0, $1, 0, 0) }) else { return nil }
        self.value = value
    }
    init?(file: URL) {
        guard let value = Self.read({ getxattr(file.path, Self.name, $0, $1, 0, XATTR_NOFOLLOW) }) else { return nil }
        self.value = value
    }
    private static func read(_ get: (UnsafeMutableRawPointer?, Int) -> Int) -> Data? {
        let size = get(nil, 0)
        guard size > 0 else { return nil }
        var data = Data(count: size)
        let count = data.withUnsafeMutableBytes { get($0.baseAddress, size) }
        return count > 0 ? data.prefix(count) : nil
    }

    func mark(_ item: URL) throws {
        try mark(set: { setxattr(item.path, Self.name, $0, $1, 0, XATTR_NOFOLLOW) },
                 size: { getxattr(item.path, Self.name, nil, 0, 0, XATTR_NOFOLLOW) })
    }
    func mark(descriptor: Int32) throws {
        try mark(set: { fsetxattr(descriptor, Self.name, $0, $1, 0, 0) }, size: { fgetxattr(descriptor, Self.name, nil, 0, 0, 0) })
    }
    /// In the sandbox the system may refuse, having put its own mark there; some disks take none.
    private func mark(set: (UnsafeRawPointer?, Int) -> Int32, size: () -> Int) throws {
        guard value.withUnsafeBytes({ set($0.baseAddress, $0.count) }) != 0 else { return }
        let code = errno
        guard code != ENOTSUP, size() <= 0 else { return }
        throw ArchiveFailure(.io, detail: "quarantine: \(String(cString: strerror(code)))")
    }
}
