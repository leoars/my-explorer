// SPDX-License-Identifier: Apache-2.0
import CryptoKit
import Darwin
import Foundation

public enum SecureFolderDiskError: Error, Equatable {
    case unsupportedLocation, unsupportedItem, sourceChanged, verificationFailed
    /// In a place iCloud (or another provider) keeps in sync: the Desktop and Documents with
    /// iCloud, iCloud Drive, a CloudStorage folder.
    case synchronizedLocation
    case diskUtilityFailed(Int32), recoveryRequired(URL)
    /// Opening or renaming: something else already has the folder's name beside its package.
    case nameTaken(URL)
    /// Opening: the folder cannot be made where it belongs (no permission in the parent folder).
    case mountPointDenied(URL)
    /// Opening: macOS did not mount the image at the folder's place.
    case attachFailed(URL, Int32)
    /// Locking: another app has a file of the folder open.
    case inUse(URL)
    /// Locking: a folder above the open one was renamed or moved from outside the app, and macOS
    /// no longer unmounts it. The open folder where it is now, and where it was opened.
    case ancestorMoved(URL, URL)
}

/// The caller serializes operations for a vault. All temporary cleartext stays on the
/// source volume or inside the mounted encrypted image. Password material travels on stdin.
/// The folder's content is the root of the image's volume, so that the volume mounts as the folder.
enum SecureFolderDisk {
    private static var fm: FileManager { .default }
    private static let imageName = "contents.sparsebundle"
    private static let credentialsName = "credentials.json"
    /// What macOS keeps of its own at the root of a volume: no part of the folder's content.
    private static let volumeItems: Set<String> = [".fseventsd", ".Trashes", ".TemporaryItems", ".Spotlight-V100",
                                                   ".DocumentRevisions-V100"]
    /// Images made before the content moved to the root kept it in this folder.
    static let legacyContentName = "Files"
    private static let legacyStagingName = ".myexplorer-legacy-files"
    private static let legacyDoneName = ".myexplorer-root-layout"

