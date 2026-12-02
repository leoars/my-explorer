// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import ExplorerCore

/// Phase 3 of docs/PROTECTED-FOLDERS.md: the fingerprint (with a fake key store: never the
/// Secure Enclave, never a system prompt), the idle clock, a folder in use by another app, and a folder
/// above the open one renamed from outside. Every folder and image belongs to a disposable fixture.
final class SecureFolderComfortTests: XCTestCase {
    private let fm = FileManager.default

    private struct Fixture {
        let root: URL, parent: URL, config: URL, vault: URL, folder: URL
    }

    private func fixture(keys: SecureFolderKeyStoreFake? = nil) async throws -> (Fixture, SecureFolderService) {
        let root = fm.temporaryDirectory.appendingPathComponent("secure-folder-comfort-" + UUID().uuidString)
        let config = root.appendingPathComponent("Ajustes", isDirectory: true)
        let service = SecureFolderService(directory: config, keys: keys)
        let parent = root.appendingPathComponent("Acima/Pai", isDirectory: true)
        let folder = parent.appendingPathComponent("Fotos", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("nota".utf8).write(to: folder.appendingPathComponent("nota.txt"))
        try await service.configureMasterPassword(current: nil, new: "mestra")
        let vault = try await service.protect(folder, password: "senha", masterPassword: "mestra")
        return (Fixture(root: root, parent: parent, config: config, vault: vault, folder: folder), service)
    }

    /// Never removes a fixture that still has a volume mounted in it.
    private func discard(_ fixture: Fixture, _ service: SecureFolderService) async {
        try? await service.lockAll(force: true)
        let mounted = holdsMount(fixture.root)
        guard !mounted else { XCTFail("A volume is still mounted in the fixture"); return }
        try? fm.removeItem(at: fixture.root)
    }

    private nonisolated func holdsMount(_ root: URL) -> Bool {
        var top = stat()
        guard lstat(root.path, &top) == 0, let items = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return false }
        for case let url as URL in items {
            var info = stat()
            if lstat(url.path, &info) == 0, info.st_dev != top.st_dev { return true }
        }
        return false
    }

