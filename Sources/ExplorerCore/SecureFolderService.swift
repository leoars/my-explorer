// SPDX-License-Identifier: Apache-2.0
import Darwin
import CryptoKit
import Foundation

/// The actor serializes mounting, locking and password changes across the app's windows.
public actor SecureFolderService {
    /// Why a folder cannot become a protected folder because of where it is, or nil: checked
    /// before the passwords are asked for.
    public nonisolated static func locationProblem(_ url: URL) -> SecureFolderDiskError? {
        do { try SecureFolderDisk.checkLocation(url); return nil }
        catch let error as SecureFolderDiskError { return error }
        catch { return .unsupportedLocation }
    }

    public static let shared = SecureFolderService(directory: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/MyExplorer/SecureFolders", isDirectory: true))

    private struct MasterSettings: Codable {
        let credential: SecureFolderMasterCredential
        let enabled: Bool
        /// The public name of the recovery key; absent in settings written before it.
        var keyID: String?
    }

    /// A protected folder the app knows of, with no secret: where it was, a bookmark to find it if
    /// moved, and the master key it was last bound to (by its public name).
    struct RegistryEntry: Codable, Equatable {
        let id: UUID
        var path: String
        var bookmark: Data?
        var masterKeyID: String?
    }

    /// Whether the master password opens a folder.
    public enum MasterBinding: Sendable, Equatable {
        case current
        /// Bound to the master kept from before a new one was made.
        case previousMaster
        /// Not known to be bound to either (found by a search, or never checked).
        case unknown
        /// Not where it was, nor found by its bookmark.
        case missing
    }
    public struct KnownFolder: Sendable, Equatable {
        public let id: UUID
        public let url: URL
        public let binding: MasterBinding
    }

    private let directory: URL
    private let files = FileManager.default
    private struct MountedFolder {
        let url: URL
        let folderID: UUID
        let imageDevice: dev_t
        let imageInode: ino_t
        let lease: MountLease
    }

    // Keep the lock outside the mountpoint: attachment hides the underlying directory.
    // Closing this descriptor on process exit makes an orphan eligible for recovery.
    private final class MountLease {
        let file: URL
        let descriptor: Int32

        init?(mount: URL) throws {
            file = mount.appendingPathExtension("lease")
            let fd = open(file.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            if flock(fd, LOCK_EX | LOCK_NB) != 0 {
                let failure = errno
                close(fd)
                if failure == EWOULDBLOCK { return nil }
                throw POSIXError(.init(rawValue: failure) ?? .EIO)
            }
            descriptor = fd
        }

        deinit { close(descriptor) }
    }

    private var mounts: [URL: MountedFolder] = [:]

    package init(directory: URL) { self.directory = directory }

    private var settingsURL: URL { directory.appendingPathComponent("master.json") }
    private var previousURL: URL { directory.appendingPathComponent("master.previous.json") }
    private var registryURL: URL { directory.appendingPathComponent("vaults.json") }
    /// A master kept after a new one was made, until every known folder is bound to the new one.
    public var hasPreviousMaster: Bool { files.fileExists(atPath: previousURL.path) }
    public var hasStoredMasterPassword: Bool { files.fileExists(atPath: settingsURL.path) }
    public var hasMasterPassword: Bool { (try? settings().enabled) == true }

    public nonisolated static func isVault(_ url: URL) -> Bool {
        url.isFileURL && url.pathExtension.lowercased() == "myexplorervault"
    }

    public nonisolated static func isSessionURL(_ url: URL) -> Bool {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MyExplorer/SecureFolders/Mounts", isDirectory: true)
            .standardizedFileURL.path
        let path = url.standardizedFileURL.path
        return url.isFileURL && (path == root || path.hasPrefix(root + "/"))
    }

    private func settings() throws -> MasterSettings {
        try JSONDecoder().decode(MasterSettings.self, from: Data(contentsOf: settingsURL))
    }

    private func recoveryKey(_ password: String) throws -> SymmetricKey {
        let current = try settings()
        guard current.enabled else { throw CocoaError(.userCancelled) }
        let key = try current.credential.recoveryKey(password: password)
        // Settings written before the key had a public name get it now.
        if current.keyID == nil {
            var named = current; named.keyID = SecureFolderMasterCredential.keyID(key)
            try? write(named, to: settingsURL)
        }
        return key
    }

    private func write(_ settings: MasterSettings, to url: URL) throws {
        try JSONEncoder().encode(settings).write(to: url, options: .atomic)
    }

    private func withMasterLock<T>(_ body: () throws -> T) throws -> T {
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let descriptor = open(directory.appendingPathComponent("master.lock").path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return try body()
    }

    // MARK: Known folders

    private func registry() -> [RegistryEntry] {
        guard let data = try? Data(contentsOf: registryURL) else { return [] }
        return (try? JSONDecoder().decode([RegistryEntry].self, from: data)) ?? []
    }

    private func saveRegistry(_ entries: [RegistryEntry]) throws {
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(entries).write(to: registryURL, options: .atomic)
    }

    /// Notes a folder where it is; `masterKeyID` only when its binding was just established.
    private func record(_ vault: URL, id: UUID, masterKeyID: String?, keepingBinding: Bool) {
        var entries = registry()
        let bookmark = try? vault.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        if let index = entries.firstIndex(where: { $0.id == id }) {
            entries[index].path = vault.path
            entries[index].bookmark = bookmark ?? entries[index].bookmark
            if !keepingBinding { entries[index].masterKeyID = masterKeyID }
        } else {
            entries.append(RegistryEntry(id: id, path: vault.path, bookmark: bookmark, masterKeyID: keepingBinding ? nil : masterKeyID))
        }
        try? saveRegistry(entries)
    }

    /// Where a known folder is now: by its bookmark (it may have moved), else where it was.
    private func locate(_ entry: RegistryEntry) -> URL? {
        func matches(_ url: URL) -> Bool { Self.isVault(url) && (try? readCredentials(url).id) == entry.id }
        if let bookmark = entry.bookmark {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], relativeTo: nil,
                                  bookmarkDataIsStale: &stale), matches(url) { return url }
        }
        let url = URL(fileURLWithPath: entry.path, isDirectory: true)
        return matches(url) ? url : nil
    }

    private func currentKeyID() -> String? { try? settings().keyID }
    private func previousKeyID() -> String? {
        guard let data = try? Data(contentsOf: previousURL) else { return nil }
        return (try? JSONDecoder().decode(MasterSettings.self, from: data))?.keyID
    }

    /// The protected folders the app knows of (and `found`, from a search), each with whether the
    /// master opens it. Nothing is asked.
    public func knownFolders(adding found: [URL] = []) -> [KnownFolder] {
        var entries = registry()
        for url in found where Self.isVault(url) {
            if let id = try? readCredentials(url).id, !entries.contains(where: { $0.id == id }) {
                record(url, id: id, masterKeyID: nil, keepingBinding: true)
                entries = registry()
            }
        }
        let current = currentKeyID(), previous = previousKeyID()
        return entries.map { entry in
            guard let url = locate(entry) else {
                return KnownFolder(id: entry.id, url: URL(fileURLWithPath: entry.path, isDirectory: true), binding: .missing)
            }
            if url.path != entry.path { record(url, id: entry.id, masterKeyID: nil, keepingBinding: true) }
            let binding: MasterBinding
            if let bound = entry.masterKeyID, bound == current { binding = .current }
            else if let bound = entry.masterKeyID, bound == previous { binding = .previousMaster }
            else { binding = .unknown }
            return KnownFolder(id: entry.id, url: url, binding: binding)
        }
    }

    /// Whether the master password opens a folder, without opening it; true also notes the binding.
    public func opensWithMaster(_ vault: URL, masterPassword: String) -> Bool {
        let source = vault.resolvingSymlinksInPath().standardizedFileURL
        guard let credentials = try? readCredentials(source), let key = try? recoveryKey(masterPassword),
              (try? credentials.secret(recoveryKey: key)) != nil else { return false }
        record(source, id: credentials.id, masterKeyID: SecureFolderMasterCredential.keyID(key), keepingBinding: false)
        return true
    }

    public func forgetFolder(_ id: UUID) throws {
        try saveRegistry(registry().filter { $0.id != id })
        try dropPreviousMasterIfUnused()
    }

    // MARK: A forgotten master

    /// Makes a new master password when the old one is forgotten. Nothing about the folders
    /// changes: each still opens with its own password. The old master is kept until every known
    /// folder is bound to the new one (it is the state before, nothing more); a master kept from
    /// an earlier time stays instead while folders still need it.
    public func resetMasterPassword(new: String) throws {
        try withMasterLock {
            if hasStoredMasterPassword {
                let keepEarlier = hasPreviousMaster && knownFolders().contains { $0.binding == .previousMaster }
                if keepEarlier { try files.removeItem(at: settingsURL) }
                else {
                    if hasPreviousMaster { try files.removeItem(at: previousURL) }
                    try files.moveItem(at: settingsURL, to: previousURL)
                }
            }
            let credential = try SecureFolderMasterCredential(password: new)
            let key = try credential.recoveryKey(password: new)
            try write(MasterSettings(credential: credential, enabled: true, keyID: SecureFolderMasterCredential.keyID(key)), to: settingsURL)
        }
        try dropPreviousMasterIfUnused()
    }

    /// Binds a folder to the current master with the folder's own password. Only its
    /// credentials.json changes, written whole; a wrong password changes nothing.
    public func rebind(_ vault: URL, folderPassword: String, masterPassword: String) throws {
        let source = vault.resolvingSymlinksInPath().standardizedFileURL
        let credentials = try readCredentials(source)
        let secret = try credentials.secret(password: folderPassword)
        let key = try recoveryKey(masterPassword)
        try writeCredentials(try credentials.rebinding(secret: secret, to: key), in: source)
        record(source, id: credentials.id, masterKeyID: SecureFolderMasterCredential.keyID(key), keepingBinding: false)
        try dropPreviousMasterIfUnused()
    }

    /// The old master remembered: every known folder it opens is bound to the current one, with
    /// no folder password. Returns how many were bound.
    @discardableResult
    public func rebindAll(previousMasterPassword: String, masterPassword: String) throws -> Int {
        guard let data = try? Data(contentsOf: previousURL) else { throw CocoaError(.fileNoSuchFile) }
        let old = try JSONDecoder().decode(MasterSettings.self, from: data).credential.recoveryKey(password: previousMasterPassword)
        let key = try recoveryKey(masterPassword)
        var count = 0
        for folder in knownFolders() where folder.binding != .missing && folder.binding != .current {
            let credentials = try readCredentials(folder.url)
            guard let secret = try? credentials.secret(recoveryKey: old) else { continue }
            try writeCredentials(try credentials.rebinding(secret: secret, to: key), in: folder.url)
            record(folder.url, id: credentials.id, masterKeyID: SecureFolderMasterCredential.keyID(key), keepingBinding: false)
            count += 1
        }
        try dropPreviousMasterIfUnused()
        return count
    }

    /// The kept master goes once every known folder (still there) opens with the current one.
    private func dropPreviousMasterIfUnused() throws {
        guard hasPreviousMaster, knownFolders().allSatisfy({ $0.binding == .current || $0.binding == .missing }) else { return }
        try files.removeItem(at: previousURL)
    }

    private func writeCredentials(_ credentials: SecureFolderCredentials, in vault: URL) throws {
        try JSONEncoder().encode(credentials).write(to: vault.appendingPathComponent("credentials.json"), options: .atomic)
    }

    public func configureMasterPassword(current: String?, new: String?) throws {
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let descriptor = open(directory.appendingPathComponent("master.lock").path,
                              O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let updated: MasterSettings
        if hasStoredMasterPassword {
            let previous = try settings().credential
            guard let current else { throw CocoaError(.fileReadNoPermission) }
            let keyID = SecureFolderMasterCredential.keyID(try previous.recoveryKey(password: current))
            if let new {
                updated = MasterSettings(credential: try previous.changingPassword(from: current, to: new), enabled: true, keyID: keyID)
            } else {
                updated = MasterSettings(credential: previous, enabled: false, keyID: keyID)
            }
        } else {
            guard let new else { throw CocoaError(.fileNoSuchFile) }
            let credential = try SecureFolderMasterCredential(password: new)
            updated = MasterSettings(credential: credential, enabled: true,
                                     keyID: SecureFolderMasterCredential.keyID(try credential.recoveryKey(password: new)))
        }
        try JSONEncoder().encode(updated).write(to: settingsURL, options: .atomic)
    }

    public func protect(_ folder: URL, password: String, masterPassword: String) throws -> URL {
        let path = folder.resolvingSymlinksInPath().standardizedFileURL.path
        let home = files.homeDirectoryForCurrentUser.standardizedFileURL.path
        let config = directory.standardizedFileURL.path
        guard folder.isFileURL, !Self.isVault(folder), path != "/", path != home,
              !home.hasPrefix(path + "/"), !config.hasPrefix(path + "/"), path != config,
              !path.hasPrefix(config + "/") else { throw CocoaError(.fileWriteNoPermission) }
        let key = try recoveryKey(masterPassword)
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let credentials = try SecureFolderCredentials(id: UUID(), secret: secret, password: password, recoveryKey: key)
        let (verification, lease) = try newMountDirectory()
        defer { cleanUnusedMount(verification, lease: lease) }
        let vault = try SecureFolderDisk.convert(folder, secret: secret, metadata: JSONEncoder().encode(credentials),
                                                 verificationMount: verification)
        record(vault, id: credentials.id, masterKeyID: SecureFolderMasterCredential.keyID(key), keepingBinding: false)
        return vault
    }

    public func unlock(_ vault: URL, password: String) throws -> URL {
        let source = vault.resolvingSymlinksInPath().standardizedFileURL
        let credentials = try readCredentials(source)
        let secret: Data
        do {
            secret = try credentials.secret(password: password)
            record(source, id: credentials.id, masterKeyID: nil, keepingBinding: true)
        } catch CryptoKitError.authenticationFailure {
            guard hasMasterPassword else { throw CryptoKitError.authenticationFailure }
            let key = try recoveryKey(password)
            secret = try credentials.secret(recoveryKey: key)
            // Opened by the master: it is bound to it.
            record(source, id: credentials.id, masterKeyID: SecureFolderMasterCredential.keyID(key), keepingBinding: false)
        }

        var image = stat()
        let imageURL = source.appendingPathComponent("contents.sparsebundle")
        guard lstat(imageURL.path, &image) == 0, image.st_mode & S_IFMT == S_IFDIR else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if let existing = mounts[source] {
            if Self.isMounted(existing.url) {
                guard existing.folderID == credentials.id, existing.imageDevice == image.st_dev,
                      existing.imageInode == image.st_ino else { throw SecureFolderDiskError.sourceChanged }
                return existing.url.appendingPathComponent("Files", isDirectory: true)
            }
            cleanUnusedMount(existing.url, lease: existing.lease)
            mounts.removeValue(forKey: source)
        }
        let (mount, lease) = try newMountDirectory()
        do {
            try SecureFolderDisk.mount(in: source, secret: secret, at: mount)
        } catch {
            // rmdir can only remove an empty directory, including after a failed attach.
            cleanUnusedMount(mount, lease: lease)
            throw error
        }
        mounts[source] = MountedFolder(url: mount, folderID: credentials.id, imageDevice: image.st_dev,
                                       imageInode: image.st_ino, lease: lease)
        return mount.appendingPathComponent("Files", isDirectory: true)
    }

    private func newMountDirectory() throws -> (URL, MountLease) {
        let root = directory.appendingPathComponent("Mounts", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // The mounted filesystem supplies its own root permissions. Restrict its parent too.
        let fd = open(root.path, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard fchmod(fd, 0o700) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let mount = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard let lease = try MountLease(mount: mount) else { throw POSIXError(.EBUSY) }
        do {
            try files.createDirectory(at: mount, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            _ = unlink(lease.file.path)
            throw error
        }
        return (mount, lease)
    }

    private func cleanUnusedMount(_ mount: URL, lease: MountLease) {
        if rmdir(mount.path) == 0 || errno == ENOENT { _ = unlink(lease.file.path) }
    }

    public func lock(_ vault: URL) throws {
        let source = vault.resolvingSymlinksInPath().standardizedFileURL
        try lockSource(source)
    }

    private func lockSource(_ source: URL) throws {
        guard let mount = mounts[source] else { return }
        try detach(mount.url)
        _ = unlink(mount.lease.file.path)
        mounts.removeValue(forKey: source)
    }

    public func lockAll() throws {
        var failure: Error?
        // Discover mounts left by an interrupted app instance as well as the live map.
        let root = directory.appendingPathComponent("Mounts", isDirectory: true)
        for source in Array(mounts.keys) {
            do { try lockSource(source) } catch { failure = error }
        }
        if files.fileExists(atPath: root.path) {
            for url in try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                where UUID(uuidString: url.lastPathComponent) != nil {
                do {
                    guard let lease = try MountLease(mount: url) else { continue }
                    try detach(url)
                    _ = unlink(lease.file.path)
                } catch { failure = error }
            }
        }
        if let failure { throw failure }
    }

    private static func isMounted(_ mount: URL) -> Bool {
        var child = stat(), parent = stat()
        return lstat(mount.path, &child) == 0 && lstat(mount.deletingLastPathComponent().path, &parent) == 0
            && child.st_dev != parent.st_dev
    }

    private func detach(_ mount: URL) throws {
        if Self.isMounted(mount) { try SecureFolderDisk.unmount(mount) }
        if rmdir(mount.path) != 0 && errno != ENOENT { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    private func readCredentials(_ vault: URL) throws -> SecureFolderCredentials {
        guard Self.isVault(vault) else { throw CocoaError(.fileReadUnsupportedScheme) }
        let url = vault.appendingPathComponent("credentials.json")
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        let maximumSize = 16 * 1024
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= maximumSize,
              let data = try handle.read(upToCount: maximumSize + 1), data.count == info.st_size else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try JSONDecoder().decode(SecureFolderCredentials.self, from: data)
    }

    public func resetPassword(_ vault: URL, masterPassword: String, newPassword: String) throws {
        let credentials = try readCredentials(vault).resettingPassword(to: newPassword, recoveryKey: recoveryKey(masterPassword))
        try JSONEncoder().encode(credentials).write(to: vault.appendingPathComponent("credentials.json"), options: .atomic)
    }
}