    private struct Record: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: Int64
        let mode: mode_t
        let modificationSeconds: Int
        let modificationNanos: Int
        let changeSeconds: Int
        let changeNanos: Int
    }

    static func convert(_ source: URL, secret: Data, metadata: Data, verificationMount: URL? = nil,
                        beforePublication: () throws -> Void = {}, beforeCleanup: (URL) throws -> Void = { _ in },
                        beforeClaim: (URL) throws -> Void = { _ in }) throws -> URL {
        guard source.isFileURL, !secret.isEmpty, !metadata.isEmpty else {
            throw SecureFolderDiskError.unsupportedLocation
        }
        try checkLocation(source)
        let folder = source.standardizedFileURL
        let parent = folder.deletingLastPathComponent()
        let resolved = folder.resolvingSymlinksInPath().standardizedFileURL
        let home = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath().pathComponents
        guard !home.starts(with: resolved.pathComponents), folder.pathExtension != "myexplorervault",
              !resolved.pathComponents.contains(where: { $0.lowercased().hasSuffix(".myexplorervault") }),
              try fileStat(folder).st_mode & S_IFMT == S_IFDIR,
              try fileStat(parent).st_dev == fileStat(folder).st_dev else {
            throw SecureFolderDiskError.unsupportedLocation
        }
        let library = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        for name in ["CloudStorage", "Mobile Documents"] {
            if resolved.pathComponents.starts(with: library.appendingPathComponent(name).resolvingSymlinksInPath().pathComponents) {
                throw SecureFolderDiskError.unsupportedLocation
            }
        }

        let vault = parent.appendingPathComponent(folder.lastPathComponent + ".myexplorervault", isDirectory: true)
        guard !fm.fileExists(atPath: vault.path) else { throw CocoaError(.fileWriteFileExists) }
        let initial = try inventory(folder)
        let stage = parent.appendingPathComponent(".myexplorer-stage-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        // Only remove the staged image once every attach has been successfully detached.
        var attached = false
        var staged = true
        defer { if staged && !attached { try? fm.removeItem(at: stage) } }
        try metadata.write(to: stage.appendingPathComponent(credentialsName), options: .withoutOverwriting)

        let totalBytes = initial.values.reduce(Int64(0)) { $0 + max(0, $1.size) }
        let sizeMiB = max(Int64(16_384), totalBytes / (1024 * 1024) * 2 + 512)
        try run("/usr/bin/hdiutil", ["create", "-quiet", "-size", "\(sizeMiB)m", "-type", "SPARSEBUNDLE",
            "-fs", "Case-sensitive APFS", "-volname", "My Explorer", "-nospotlight", "-encryption", "AES-256",
            "-stdinpass", stage.appendingPathComponent(imageName).path], secret: secret)
        let temporaryMount = verificationMount ?? fm.temporaryDirectory.appendingPathComponent("myexplorer-" + UUID().uuidString)
        try fm.createDirectory(at: temporaryMount, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { if !attached { _ = rmdir(temporaryMount.path) } }
        try mount(in: stage, secret: secret, at: temporaryMount)
        attached = true
        do {
            let contents = temporaryMount
            try run("/usr/bin/ditto", ["--rsrc", "--extattr", "--acl", folder.path, contents.path], cancellable: true)
            // ditto fills an existing directory without touching it: the folder's own permissions,
            // attributes and access list go to the root of the volume, which now stands for it.
            guard copyfile(folder.path, contents.path, nil, copyfile_flags_t(COPYFILE_STAT | COPYFILE_ACL | COPYFILE_XATTR)) == 0 else {
                throw SecureFolderDiskError.verificationFailed
            }
            try unmount(temporaryMount)
            attached = false
            // Read back from the closed and reopened image before touching the source.
            try mount(in: stage, secret: secret, at: temporaryMount)
            attached = true
            try verify(original: folder, copy: contents, initial: initial)
            try unmount(temporaryMount)
            attached = false
        } catch {
            if attached { try unmount(temporaryMount); attached = false }
            throw error
        }
        let verifiedPackage = try inventory(stage)
        try beforePublication()
        try Task.checkCancellation()
        try moveExclusively(stage, vault)
        staged = false
        // Publish the verified encrypted copy first. On interruption, either the original
        // or this explicitly named recovery folder remains alongside the complete vault.
        let backup = parent.appendingPathComponent("My Explorer Recovery " + UUID().uuidString)
        try Task.checkCancellation()
        try moveExclusively(folder, backup)
        do {
            let final = try inventory(backup)
            guard matchesAfterRename(initial, final) else {
                throw SecureFolderDiskError.sourceChanged
            }
        } catch {
            do { try moveExclusively(backup, folder) } catch { throw SecureFolderDiskError.recoveryRequired(backup) }
            throw error
        }
        do {
            try beforeCleanup(backup)
            // A second client may have replaced the published package or changed an
            // envelope or image band while we verified the plaintext recovery tree.
            guard try matchesAfterRename(verifiedPackage, inventory(vault)),
                  try Data(contentsOf: vault.appendingPathComponent(credentialsName)) == metadata else {
                throw SecureFolderDiskError.verificationFailed
            }
            try removeVerifiedEntries(in: backup, snapshot: initial, beforeClaim: beforeClaim)
        } catch { throw SecureFolderDiskError.recoveryRequired(backup) }
        return vault
    }

    private static func matchesAfterRename(_ original: [String: Record], _ current: [String: Record]) -> Bool {
        // Renaming a directory may change its own ctime. All descendant identities
        // and modification records must still match the tree we verified.
        original[""]?.inode == current[""]?.inode && original[""]?.device == current[""]?.device &&
            original.count == current.count && original.allSatisfy { $0.key.isEmpty || current[$0.key] == $0.value }
    }

    /// New entries and changed files are left in recovery. A recursive deletion here
    /// could silently discard a file added by another process after verification.
    private static func removeVerifiedEntries(in root: URL, snapshot: [String: Record],
                                              beforeClaim: (URL) throws -> Void) throws {
        let paths = snapshot.keys.filter { !$0.isEmpty }.sorted {
            $0.utf8.lexicographicallyPrecedes($1.utf8)
        }
        for path in paths.reversed() {
            let components = path.split(separator: "/")
            let parent = components.dropLast().joined(separator: "/")
            guard let name = components.last, let expected = snapshot[path], let expectedParent = snapshot[parent] else {
                throw SecureFolderDiskError.sourceChanged
            }
            let directory = open(root.appendingPathComponent(parent).path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard directory >= 0 else { throw SecureFolderDiskError.sourceChanged }
            defer { close(directory) }
            var actualParent = stat(), actual = stat()
            guard fstat(directory, &actualParent) == 0,
                  actualParent.st_ino == expectedParent.inode, actualParent.st_dev == expectedParent.device,
                  fstatat(directory, String(name), &actual, AT_SYMLINK_NOFOLLOW) == 0,
                  actual.st_dev == expected.device, actual.st_ino == expected.inode, actual.st_mode == expected.mode
            else { throw SecureFolderDiskError.sourceChanged }
            let isDirectory = actual.st_mode & S_IFMT == S_IFDIR
            if !isDirectory {
                guard actual.st_size == expected.size, actual.st_ctimespec.tv_sec == expected.changeSeconds,
                      actual.st_ctimespec.tv_nsec == expected.changeNanos,
                      actual.st_mtimespec.tv_sec == expected.modificationSeconds,
                      actual.st_mtimespec.tv_nsec == expected.modificationNanos else {
                    throw SecureFolderDiskError.sourceChanged
                }
            }
            try beforeClaim(root.appendingPathComponent(path))
            try claimAndRemove(name: String(name), in: directory, expected: expected, isDirectory: isDirectory)
        }
        let residual = try fileStat(root)
        guard residual.st_dev == snapshot[""]?.device, residual.st_ino == snapshot[""]?.inode,
              rmdir(root.path) == 0 else { throw SecureFolderDiskError.sourceChanged }
    }

    /// An editor can atomically replace the old name after fstatat. Move whichever
    /// entry currently owns it into a fresh private directory, then check that entry
    /// before unlinking it. A failed claim stays in recovery under its original name.
    private static func claimAndRemove(name: String, in parent: Int32, expected: Record, isDirectory: Bool) throws {
        let claim = "My Explorer Recovery " + UUID().uuidString
        guard mkdirat(parent, claim, 0o700) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { _ = unlinkat(parent, claim, AT_REMOVEDIR) }
        let directory = openat(parent, claim, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(directory) }

        guard renameat(parent, name, directory, name) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var claimed = stat()
        guard fstatat(directory, name, &claimed, AT_SYMLINK_NOFOLLOW) == 0,
              claimed.st_dev == expected.device, claimed.st_ino == expected.inode, claimed.st_mode == expected.mode,
              isDirectory || (claimed.st_size == expected.size && claimed.st_mtimespec.tv_sec == expected.modificationSeconds
                  && claimed.st_mtimespec.tv_nsec == expected.modificationNanos) else {
            throw SecureFolderDiskError.sourceChanged
        }
        guard unlinkat(directory, name, isDirectory ? AT_REMOVEDIR : 0) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
    }

    /// `mount` is an empty directory the caller made: nothing is ever mounted over content.
    /// Returns whether the volume had to be mounted by hand (`mountByHand`).
    @discardableResult
    static func mount(in directory: URL, secret: Data, at mount: URL) throws -> Bool {
        guard try fileStat(mount).st_mode & S_IFMT == S_IFDIR, try fm.contentsOfDirectory(atPath: mount.path).isEmpty else {
            throw SecureFolderDiskError.nameTaken(mount)
        }
        let image = directory.appendingPathComponent(imageName).path
        do {
            try run("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-noautoopen", "-owners", "on",
                "-mountpoint", mount.path, "-stdinpass", image], secret: secret)
            return false
        } catch SecureFolderDiskError.diskUtilityFailed(let code) {
            // On a disk that keeps no owners (exFAT, FAT) hdiutil is refused the mount point
            // ("Permission denied"), while the volume mounts there when asked directly.
            do { try mountByHand(image: image, secret: secret, at: mount) }
            catch { throw SecureFolderDiskError.diskUtilityFailed(code) }
            return true
        }
    }

    /// Attaches the image without mounting it, then mounts its volume on `mount` with the mount
    /// tool of its file system. Nothing stays attached when the mount fails.
    private static func mountByHand(image: String, secret: Data, at mount: URL) throws {
        let listing = try run("/usr/bin/hdiutil", ["attach", "-nomount", "-plist", "-stdinpass", image], secret: secret, capturing: true)
        let entities = ((try? PropertyListSerialization.propertyList(from: listing, format: nil)) as? [String: Any])?["system-entities"] as? [[String: Any]] ?? []
        let devices = entities.compactMap { $0["dev-entry"] as? String }
        // Images are made with APFS; an HFS+ one would mount the same way.
        let volume = entities.first { ["apfs", "hfs"].contains($0["volume-kind"] as? String ?? "") }
        do {
            guard let kind = volume?["volume-kind"] as? String, let device = volume?["dev-entry"] as? String else {
                throw SecureFolderDiskError.diskUtilityFailed(0)
            }
            try run("/sbin/mount", ["-t", kind, "-o", "nobrowse,owners", device, mount.path])
        } catch {
            if let disk = devices.first { try? run("/usr/bin/hdiutil", ["detach", "-quiet", disk]) }
            throw error
        }
    }

    /// Unmounts the volume at `mount` and detaches its image. In use by another app it throws
    /// `inUse`, unless `force`: then it is unmounted all the same, and what that app had not saved
    /// may be lost. `recorded` is where the folder was opened: with a folder above it renamed or
    /// moved since, Disk Arbitration no longer unmounts the volume (16, with -force too), and the
    /// kernel is asked instead.
    static func unmount(_ mount: URL, force: Bool = false, openedAt recorded: URL? = nil) throws {
        let device = deviceNode(mountedAt: mount)
        let moved = recorded.map { SecureFolderMounts.movedAncestor(from: $0, to: mount) != nil } ?? false
        var code: Int32 = 0
        // What the app itself had open inside may take a moment to close.
        for attempt in 0..<4 {
            do { try run("/usr/bin/hdiutil", ["detach", "-quiet", mount.path]); return }
            catch SecureFolderDiskError.diskUtilityFailed(let failure) { code = failure }
            guard code == 16, !moved, attempt < 3 else { break }
            Thread.sleep(forTimeInterval: 0.3)
        }
        if device != nil, deviceNode(mountedAt: mount) == nil { return } // Gone meanwhile.
        func detachImage(force: Bool) { if let device { detach(device: device, force: force) } }
        if moved {
            if Darwin.unmount(mount.path, 0) == 0 { detachImage(force: false); return }
            let busy = errno == EBUSY
            if force, Darwin.unmount(mount.path, MNT_FORCE) == 0 { detachImage(force: true); return }
            if busy, !force { throw SecureFolderDiskError.inUse(mount) }
            throw SecureFolderDiskError.ancestorMoved(mount, recorded ?? mount)
        }
        guard force else { throw code == 16 ? SecureFolderDiskError.inUse(mount) : SecureFolderDiskError.diskUtilityFailed(code) }
        do { try run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mount.path]) }
        catch {
            guard Darwin.unmount(mount.path, MNT_FORCE) == 0 else { throw error }
            detachImage(force: true)
        }
    }

    private static func detach(device: String, force: Bool) {
        try? run("/usr/bin/hdiutil", ["detach", "-quiet"] + (force ? ["-force"] : []) + [device])
    }

    /// The device of the volume mounted exactly at `mount` (`/dev/disk5s1`).
    private static func deviceNode(mountedAt mount: URL) -> String? {
        var info = statfs()
        guard statfs(mount.path, &info) == 0 else { return nil }
        func text<T>(_ field: inout T) -> String {
            withUnsafePointer(to: &field) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
        }
        guard SecureFolderMounts.plain(text(&info.f_mntonname)) == SecureFolderMounts.plain(mount.standardizedFileURL.path) else { return nil }
        let device = text(&info.f_mntfromname)
        return device.hasPrefix("/dev/") ? device : nil
    }

    /// The devices of the package's image, while it is attached (mounted or not).
    static func attachedDevices(ofImageIn vault: URL) -> [String] {
        guard let listing = try? run("/usr/bin/hdiutil", ["info", "-plist"], capturing: true),
              let images = ((try? PropertyListSerialization.propertyList(from: listing, format: nil)) as? [String: Any])?["images"] as? [[String: Any]] else { return [] }
        let image = SecureFolderMounts.resolved(vault.appendingPathComponent(imageName))
        return images.filter { ($0["image-path"] as? String).map { SecureFolderMounts.resolved(URL(fileURLWithPath: $0)) } == image }
            .compactMap { (($0["system-entities"] as? [[String: Any]])?.first)?["dev-entry"] as? String }
    }

    /// An image mounted by hand may stay attached with its volume unmounted (an interrupted run,
    /// an unmount from outside the app): it is detached.
    static func detachLeftover(ofImageIn vault: URL, force: Bool) {
        for device in attachedDevices(ofImageIn: vault) { detach(device: device, force: force) }
    }

    private static func verify(original: URL, copy: URL, initial: [String: Record]) throws {
        // The copy is the root of a volume: what macOS keeps there is not compared, unless the
        // folder has an item of that name itself.
        let copied = try inventory(copy, skippingAtRoot: volumeItems.filter { initial[$0] == nil })
        guard Set(initial.keys) == Set(copied.keys) else { throw SecureFolderDiskError.verificationFailed }
        for (path, record) in initial {
            try Task.checkCancellation()
            guard record.mode & S_IFMT == copied[path]!.mode & S_IFMT else { throw SecureFolderDiskError.verificationFailed }
            let a = original.appendingPathComponent(path), b = copy.appendingPathComponent(path)
            try verifyMetadata(a, b)
            switch record.mode & S_IFMT {
            case S_IFREG:
                guard record.size == copied[path]?.size, try digest(a) == digest(b) else {
                    throw SecureFolderDiskError.verificationFailed
                }
            case S_IFLNK:
                guard try fm.destinationOfSymbolicLink(atPath: a.path) == fm.destinationOfSymbolicLink(atPath: b.path)
                else { throw SecureFolderDiskError.verificationFailed }
            default: break
            }
        }
        guard try inventory(original) == initial else { throw SecureFolderDiskError.sourceChanged }
    }

    private static func verifyMetadata(_ source: URL, _ copy: URL) throws {
        let original = try fileStat(source)
        let target = try fileStat(copy)
        guard original.st_mode == target.st_mode, original.st_uid == target.st_uid, original.st_gid == target.st_gid,
              try accessControlList(source) == accessControlList(copy) else {
            throw SecureFolderDiskError.verificationFailed
        }
        let count = listxattr(source.path, nil, 0, XATTR_NOFOLLOW)
        if count < 0 && (errno == ENOTSUP || errno == EOPNOTSUPP) { return }
        guard count >= 0, count < 1024 * 1024 else { throw SecureFolderDiskError.verificationFailed }
        var names = [CChar](repeating: 0, count: count)
        guard count == listxattr(source.path, &names, count, XATTR_NOFOLLOW) else { throw SecureFolderDiskError.sourceChanged }
        for bytes in names.split(separator: 0) {
            guard let name = String(bytes: bytes.map { UInt8(bitPattern: $0) }, encoding: .utf8) else {
                throw SecureFolderDiskError.verificationFailed
            }
            if name == "com.apple.provenance" {
                // Kernel-managed: a copy carries this app's provenance, not the source's.
                continue
            } else if name == "com.apple.ResourceFork", original.st_mode & S_IFMT == S_IFREG {
                guard try digest(source.appendingPathComponent("..namedfork/rsrc")) ==
                    digest(copy.appendingPathComponent("..namedfork/rsrc")) else {
                    throw SecureFolderDiskError.verificationFailed
                }
            } else {
                let originalValue = try attribute(name, of: source)
                let copiedValue = try attribute(name, of: copy)
                guard originalValue == copiedValue ||
                      (name == "com.apple.quarantine" && sameQuarantineEvent(originalValue, copiedValue)) else {
                    throw SecureFolderDiskError.verificationFailed
                }
            }
        }
    }

    /// Copying into another APFS volume can renew the timestamp and agent.
    /// Keep an exact match for the security flags, event ID and any later fields.
    static func sameQuarantineEvent(_ original: Data, _ copy: Data) -> Bool {
        let source = original.split(separator: 0x3b, omittingEmptySubsequences: false)
        let target = copy.split(separator: 0x3b, omittingEmptySubsequences: false)
        guard source.count >= 4, source.count == target.count,
              UInt32(String(decoding: source[0], as: UTF8.self), radix: 16) != nil,
              UUID(uuidString: String(decoding: source[3], as: UTF8.self)) != nil else { return false }
        return source[0] == target[0] && source.dropFirst(3) == target.dropFirst(3)
    }

    private static func attribute(_ name: String, of item: URL) throws -> Data {
        let count = getxattr(item.path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard count >= 0, count <= 16 * 1024 * 1024 else { throw SecureFolderDiskError.verificationFailed }
        var data = Data(count: count)
        let actual = data.withUnsafeMutableBytes {
            getxattr(item.path, name, $0.baseAddress, count, 0, XATTR_NOFOLLOW)
        }
        guard actual == count else { throw SecureFolderDiskError.verificationFailed }
        return data
    }

    private static func accessControlList(_ item: URL) throws -> Data? {
        errno = 0
        guard let acl = acl_get_link_np(item.path, ACL_TYPE_EXTENDED) else {
            if errno == ENOENT || errno == ENOTSUP || errno == EOPNOTSUPP || errno == ENOATTR { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var length = 0
        guard let text = acl_to_text(acl, &length) else { throw SecureFolderDiskError.verificationFailed }
        defer { acl_free(text) }
        return Data(bytes: text, count: length)
    }

    private static func digest(_ url: URL) throws -> SHA256.Digest {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return hash.finalize()
    }

    /// Whether a folder may become a protected folder, by where it is: asked before any
    /// password, so that nothing is typed for a folder that cannot be protected.
    static func checkLocation(_ source: URL, home: URL = RealHome.url) throws {
        guard source.isFileURL else { throw SecureFolderDiskError.unsupportedLocation }
        let folder = source.standardizedFileURL
        let resolved = folder.resolvingSymlinksInPath().standardizedFileURL
        let library = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        for name in ["CloudStorage", "Mobile Documents"] {
            if resolved.pathComponents.starts(with: library.appendingPathComponent(name).resolvingSymlinksInPath().pathComponents) {
                throw SecureFolderDiskError.synchronizedLocation
            }
        }
        // No protected folder inside an open one, nor around it.
        if SecureFolderService.isInsideOpenFolder(folder) || SecureFolderService.holdsOpenFolder(folder) {
            throw SecureFolderDiskError.unsupportedLocation
        }
        // The Desktop and Documents kept by iCloud, or anything else a provider syncs.
        if fm.isUbiquitousItem(at: folder) { throw SecureFolderDiskError.synchronizedLocation }
        try checkDropbox(resolved, home: home)
        let home = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath().pathComponents
        guard !home.starts(with: resolved.pathComponents), folder.pathExtension != "myexplorervault",
              !resolved.pathComponents.contains(where: { $0.lowercased().hasSuffix(".myexplorervault") }) else {
            throw SecureFolderDiskError.unsupportedLocation
        }
    }

    /// The Dropbox app keeps its folder outside `CloudStorage` too (`~/Dropbox`, or any place the
    /// person chose): not the folder, nothing in it, nor a folder that holds it. The home folder
    /// and those above it have their own refusal.
    private static func checkDropbox(_ folder: URL, home: URL) throws {
        let path = folder.pathComponents
        guard !home.resolvingSymlinksInPath().pathComponents.starts(with: path) else { return }
        for dropbox in SyncedFolders.find(.dropbox, home: home) {
            let synced = dropbox.url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            if path.starts(with: synced) || synced.starts(with: path) { throw SecureFolderDiskError.synchronizedLocation }
        }
    }

    private static func inventory(_ root: URL, skippingAtRoot skipped: Set<String> = []) throws -> [String: Record] {
        var result: [String: Record] = [:]
        let device = try fileStat(root).st_dev
        var pending = [(root, "")]
        while let (url, path) = pending.popLast() {
            try Task.checkCancellation()
            if skipped.contains(path) { continue }
            let value = try fileStat(url)
            guard value.st_dev == device, value.st_flags & UInt32(SF_DATALESS) == 0 else {
                throw SecureFolderDiskError.unsupportedLocation
            }
            let type = value.st_mode & S_IFMT
            guard type == S_IFDIR || type == S_IFLNK || (type == S_IFREG && value.st_nlink == 1) else {
                throw SecureFolderDiskError.unsupportedItem
            }
            guard type == S_IFLNK || !fm.isUbiquitousItem(at: url) else { throw SecureFolderDiskError.unsupportedLocation }
            result[path] = Record(device: device, inode: value.st_ino, size: value.st_size, mode: value.st_mode,
                modificationSeconds: value.st_mtimespec.tv_sec, modificationNanos: value.st_mtimespec.tv_nsec,
                changeSeconds: value.st_ctimespec.tv_sec, changeNanos: value.st_ctimespec.tv_nsec)
            if type == S_IFDIR {
                for name in try fm.contentsOfDirectory(atPath: url.path) {
                    pending.append((url.appendingPathComponent(name), path.isEmpty ? name : path + "/" + name))
                }
            }
        }
        return result
    }

    // MARK: Images made with the content under "Files"

    /// Moves the content of an image made with it under "Files" to the root of the mounted volume,
    /// by renames inside the volume. Nothing is copied, deleted or replaced: a name already at the
    /// root stays, and what could not take its place there ends in a folder at the root. Safe to
    /// run again after an interruption at any point; `legacyMoveFinished` follows once the package
    /// says the content is at the root.
    static func moveLegacyContentToRoot(at mount: URL) throws {
        let legacy = mount.appendingPathComponent(legacyContentName), staging = mount.appendingPathComponent(legacyStagingName)
        let done = mount.appendingPathComponent(legacyDoneName)
        func exists(_ url: URL) -> Bool { var info = stat(); return lstat(url.path, &info) == 0 }
        if !exists(done) {
            if !exists(staging) {
                // The rename is the first step and its own mark: from here "Files" at the root can
                // only be something the person keeps under that name.
                if let info = try? fileStat(legacy), info.st_mode & S_IFMT == S_IFDIR { try moveExclusively(legacy, staging) }
            }
            if exists(staging) {
                for name in try fm.contentsOfDirectory(atPath: staging.path) {
                    try Task.checkCancellation()
                    let from = staging.appendingPathComponent(name), to = mount.appendingPathComponent(name)
                    if renameatx_np(AT_FDCWD, from.path, AT_FDCWD, to.path, UInt32(RENAME_EXCL)) != 0, errno != EEXIST {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
                // The folder was the content's own top: the volume's root takes its permissions.
                if let info = try? fileStat(staging) { _ = chmod(mount.path, info.st_mode & 0o7777) }
            }
            let descriptor = open(done.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            _ = fsync(descriptor)
            close(descriptor)
        }
        guard exists(staging), rmdir(staging.path) != 0 else { return }
        guard errno == ENOTEMPTY else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // Names the root already had: they stay together, in sight, under the old folder's name.
        for attempt in 1...1000 {
            let name = attempt == 1 ? legacyContentName : "\(legacyContentName) \(attempt)"
            if renameatx_np(AT_FDCWD, staging.path, AT_FDCWD, mount.appendingPathComponent(name).path, UInt32(RENAME_EXCL)) == 0 { return }
            guard errno == EEXIST || errno == ENOTEMPTY else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        throw SecureFolderDiskError.verificationFailed
    }

    /// The package now says the content is at the root: the mark inside the image goes.
    static func legacyMoveFinished(at mount: URL) {
        _ = unlink(mount.appendingPathComponent(legacyDoneName).path)
    }

    private static func fileStat(_ url: URL) throws -> stat {
        var value = stat()
        guard lstat(url.path, &value) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return value
    }

    private static func moveExclusively(_ from: URL, _ to: URL) throws {
        if renameatx_np(AT_FDCWD, from.path, AT_FDCWD, to.path, UInt32(RENAME_EXCL)) == 0 { return }
        guard errno == ENOTSUP || errno == EOPNOTSUPP || errno == EINVAL else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        // exFAT has atomic mkdir and ordinary rename, but lacks RENAME_EXCL.
        // Rename onto our exclusively reserved empty directory, never onto another user's item.
        guard mkdir(to.path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let reservation = try fileStat(to)
        if rename(from.path, to.path) != 0 {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            if let current = try? fileStat(to), current.st_ino == reservation.st_ino, current.st_dev == reservation.st_dev {
                _ = rmdir(to.path)
            }
            throw POSIXError(code)
        }
    }

    @discardableResult
    private static func run(_ executable: String, _ arguments: [String], secret: Data? = nil, cancellable: Bool = false,
                            capturing: Bool = false) throws -> Data {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        let output = capturing ? Pipe() : nil
        task.standardOutput = output ?? FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        let input = Pipe()
        task.standardInput = input
        try task.run()
        if let secret {
            // stdinpass consumes a single NUL-terminated UTF-8 password.
            try input.fileHandleForWriting.write(contentsOf: Data(secret.base64EncodedString().utf8) + Data([0]))
        }
        try input.fileHandleForWriting.close()
        if cancellable {
            while task.isRunning {
                if Task.isCancelled {
                    task.terminate()
                    task.waitUntilExit()
                    throw CancellationError()
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        // Read to the end before waiting: a full pipe would hold the tool back.
        let captured = output?.fileHandleForReading.readDataToEndOfFile() ?? Data()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw SecureFolderDiskError.diskUtilityFailed(task.terminationStatus) }
        return captured
    }
}