    private func identifier(_ vault: URL) throws -> UUID {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: vault.appendingPathComponent("credentials.json"))) as? [String: Any]
        return try XCTUnwrap(UUID(uuidString: object?["id"] as? String ?? ""))
    }

    // MARK: Touch ID

    func testFingerprintOpensOnlyWhatThePasswordPromptAllowed() async throws {
        let keys = SecureFolderKeyStoreFake()
        let (f, service) = try await fixture(keys: keys)
        do {
            let id = try identifier(f.vault)
            XCTAssertTrue(service.offersTouchID)
            // Nothing is kept until the box is checked and the password accepted.
            _ = try await service.unlock(f.vault, password: "senha")
            try await service.lock(f.vault)
            var kept = await service.keepsTouchID(f.vault)
            XCTAssertFalse(kept)
            var key = await service.touchIDKey(for: f.vault, reason: "abrir")
            XCTAssertNil(key)
            XCTAssertTrue(keys.asked.isEmpty)
            do {
                _ = try await service.unlock(f.vault, password: "errada", touchID: true)
                XCTFail("A wrong password opened the folder")
            } catch {}
            XCTAssertTrue(keys.keys.isEmpty)

            _ = try await service.unlock(f.vault, password: "senha", touchID: true)
            try await service.lock(f.vault)
            kept = await service.keepsTouchID(f.vault)
            XCTAssertTrue(kept)
            // One item, by the folder's id; what is kept is no password.
            XCTAssertEqual(Array(keys.keys.keys), [id])
            XCTAssertEqual(keys.keys[id]?.count, 32)
            XCTAssertNotEqual(keys.keys[id], Data("senha".utf8))

            // Cancelled: nothing opens, the key stays.
            keys.finger = .cancelled
            key = await service.touchIDKey(for: f.vault, reason: "abrir a pasta")
            XCTAssertNil(key)
            XCTAssertEqual(keys.asked, ["abrir a pasta"])
            XCTAssertFalse(fm.fileExists(atPath: f.folder.path))
            XCTAssertNotNil(keys.keys[id])

            // Accepted: the folder opens with no password.
            keys.finger = .accepted
            key = await service.touchIDKey(for: f.vault, reason: "abrir a pasta")
            let opened = try await service.unlock(f.vault, with: try XCTUnwrap(key))
            XCTAssertEqual(opened?.path, f.folder.path)
            XCTAssertEqual(try Data(contentsOf: f.folder.appendingPathComponent("nota.txt")), Data("nota".utf8))
            try await service.lock(f.vault)

            // nil leaves the item alone; the box unchecked removes it.
            _ = try await service.unlock(f.vault, password: "senha")
            try await service.lock(f.vault)
            XCTAssertNotNil(keys.keys[id])
            _ = try await service.unlock(f.vault, password: "senha", touchID: false)
            try await service.lock(f.vault)
            XCTAssertNil(keys.keys[id])
        } catch { await discard(f, service); throw error }
        await discard(f, service)
    }

    func testKeyIsForgottenWhenItStopsBeingTheWayIn() async throws {
        let keys = SecureFolderKeyStoreFake()
        let (f, service) = try await fixture(keys: keys)
        do {
            let id = try identifier(f.vault)
            func keep() async throws {
                _ = try await service.unlock(f.vault, password: "senha", touchID: true)
                try await service.lock(f.vault)
                XCTAssertNotNil(keys.keys[id])
            }
            // A password reset.
            try await keep()
            try await service.resetPassword(f.vault, masterPassword: "mestra", newPassword: "senha")
            XCTAssertNil(keys.keys[id])

            // A key that can no longer be read (the fingerprints changed).
            try await keep()
            keys.finger = .unreadable
            var key = await service.touchIDKey(for: f.vault, reason: "abrir")
            XCTAssertNil(key)
            XCTAssertNil(keys.keys[id])
            keys.finger = .accepted

            // A key that does not open the image: the folder stays locked and the key goes.
            try await keep()
            keys.keys[id] = Data(repeating: 7, count: 32)
            key = await service.touchIDKey(for: f.vault, reason: "abrir")
            let opened = try await service.unlock(f.vault, with: try XCTUnwrap(key))
            XCTAssertNil(opened)
            XCTAssertNil(keys.keys[id])
            XCTAssertFalse(fm.fileExists(atPath: f.folder.path))
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: f.config.appendingPathComponent("MountPoints").path).isEmpty)

            // The folder forgotten by the app.
            try await keep()
            try await service.forgetFolder(id)
            XCTAssertNil(keys.keys[id])

            // No fingerprint on this Mac (or no Secure Enclave): nothing is offered or kept.
            keys.isAvailable = false
            XCTAssertFalse(service.offersTouchID)
            _ = try await service.unlock(f.vault, password: "senha", touchID: true)
            try await service.lock(f.vault)
            XCTAssertTrue(keys.keys.isEmpty)
            let kept = await service.keepsTouchID(f.vault)
            XCTAssertFalse(kept)

            // A service with no key store at all behaves the same.
            let plain = SecureFolderService(directory: f.config)
            XCTAssertFalse(plain.offersTouchID)
        } catch { await discard(f, service); throw error }
        await discard(f, service)
    }

    // MARK: Idle and the forced lock

    func testIdleLockIsDueAfterTheChosenMinutesWithoutActivity() {
        var idle = SecureFolderIdleLock(now: 1_000)
        XCTAssertEqual(SecureFolderIdleLock.choices, [0, 5, 15, 30, 60])
        // Never, by default and for a value that is no choice.
        XCTAssertFalse(idle.isDue(at: 1_000_000, minutes: 0))
        XCTAssertFalse(idle.isDue(at: 1_000_000, minutes: 7))
        XCTAssertFalse(idle.isDue(at: 1_000 + 299, minutes: 5))
        XCTAssertTrue(idle.isDue(at: 1_000 + 300, minutes: 5))
        XCTAssertFalse(idle.isDue(at: 1_000 + 300, minutes: 15))
        // A key or a click starts the count again.
        idle.noteActivity(at: 1_290)
        XCTAssertFalse(idle.isDue(at: 1_300, minutes: 5))
        XCTAssertTrue(idle.isDue(at: 1_290 + 3_600, minutes: 60))
        // A clock that went back is no idle time.
        XCTAssertFalse(idle.isDue(at: 0, minutes: 5))
    }

    @MainActor
    func testIdleLockPreferenceKeepsOnlyTheChoices() throws {
        let name = "MyExplorer.Tests.Idle." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = BrowserViewPreferences(defaults: defaults)
        XCTAssertEqual(preferences.idleLockMinutes, 0)
        preferences.idleLockMinutes = 15
        XCTAssertEqual(BrowserViewPreferences(defaults: defaults).idleLockMinutes, 15)
        preferences.idleLockMinutes = 7
        XCTAssertEqual(preferences.idleLockMinutes, 0)
        defaults.set("x", forKey: BrowserViewPreferences.Keys.idleLockMinutes)
        XCTAssertEqual(preferences.idleLockMinutes, 0)
    }

    func testOnlyAManualLockAsksBeforeForcing() {
        let forced = SecureFolderLockReason.allCases.filter(\.forcesWithoutAsking)
        XCTAssertEqual(Set(forced), [.screenLocked, .sleep, .userSwitched, .idle, .quit])
        XCTAssertFalse(SecureFolderLockReason.manual.forcesWithoutAsking)
        XCTAssertFalse(SecureFolderLockReason.launch.forcesWithoutAsking)
    }

    func testFolderInUseStaysOpenUntilForced() async throws {
        let (f, service) = try await fixture()
        do {
            _ = try await service.unlock(f.vault, password: "senha")
            // Another app's open file, played by this process.
            var held: FileHandle? = try FileHandle(forReadingFrom: f.folder.appendingPathComponent("nota.txt"))
            do {
                try await service.lock(f.vault)
                XCTFail("Locked with a file open")
            } catch SecureFolderDiskError.inUse(let place) { XCTAssertEqual(place.lastPathComponent, "Fotos") }
            // Still open, and still known as open.
            XCTAssertEqual(try Data(contentsOf: f.folder.appendingPathComponent("nota.txt")), Data("nota".utf8))
            XCTAssertNotNil(SecureFolderMounts.shared.mountPoint(ofVault: f.vault))
            do { try await service.lockAll(); XCTFail("Lock All ignored a file open") } catch SecureFolderDiskError.inUse {}
            XCTAssertNotNil(SecureFolderMounts.shared.mountPoint(ofVault: f.vault))

            try await service.lock(f.vault, force: true)
            XCTAssertFalse(fm.fileExists(atPath: f.folder.path))
            XCTAssertNil(SecureFolderMounts.shared.mountPoint(ofVault: f.vault))
            XCTAssertTrue(SecureFolderDisk.attachedDevices(ofImageIn: f.vault).isEmpty)
            try? held?.close(); held = nil

            // Forced by Lock All too (the screen locked, the Mac going to sleep, quitting).
            _ = try await service.unlock(f.vault, password: "senha")
            held = try FileHandle(forReadingFrom: f.folder.appendingPathComponent("nota.txt"))
            try await service.lockAll(force: true)
            XCTAssertFalse(fm.fileExists(atPath: f.folder.path))
            try? held?.close()
            // Nothing was lost of what was saved.
            _ = try await service.unlock(f.vault, password: "senha")
            XCTAssertEqual(try Data(contentsOf: f.folder.appendingPathComponent("nota.txt")), Data("nota".utf8))
            try await service.lock(f.vault)
        } catch { await discard(f, service); throw error }
        await discard(f, service)
    }

    // MARK: A folder above renamed from outside

    func testMovedAncestorIsToldFromARenameOfTheFolderItself() {
        func url(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }
        // The folder's own name: the mount follows, nothing above moved.
        XCTAssertNil(SecureFolderMounts.movedAncestor(from: url("/a/b/Fotos"), to: url("/a/b/Fotos")))
        XCTAssertNil(SecureFolderMounts.movedAncestor(from: url("/a/b/Fotos"), to: url("/a/b/Imagens")))
        XCTAssertNil(SecureFolderMounts.movedAncestor(from: url("/private/tmp/b/Fotos"), to: url("/tmp/b/Fotos")))
        // The parent renamed, or a folder further up.
        var moved = SecureFolderMounts.movedAncestor(from: url("/a/b/Fotos"), to: url("/a/c/Fotos"))
        XCTAssertEqual(moved?.was.path, "/a/b"); XCTAssertEqual(moved?.now.path, "/a/c")
        moved = SecureFolderMounts.movedAncestor(from: url("/a/b/c/Fotos"), to: url("/a/x/c/Fotos"))
        XCTAssertEqual(moved?.was.path, "/a/b"); XCTAssertEqual(moved?.now.path, "/a/x")
        // Moved deeper, and renamed at the same time.
        moved = SecureFolderMounts.movedAncestor(from: url("/a/b/Fotos"), to: url("/a/b/c/Imagens"))
        XCTAssertNotNil(moved)
        moved = SecureFolderMounts.movedAncestor(from: url("/a/b/Fotos"), to: url("/z/Fotos"))
        XCTAssertEqual(moved?.was.path, "/a"); XCTAssertEqual(moved?.now.path, "/z")
    }

    func testFolderLocksAfterAFolderAboveWasRenamedOutsideTheApp() async throws {
        let (f, service) = try await fixture()
        do {
            _ = try await service.unlock(f.vault, password: "senha")
            // As the Finder would: the folder two levels above takes another name.
            let above = f.root.appendingPathComponent("Acima"), renamed = f.root.appendingPathComponent("Outro nome")
            try fm.moveItem(at: above, to: renamed)
            let folder = renamed.appendingPathComponent("Pai/Fotos"), vault = renamed.appendingPathComponent("Pai/Fotos.myexplorervault")
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("nota.txt")), Data("nota".utf8))

            // In use there, it is said to be in use (and not that it cannot be locked).
            var held: FileHandle? = try FileHandle(forReadingFrom: folder.appendingPathComponent("nota.txt"))
            do { try await service.lock(f.vault); XCTFail("Locked with a file open") } catch SecureFolderDiskError.inUse {}
            try? held?.close(); held = nil

            // hdiutil refuses this volume (16, with -force too); the app still locks it.
            try await service.lock(f.vault)
            XCTAssertFalse(fm.fileExists(atPath: folder.path))
            XCTAssertTrue(fm.fileExists(atPath: vault.path))
            XCTAssertNil(SecureFolderMounts.shared.mountPoint(ofVault: f.vault))
            XCTAssertTrue(SecureFolderDisk.attachedDevices(ofImageIn: vault).isEmpty)
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: f.config.appendingPathComponent("MountPoints").path).isEmpty)

            // Where it is now, it opens and locks as ever.
            let opened = try await service.unlock(vault, password: "senha")
            XCTAssertEqual(try Data(contentsOf: opened.appendingPathComponent("nota.txt")), Data("nota".utf8))
            try await service.lock(vault)
        } catch { await discard(f, service); throw error }
        await discard(f, service)
    }
}
