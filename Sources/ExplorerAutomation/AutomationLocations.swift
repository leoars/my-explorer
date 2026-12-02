// SPDX-License-Identifier: Apache-2.0
import Foundation
import Darwin
import Security

/// Where the automation broker listens and where client files live (docs/APP-STORE.md, delivery A).
///
/// With the app group (`<TEAMID>.io.github.leoars.myexplorer`) both versions share one folder that
/// the bundled helper can reach, sandboxed or not: the socket is `<group>/Automation/<variant>.sock`
/// and each client's files are in `<group>/Automation/clients/<id>/`. Without the group (an ad hoc
/// or debug build) the direct version keeps `/tmp/myexplorer-<uid>` and its private folder, so no
/// system prompt about another app's data can appear. A sandboxed process without the group has
/// no place the helper can reach: `resolve` answers nil and automation is unavailable.
public struct AutomationLocations: Sendable, Equatable {
    public static let groupSuffix = ".io.github.leoars.myexplorer"
    /// The socket of the broker.
    public let socket: URL
    /// The folder that holds `clients/<id>/` (token, `client.json`, `mcp.json`).
    public let clients: URL
    /// The private folder of `state.json`; never read by the helper.
    public let state: URL
    /// True when the files are in the app group.
    public let shared: Bool

    public init(socket: URL, clients: URL, state: URL, shared: Bool) {
        self.socket = socket; self.clients = clients; self.state = state; self.shared = shared
    }

    public static func resolve(groupContainer: URL?, sandboxed: Bool, privateDirectory: URL, uid: uid_t = getuid()) -> Self? {
        if let group = groupContainer {
            let automation = group.appendingPathComponent("Automation", isDirectory: true)
            return Self(socket: automation.appendingPathComponent(sandboxed ? "store.sock" : "direct.sock"),
                        clients: automation.appendingPathComponent("clients", isDirectory: true), state: privateDirectory, shared: true)
        }
        guard !sandboxed else { return nil }
        return Self(socket: URL(fileURLWithPath: "/tmp/myexplorer-\(uid)/automation.sock"),
                    clients: privateDirectory.appendingPathComponent("clients", isDirectory: true), state: privateDirectory, shared: false)
    }

    /// The locations of this process: the group comes from its own signature, never from settings.
    public static func current(privateDirectory: URL) -> Self? {
        let sandboxed = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
        let container = signedGroup().flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }
        return resolve(groupContainer: container, sandboxed: sandboxed, privateDirectory: privateDirectory)
    }

    /// The app group in this process's entitlements, if it is the app's own.
    public static func signedGroup() -> String? {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil),
              let groups = value as? [String] else { return nil }
        return groups.first { $0.hasSuffix(groupSuffix) && $0.count > groupSuffix.count }
    }

    /// Points an existing `client.json` at a new socket, in place, so the `mcp.json` an assistant
    /// already uses keeps working. Refuses links, files of another user and a different client.
    public static func migrateClient(config: URL, socketPath: String, clientID: String) throws -> Bool {
        var info = stat()
        guard lstat(config.path, &info) == 0 else { return false }
        // Opened without following a link and checked on the open file, as the CLI reads it.
        let fd = Darwin.open(config.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw AutomationError.forbidden }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_size > 0, info.st_size <= 16_384 else { throw AutomationError.forbidden }
        guard let data = try handle.readToEnd() else { throw AutomationError.io }
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["clientID"] as? String == clientID else { throw AutomationError.forbidden }
        guard object["socketPath"] as? String != socketPath else { return false }
        object["socketPath"] = socketPath
        let updated = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        let temporary = config.deletingLastPathComponent().appendingPathComponent(".client.json.\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path, contents: updated, attributes: [.posixPermissions: 0o600]) else { throw AutomationError.io }
        guard rename(temporary.path, config.path) == 0 else { unlink(temporary.path); throw AutomationError.io }
        return true
    }
}

/// `sockaddr_un` holds 104 bytes. A longer path (a long account name puts the group folder near
/// the limit) is bound or connected relative to its folder: the process changes to the folder,
/// calls with the last name, and changes back, under one process-wide lock.
public enum UnixSocketAddress {
    private static let lock = NSLock()
    public static let capacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)

    /// Calls `body` with an address for `path` (absolute when it fits, else relative to its folder).
    /// Returns -1 with `errno` set (`ENAMETOOLONG` when even the last name does not fit).
    public static func with(path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        if path.utf8.count < capacity, !path.utf8.contains(0) { return call(path, body) }
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent, folder = url.deletingLastPathComponent().path
        guard path.hasPrefix("/"), !name.isEmpty, name != "/", name.utf8.count < capacity, !path.utf8.contains(0) else { errno = ENAMETOOLONG; return -1 }
        return lock.withLock {
            let target = Darwin.open(folder, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard target >= 0 else { return -1 }
            defer { Darwin.close(target) }
            let saved = Darwin.open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            var savedPath: String?
            if saved < 0 {
                // A sandboxed process may not open its working folder; remember its path instead.
                var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                guard getcwd(&buffer, buffer.count) != nil else { return -1 }
                savedPath = String(cString: buffer)
            }
            defer { if saved >= 0 { Darwin.close(saved) } }
            guard fchdir(target) == 0 else { return -1 }
            let result = call(name, body), failure = errno
            let restored = saved >= 0 ? fchdir(saved) : chdir(savedPath ?? "/")
            if restored != 0 { NSLog("My Explorer could not return to its working folder after a socket call") }
            errno = failure
            return result
        }
    }

    private static func call(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8) + [0]
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
}
