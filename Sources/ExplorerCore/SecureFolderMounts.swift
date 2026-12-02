// SPDX-License-Identifier: Apache-2.0
import Darwin
import Foundation

/// The protected folders open in this process and where each is mounted: its own name, beside its
/// package. Listings and whatever behaves differently inside an open protected folder ask here,
/// from any thread and without touching the disk. Nothing secret is kept.
public final class SecureFolderMounts: @unchecked Sendable {
    public static let shared = SecureFolderMounts()

    public struct Mount: Sendable, Equatable {
        /// The package (`Parent/Name.myexplorervault`) and the folder it is open as (`Parent/Name`),
        /// by the path the folder was opened with.
        public let vault: URL
        public let mountPoint: URL
        /// The same two with symbolic links resolved.
        let resolvedVault: String
        let resolvedMountPoint: String
        /// The mounted volume: it tells where the folder is after a rename from outside the app.
        let device: dev_t
    }

    private let lock = NSLock()
    private var mounts: [Mount] = []
    /// Image volumes mounted for a moment out of sight (the copy read back while a folder is
    /// being protected): cleartext too, though no folder of the person's.
    private var privateRoots: Set<String> = []
    /// Mount points made for folders still being opened, by resolved path.
    private var opening: [String: Int] = [:]

    static func resolved(_ url: URL) -> String { plain(url.resolvingSymlinksInPath().standardizedFileURL.path) }

    func add(vault: URL, mountPoint: URL, device: dev_t = 0) {
        let mount = Mount(vault: vault.standardizedFileURL, mountPoint: mountPoint.standardizedFileURL,
                          resolvedVault: Self.resolved(vault), resolvedMountPoint: Self.resolved(mountPoint), device: device)
        lock.withLock {
            mounts.removeAll { $0.resolvedVault == mount.resolvedVault }
            mounts.append(mount)
        }
    }

    func remove(vault: URL) {
        let path = Self.resolved(vault), shown = vault.standardizedFileURL.path
        lock.withLock { mounts.removeAll { $0.resolvedVault == path || $0.vault.path == shown } }
    }

    /// The mount point of a folder being opened exists before the folder does (attaching the
    /// image takes a moment): until then a listing keeps the one row of the package, and not a
    /// second, empty folder beside it.
    func beginOpening(mountPoint: URL) { let path = Self.resolved(mountPoint); lock.withLock { opening[path, default: 0] += 1 } }
    func endOpening(mountPoint: URL) {
        let path = Self.resolved(mountPoint)
        lock.withLock { if let count = opening[path] { opening[path] = count > 1 ? count - 1 : nil } }
    }
    /// The names, in this directory, of the mount points of folders being opened right now.
    func openingFolders(inResolvedDirectory directory: String) -> Set<String> {
        lock.withLock {
            Set(opening.keys.compactMap { path in
                let place = URL(fileURLWithPath: path)
                return place.deletingLastPathComponent().path == directory ? place.lastPathComponent : nil
            })
        }
    }

    func addPrivate(_ root: URL) { let path = Self.resolved(root); lock.withLock { _ = privateRoots.insert(path) } }
    func removePrivate(_ root: URL) { let path = Self.resolved(root); lock.withLock { _ = privateRoots.remove(path) } }

    public var open: [Mount] { lock.withLock { mounts } }

    /// /private/var, /private/tmp and /private/etc are /var, /tmp and /etc by another name, and a
    /// path resolved by Foundation has the short one: places are compared by it, without the disk.
    public static func plain(_ path: String) -> String {
        ["/private/var", "/private/tmp", "/private/etc"].contains { path == $0 || path.hasPrefix($0 + "/") } ? String(path.dropFirst(8)) : path
    }

    private static func paths(_ url: URL) -> [String] {
        guard url.isFileURL else { return [] }
        return [plain(url.standardizedFileURL.path)]
    }

    private static func inside(_ path: String, _ root: String) -> Bool { path == root || path.hasPrefix(root + "/") }

    /// Where the protected folder with this package is open, or nil while it is locked.
    public func mountPoint(ofVault url: URL) -> URL? {
        guard let path = Self.paths(url).first else { return nil }
        return lock.withLock { mounts.first { $0.vault.path == path || $0.resolvedVault == path }?.mountPoint }
    }

    /// The package of the open protected folder mounted exactly here.
    public func vault(ofMountPoint url: URL) -> URL? {
        guard let path = Self.paths(url).first else { return nil }
        return lock.withLock { mounts.first { $0.mountPoint.path == path || $0.resolvedMountPoint == path }?.vault }
    }

