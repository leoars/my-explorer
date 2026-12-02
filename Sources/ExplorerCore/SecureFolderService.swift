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

    public static let shared: SecureFolderService = {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MyExplorer/SecureFolders", isDirectory: true)
        return SecureFolderService(directory: directory,
                                   keys: SecureFolderEnclave(directory: directory.appendingPathComponent("TouchID", isDirectory: true)))
    }()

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
        /// The folder's place with links resolved, and by the path it was opened with.
        var url: URL
        var shownURL: URL
        let folderID: UUID
        let imageDevice: dev_t
        let imageInode: ino_t
        /// The mounted volume: it tells where the folder is now, even renamed from outside the app.
        let volumeDevice: dev_t
        let record: UUID
        let lease: MountLease
        /// Mounted by hand (`SecureFolderDisk.mountByHand`), on a disk where hdiutil is refused.
        let manual: Bool
    }

    /// What the app notes, with no secret, of a mount point it made, to clean it up after an
    /// interrupted run: `MountPoints/<record>.json`, beside the lease that says the run is alive.
    struct MountRecord: Codable {
        var vault: String
        var mountPoint: String
        /// The mounted volume, once attached; absent while only the empty directory exists.
        var device: Int32?
        /// True for a volume mounted by hand.
        var manual: Bool?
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

    /// Where the key of a folder is kept to open it by fingerprint; nil for a service without Touch ID.
    private let keys: (any SecureFolderKeyStore)?

    package init(directory: URL, keys: (any SecureFolderKeyStore)? = nil) { self.directory = directory; self.keys = keys }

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

    /// The package an address names or leads into (`…/Name.myexplorervault/rest`), and the rest.
    public nonisolated static func vault(inPath url: URL) -> (vault: URL, rest: String)? {
        guard url.isFileURL else { return nil }
        var item = url.standardizedFileURL
        let whole = item.path
        while item.pathComponents.count > 1 {
            if isVault(item) { return (item, String(whole.dropFirst(item.path.count))) }
            item.deleteLastPathComponent()
        }
        return nil
    }

    /// The name a protected folder shows and opens under: its package's, without the extension.
    public nonisolated static func folderName(ofVault url: URL) -> String {
        isVault(url) ? url.deletingPathExtension().lastPathComponent : url.lastPathComponent
    }

    /// Whether the place is an open protected folder, or inside one: asked of the folders open in
    /// this process, with no disk access.
    public nonisolated static func isInsideOpenFolder(_ url: URL) -> Bool { SecureFolderMounts.shared.contains(url) }

    /// Whether the item is an open protected folder or has one inside. Moving, renaming or deleting
    /// it would carry the mounted volume along (and macOS then refuses to unmount it): lock first.
    public nonisolated static func holdsOpenFolder(_ url: URL) -> Bool { SecureFolderMounts.shared.isHeld(by: url) }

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
        keys?.remove(id)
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
              !path.hasPrefix(config + "/"), !Self.isInsideOpenFolder(folder), !Self.holdsOpenFolder(folder)
        else { throw CocoaError(.fileWriteNoPermission) }
        let key = try recoveryKey(masterPassword)
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let credentials = try SecureFolderCredentials(id: UUID(), secret: secret, password: password, recoveryKey: key)
        let (verification, lease) = try newPrivateMount()
        defer { cleanPrivateMount(verification, lease: lease) }
        let vault = try SecureFolderDisk.convert(folder, secret: secret, metadata: JSONEncoder().encode(credentials),
                                                 verificationMount: verification)
        record(vault, id: credentials.id, masterKeyID: SecureFolderMasterCredential.keyID(key), keepingBinding: false)
        return vault
    }

    /// Opens a protected folder where it always was: the image is mounted on `Parent/Name`, beside
    /// `Parent/Name.myexplorervault`, and that folder is returned. Asked again while open, it
    /// answers the same place. `touchID` (the box of the password prompt): true keeps the folder's
    /// key for its next opening by fingerprint, false forgets it, nil leaves it as it is.
    public func unlock(_ vault: URL, password: String, touchID: Bool? = nil) throws -> URL {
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
        let folder = try mountFolder(source, shownAs: vault, credentials: credentials, secret: secret)
        // Only once a password has opened the folder.
        if let touchID, let keys {
            if touchID, keys.isAvailable { try? keys.store(secret, for: credentials.id) } else { keys.remove(credentials.id) }
        }
        return folder
    }

    // MARK: Touch ID

    /// What is kept is the image's own key, not a password: the password typed may be the
    /// master's, which opens every folder, or one the person uses elsewhere, while the key opens
    /// this one image and nothing else. It does not change with the folder's password, so the item
    /// is removed when that password is reset, when the box is unchecked, when the folder is
    /// forgotten and when the key no longer opens the image.
    public struct TouchIDKey: Sendable {
        fileprivate let id: UUID
        fileprivate let secret: Data
    }

    /// Whether this Mac, in this build, can open folders by fingerprint: the box shows only then.
    public nonisolated var offersTouchID: Bool { keys?.isAvailable == true }

    /// Whether the folder's key is kept for the fingerprint. Nothing is asked.
    public func keepsTouchID(_ vault: URL) -> Bool {
        guard let keys, keys.isAvailable, let id = try? readCredentials(vault.resolvingSymlinksInPath().standardizedFileURL).id else { return false }
        return keys.holds(id)
    }

    /// Asks for the fingerprint and hands over the folder's key; nil when none is kept, when the
    /// person cancels or the finger is refused. A key that can no longer be read is forgotten.
    public func touchIDKey(for vault: URL, reason: String) async -> TouchIDKey? {
        guard let keys, keys.isAvailable, let id = try? readCredentials(vault.resolvingSymlinksInPath().standardizedFileURL).id,
              keys.holds(id) else { return nil }
        do {
            guard let secret = try await keys.key(for: id, reason: reason) else { return nil }
            return TouchIDKey(id: id, secret: secret)
        } catch {
            keys.remove(id)
            return nil
        }
    }

    /// Opens the folder with the key the fingerprint released. nil when that key does not open
    /// it: the key is forgotten, and the password is the way in.
    public func unlock(_ vault: URL, with key: TouchIDKey) throws -> URL? {
        let source = vault.resolvingSymlinksInPath().standardizedFileURL
        let credentials = try readCredentials(source)
        guard credentials.id == key.id else { keys?.remove(key.id); return nil }
        do {
            let folder = try mountFolder(source, shownAs: vault, credentials: credentials, secret: key.secret)
            record(source, id: credentials.id, masterKeyID: nil, keepingBinding: true)
            return folder
        } catch SecureFolderDiskError.attachFailed {
            keys?.remove(key.id)
            return nil
        }
    }

    private func mountFolder(_ source: URL, shownAs vault: URL, credentials opened: SecureFolderCredentials, secret: Data) throws -> URL {
        var credentials = opened
        var image = stat()
        let imageURL = source.appendingPathComponent("contents.sparsebundle")
        guard lstat(imageURL.path, &image) == 0, image.st_mode & S_IFMT == S_IFDIR else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if let existing = mounts[source] {
            if Self.mountPoint(ofDevice: existing.volumeDevice) != nil {
                guard existing.folderID == credentials.id, existing.imageDevice == image.st_dev,
                      existing.imageInode == image.st_ino else { throw SecureFolderDiskError.sourceChanged }
                return existing.shownURL
            }
            // Ejected from outside the app: what is left of it goes, then it opens again.
            forget(existing, vault: source)
        }
        let mount = source.deletingPathExtension()
        let shown = vault.standardizedFileURL.deletingPathExtension()
        let (id, lease) = try newMountRecord()
        var cleanup = true
        defer { if cleanup { _ = rmdir(mount.path); dropMountRecord(id, lease: lease) } }
        // Exclusive: an item of that name is never mounted over. Only an empty directory this app
        // made as a mount point and left behind is taken again.
        if mkdir(mount.path, 0o700) != 0 {
            let failure = errno
            switch failure {
            case EEXIST:
                guard reclaimOrphan(at: mount) else { cleanup = false; dropMountRecord(id, lease: lease); throw SecureFolderDiskError.nameTaken(shown) }
            case EACCES, EPERM, EROFS:
                cleanup = false; dropMountRecord(id, lease: lease)
                throw SecureFolderDiskError.mountPointDenied(shown)
            default:
                cleanup = false; dropMountRecord(id, lease: lease)
                throw POSIXError(.init(rawValue: failure) ?? .EIO)
            }
        }
        // The mount point is this app's now (never a folder of the person's with that name): until
        // the folder is open, listings show the package alone, not the empty mount point too.
        SecureFolderMounts.shared.beginOpening(mountPoint: mount)
        defer { SecureFolderMounts.shared.endOpening(mountPoint: mount) }
        // Noted before the image is attached: an interruption from here on leaves a trace to clean.
        try write(MountRecord(vault: source.path, mountPoint: mount.path, device: nil), id)
        let manual: Bool
        do {
            manual = try SecureFolderDisk.mount(in: source, secret: secret, at: mount)
        } catch SecureFolderDiskError.diskUtilityFailed(let code) {
            throw SecureFolderDiskError.attachFailed(shown, code)
        }
        var root = stat()
        guard lstat(mount.path, &root) == 0, Self.isMounted(mount) else {
            if manual { SecureFolderDisk.detachLeftover(ofImageIn: source, force: false) }
            throw SecureFolderDiskError.attachFailed(shown, 0)
        }
        try? write(MountRecord(vault: source.path, mountPoint: mount.path, device: root.st_dev, manual: manual ? true : nil), id)
        if credentials.contentAtRoot != true {
            do {
                try SecureFolderDisk.moveLegacyContentToRoot(at: mount)
                credentials = credentials.markingContentAtRoot()
                try writeCredentials(credentials, in: source)
                SecureFolderDisk.legacyMoveFinished(at: mount)
            } catch {
                // Resumed on the next opening; nothing was copied or deleted.
                try? SecureFolderDisk.unmount(mount)
                if Self.isMounted(mount) { cleanup = false } else if manual { SecureFolderDisk.detachLeftover(ofImageIn: source, force: false) }
                throw error
            }
        }
        cleanup = false
        mounts[source] = MountedFolder(url: mount, shownURL: shown, folderID: credentials.id, imageDevice: image.st_dev,
                                       imageInode: image.st_ino, volumeDevice: root.st_dev, record: id, lease: lease, manual: manual)
        SecureFolderMounts.shared.add(vault: vault.standardizedFileURL, mountPoint: shown, device: root.st_dev)
        return shown
    }

    /// Renames an open protected folder: its mount point and its package together, never onto
    /// an existing name. Returns the package and the folder under the new name.
    public func rename(_ vault: URL, to name: String) throws -> (vault: URL, folder: URL) {
        let source = vault.resolvingSymlinksInPath().standardizedFileURL
        guard var mount = mounts[source] else { throw CocoaError(.fileNoSuchFile) }
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains(":"),
              !name.lowercased().hasSuffix(".myexplorervault") else { throw CocoaError(.fileWriteInvalidFileName) }
        // Renamed or moved from outside meanwhile: its package follows only when it is locked.
        guard let place = Self.mountPoint(ofDevice: mount.volumeDevice),
              SecureFolderMounts.resolved(place) == SecureFolderMounts.resolved(mount.url) else { throw SecureFolderDiskError.sourceChanged }
        let parent = source.deletingLastPathComponent()
        let newMount = parent.appendingPathComponent(name, isDirectory: true)
        let newVault = parent.appendingPathComponent(name + ".myexplorervault", isDirectory: true)
        let shownParent = mount.shownURL.deletingLastPathComponent()
        var info = stat()
        for taken in [newMount, newVault] where lstat(taken.path, &info) == 0 {
            // A change of case only is the same item on a volume that ignores case.
            var old = stat()
            let same = lstat((taken == newMount ? mount.url : source).path, &old) == 0 && old.st_ino == info.st_ino && old.st_dev == info.st_dev
            if !same { throw SecureFolderDiskError.nameTaken(shownParent.appendingPathComponent(taken.lastPathComponent)) }
        }
        try Self.renameExclusively(mount.url, newMount)
        do { try Self.renameExclusively(source, newVault) }
        catch {
            try? Self.renameExclusively(newMount, mount.url)
            throw error
        }
        let previous = mount.shownURL.deletingLastPathComponent().appendingPathComponent(source.lastPathComponent, isDirectory: true)
        mount.url = newMount
        mount.shownURL = shownParent.appendingPathComponent(name, isDirectory: true)
        mounts.removeValue(forKey: source)
        mounts[newVault] = mount
        try? write(MountRecord(vault: newVault.path, mountPoint: newMount.path, device: mount.volumeDevice, manual: mount.manual ? true : nil), mount.record)
        record(newVault, id: mount.folderID, masterKeyID: nil, keepingBinding: true)
        let shownVault = shownParent.appendingPathComponent(name + ".myexplorervault", isDirectory: true)
        SecureFolderMounts.shared.remove(vault: previous)
        SecureFolderMounts.shared.add(vault: shownVault, mountPoint: mount.shownURL, device: mount.volumeDevice)
        return (shownVault, mount.shownURL)
    }

    /// RENAME_EXCL, or (a change of case on a volume that ignores it) a plain rename of the item onto itself.
    private static func renameExclusively(_ from: URL, _ to: URL) throws {
        if renameatx_np(AT_FDCWD, from.path, AT_FDCWD, to.path, UInt32(RENAME_EXCL)) == 0 { return }
        var a = stat(), b = stat()
        if errno == EEXIST, lstat(from.path, &a) == 0, lstat(to.path, &b) == 0, a.st_ino == b.st_ino, a.st_dev == b.st_dev,
           Darwin.rename(from.path, to.path) == 0 { return }
        throw POSIXError(.init(rawValue: errno) ?? .EIO)
    }

    // MARK: Mount points

    private var privateRoot: URL { directory.appendingPathComponent("Mounts", isDirectory: true) }
    private var recordsRoot: URL { directory.appendingPathComponent("MountPoints", isDirectory: true) }

    private func privateDirectory(_ root: URL) throws {
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // The mounted filesystem supplies its own root permissions. Restrict its parent too.
        let fd = open(root.path, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard fchmod(fd, 0o700) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    /// A mount point out of sight, for the copy read back while a folder is being protected.
    /// No folder is ever opened there.
    private func newPrivateMount() throws -> (URL, MountLease) {
        try privateDirectory(privateRoot)
        let mount = privateRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard let lease = try MountLease(mount: mount) else { throw POSIXError(.EBUSY) }
        do {
            try files.createDirectory(at: mount, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            _ = unlink(lease.file.path)
            throw error
        }
        SecureFolderMounts.shared.addPrivate(mount)
        return (mount, lease)
    }

    private func cleanPrivateMount(_ mount: URL, lease: MountLease) {
        if rmdir(mount.path) == 0 || errno == ENOENT {
            _ = unlink(lease.file.path)
            SecureFolderMounts.shared.removePrivate(mount)
        }
    }

    private func newMountRecord() throws -> (UUID, MountLease) {
        try privateDirectory(recordsRoot)
        let id = UUID()
        guard let lease = try MountLease(mount: recordsRoot.appendingPathComponent(id.uuidString)) else { throw POSIXError(.EBUSY) }
        return (id, lease)
    }

    private func recordURL(_ id: UUID) -> URL { recordsRoot.appendingPathComponent(id.uuidString + ".json") }

    private func write(_ record: MountRecord, _ id: UUID) throws {
        try JSONEncoder().encode(record).write(to: recordURL(id), options: .atomic)
    }

    private func dropMountRecord(_ id: UUID, lease: MountLease) {
        _ = unlink(recordURL(id).path)
        _ = unlink(lease.file.path)
    }

    /// The mount points noted by runs that are over (their lease is free), each held by its lease
    /// while it is looked at.
    private func orphanRecords() -> [(id: UUID, record: MountRecord, lease: MountLease)] {
        guard let names = try? files.contentsOfDirectory(atPath: recordsRoot.path) else { return [] }
        var result: [(UUID, MountRecord, MountLease)] = []
        for name in names where name.hasSuffix(".json") {
            guard let id = UUID(uuidString: String(name.dropLast(5))),
                  let lease = try? MountLease(mount: recordsRoot.appendingPathComponent(id.uuidString)) else { continue }
            guard let data = try? Data(contentsOf: recordURL(id)), let record = try? JSONDecoder().decode(MountRecord.self, from: data) else {
                dropMountRecord(id, lease: lease)
                continue
            }
            result.append((id, record, lease))
        }
        return result
    }

    /// Whether the directory in the way is a mount point this app made and left behind: noted,
    /// its run over, a real directory with nothing in it and nothing mounted on it.
    private func reclaimOrphan(at mount: URL) -> Bool {
        var found = false
        for orphan in orphanRecords() where orphan.record.mountPoint == mount.path {
            var info = stat()
            if lstat(mount.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, !Self.isMounted(mount),
               (try? files.contentsOfDirectory(atPath: mount.path).isEmpty) == true {
                found = true
                dropMountRecord(orphan.id, lease: orphan.lease)
            }
        }
        return found
    }

    /// Locks an open protected folder. Its mount point goes only if empty; renamed from outside
    /// the app while open, its package takes the new name when that name is free. Returns the
    /// package. With a file of it open in another app it throws `inUse` and stays open, unless
    /// `force`: then it is locked all the same (what that app had not saved may be lost).
    @discardableResult
    public func lock(_ vault: URL, force: Bool = false) throws -> URL {
        let source = vault.resolvingSymlinksInPath().standardizedFileURL
        return try lockSource(openSource(source), force: force) ?? vault
    }

    /// The key an open folder was noted under. With a folder above it renamed from outside, the
    /// package's old path is gone and its links (/var for /private/var) no longer resolve.
    private func openSource(_ source: URL) -> URL {
        if mounts[source] != nil { return source }
        let path = SecureFolderMounts.plain(source.path)
        return mounts.keys.first { SecureFolderMounts.plain($0.path) == path } ?? source
    }

    private func lockSource(_ source: URL, force: Bool) throws -> URL? {
        guard let mount = mounts[source] else { return nil }
        // The mount table follows a mount point renamed from outside the app.
        let place = Self.mountPoint(ofDevice: mount.volumeDevice)
        if let place { try SecureFolderDisk.unmount(place, force: force, openedAt: mount.url) }
        if mount.manual { SecureFolderDisk.detachLeftover(ofImageIn: source, force: force) }
        let left = place ?? mount.url
        // rmdir only: a directory that is not empty is not this app's to remove.
        _ = rmdir(left.path)
        var vault = source
        let name = left.lastPathComponent
        if SecureFolderMounts.resolved(left.deletingLastPathComponent()) == SecureFolderMounts.resolved(source.deletingLastPathComponent()),
           name != mount.url.lastPathComponent {
            let renamed = source.deletingLastPathComponent().appendingPathComponent(name + ".myexplorervault", isDirectory: true)
            if renameatx_np(AT_FDCWD, source.path, AT_FDCWD, renamed.path, UInt32(RENAME_EXCL)) == 0 {
                vault = renamed
                record(renamed, id: mount.folderID, masterKeyID: nil, keepingBinding: true)
            }
        }
        forget(mount, vault: source)
        return vault
    }

    private func forget(_ mount: MountedFolder, vault source: URL) {
        dropMountRecord(mount.record, lease: mount.lease)
        mounts.removeValue(forKey: source)
        SecureFolderMounts.shared.remove(vault: source)
    }

    /// Locks every folder this run opened, then cleans up after runs that were interrupted: what
    /// they left mounted is unmounted, and each mount point they made is removed if empty.
    public func lockAll(force: Bool = false) throws {
        var failure: Error?
        for source in Array(mounts.keys) {
            do { _ = try lockSource(source, force: force) } catch { failure = error }
        }
        for orphan in orphanRecords() {
            let place = URL(fileURLWithPath: orphan.record.mountPoint, isDirectory: true)
            do {
                var info = stat()
                if lstat(place.path, &info) == 0, Self.isMounted(place) {
                    // Only the volume that run mounted there; anything else mounted since is left alone.
                    guard let device = orphan.record.device, device == info.st_dev else {
                        dropMountRecord(orphan.id, lease: orphan.lease)
                        continue
                    }
                    try SecureFolderDisk.unmount(place, force: force, openedAt: place)
                }
                // Mounted by hand, the image may be attached with nothing mounted.
                let vault = URL(fileURLWithPath: orphan.record.vault, isDirectory: true)
                if orphan.record.manual == true || orphan.record.device == nil, Self.isVault(vault) {
                    SecureFolderDisk.detachLeftover(ofImageIn: vault, force: force)
                }
                _ = rmdir(place.path)
                dropMountRecord(orphan.id, lease: orphan.lease)
                SecureFolderMounts.shared.remove(vault: URL(fileURLWithPath: orphan.record.vault, isDirectory: true))
            } catch { failure = error }
        }
        // Out of sight: the mounts of an interrupted conversion, and those of the versions that
        // opened folders there.
        if files.fileExists(atPath: privateRoot.path) {
            for url in try files.contentsOfDirectory(at: privateRoot, includingPropertiesForKeys: nil)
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

    private static func mountPoint(ofDevice device: dev_t) -> URL? { SecureFolderMounts.mountPoint(ofDevice: device) }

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
        // The key kept for the fingerprint outlives the password: with a new password it goes.
        keys?.remove(credentials.id)
    }
}