    /// The open protected folder that is, or holds, this place.
    public func mount(enclosing url: URL) -> Mount? {
        guard let path = Self.paths(url).first else { return nil }
        return lock.withLock {
            mounts.first { Self.inside(path, $0.mountPoint.path) || Self.inside(path, $0.resolvedMountPoint) }
        }
    }

    /// Whether the place is an open protected folder or inside one (or inside an image the app
    /// has mounted out of sight).
    public func contains(_ url: URL) -> Bool {
        guard let path = Self.paths(url).first else { return false }
        return lock.withLock {
            mounts.contains { Self.inside(path, $0.mountPoint.path) || Self.inside(path, $0.resolvedMountPoint) }
                || privateRoots.contains { Self.inside(path, $0) }
        }
    }

    /// Whether the item is an open protected folder or has one somewhere inside: moving, renaming
    /// or deleting it would carry the mounted volume along.
    public func isHeld(by url: URL) -> Bool {
        guard let path = Self.paths(url).first else { return false }
        return lock.withLock {
            mounts.contains { Self.inside($0.mountPoint.path, path) || Self.inside($0.resolvedMountPoint, path) }
        }
    }

    /// The folder above an open protected folder that was renamed or moved since the folder was
    /// opened at `recorded`: the first place where the two paths part, as it was and as it is now.
    /// nil while the folder still has the same parent (its own name may have changed: that the
    /// mount follows). No disk access.
    public static func movedAncestor(from recorded: URL, to current: URL) -> (was: URL, now: URL)? {
        let was = URL(fileURLWithPath: plain(recorded.standardizedFileURL.path)).pathComponents
        let now = URL(fileURLWithPath: plain(current.standardizedFileURL.path)).pathComponents
        guard was.count > 1, now.count > 1, was.dropLast() != now.dropLast() else { return nil }
        let parents = (was: was.dropLast(), now: now.dropLast())
        // Moved deeper or shallower, the paths part where the shorter parent ends.
        let index = zip(parents.was, parents.now).enumerated().first { $0.element.0 != $0.element.1 }?.offset
            ?? max(0, min(parents.was.count, parents.now.count) - 1)
        func place(_ components: ArraySlice<String>) -> URL {
            URL(fileURLWithPath: NSString.path(withComponents: Array(components.prefix(index + 1))), isDirectory: true)
        }
        return (place(parents.was), place(parents.now))
    }

    /// Where a volume is mounted now, from the mount table (it follows a mount point renamed
    /// while mounted), or nil when it no longer is.
    static func mountPoint(ofDevice device: dev_t) -> URL? {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return nil }
        var table = Array<statfs>(repeating: .init(), count: Int(count) + 8)
        let filled = getfsstat(&table, Int32(MemoryLayout<statfs>.stride * table.count), MNT_NOWAIT)
        guard filled > 0 else { return nil }
        for var entry in table.prefix(Int(filled)) where entry.f_fsid.val.0 == device {
            let path = withUnsafePointer(to: &entry.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return nil
    }

    /// An open folder renamed from outside the app (the Finder): it is followed to its new name,
    /// so that it stays one row and stays known as an open protected folder until it is locked.
    /// Asked by a listing that misses a folder it should hold; reads the mount table.
    func followRenames(inResolvedDirectory directory: String, names: Set<String>) {
        let missing = lock.withLock {
            mounts.filter { mount in
                let place = URL(fileURLWithPath: mount.resolvedMountPoint)
                return mount.device != 0 && place.deletingLastPathComponent().path == directory && !names.contains(place.lastPathComponent)
            }
        }
        for mount in missing {
            guard let current = Self.mountPoint(ofDevice: mount.device), Self.resolved(current) != mount.resolvedMountPoint else { continue }
            let moved = Mount(vault: mount.vault, mountPoint: current.standardizedFileURL, resolvedVault: mount.resolvedVault,
                              resolvedMountPoint: Self.resolved(current), device: mount.device)
            lock.withLock {
                if let index = mounts.firstIndex(of: mount) { mounts[index] = moved }
            }
        }
    }

    /// For the listing of one folder (its path with links resolved): the names of the open
    /// protected folders mounted in it, each with its package's name, and so the packages to leave out.
    func openFolders(inResolvedDirectory directory: String) -> [String: String] {
        lock.withLock {
            var names: [String: String] = [:]
            for mount in mounts {
                let place = URL(fileURLWithPath: mount.resolvedMountPoint)
                guard place.deletingLastPathComponent().path == directory else { continue }
                names[place.lastPathComponent] = URL(fileURLWithPath: mount.resolvedVault).lastPathComponent
            }
            return names
        }
    }
}
