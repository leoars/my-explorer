// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import ExplorerCore

/// A protected folder opens where it always was: `Parent/Name`, beside `Parent/Name.myexplorervault`.
/// Every folder, image and setting here belongs to a disposable fixture.
final class SecureFolderInPlaceTests: XCTestCase {
    private let fm = FileManager.default

    private struct Fixture {
        let root: URL, parent: URL, config: URL, vault: URL, folder: URL
    }

    private func fixture(_ service: SecureFolderService, name: String = "Fotos") async throws -> Fixture {
        // The account's own temporary folder: /tmp would give the items a group ditto cannot keep.
        let root = fm.temporaryDirectory.appendingPathComponent("secure-folder-in-place-" + UUID().uuidString)
        let parent = root.appendingPathComponent("Pai", isDirectory: true)
        let folder = parent.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: folder.appendingPathComponent("Viagem"), withIntermediateDirectories: true)
        try Data("praia".utf8).write(to: folder.appendingPathComponent("Viagem/praia.txt"))
        try Data("nota".utf8).write(to: folder.appendingPathComponent("nota.txt"))
        try await service.configureMasterPassword(current: nil, new: "mestra")
        let vault = try await service.protect(folder, password: "senha", masterPassword: "mestra")
        return Fixture(root: root, parent: parent, config: root.appendingPathComponent("Ajustes"), vault: vault, folder: folder)
    }

    private func settings() -> URL {
        fm.temporaryDirectory.appendingPathComponent("secure-folder-settings-" + UUID().uuidString)
    }

    /// Never removes a fixture that still has a volume mounted in it.
    private func discard(_ fixture: Fixture, _ services: [SecureFolderService], settings: URL) async {
        for service in services { try? await service.lockAll() }
        var parent = stat(), child = stat()
        for name in (try? fm.contentsOfDirectory(atPath: fixture.parent.path)) ?? [] {
            guard lstat(fixture.parent.path, &parent) == 0, lstat(fixture.parent.appendingPathComponent(name).path, &child) == 0,
                  child.st_dev == parent.st_dev else { XCTFail("A volume is still mounted in the fixture: \(name)"); return }
        }
        try? fm.removeItem(at: fixture.root)
        try? fm.removeItem(at: settings)
    }

    private func names(_ url: URL) throws -> Set<String> {
        Set(try fm.contentsOfDirectory(atPath: url.path)).subtracting([".fseventsd", ".DS_Store", ".Trashes"])
    }

    func testOpensInPlaceWithOneRowAndLocksClean() async throws {
        let config = settings()
        let service = SecureFolderService(directory: config)
        let f = try await fixture(service)
        do {
            XCTAssertEqual(f.vault.lastPathComponent, "Fotos.myexplorervault")
            XCTAssertFalse(fm.fileExists(atPath: f.folder.path))
            var rows = try await DirectoryReader().entries(at: f.parent, showHidden: true)
            XCTAssertEqual(rows.map(\.name), ["Fotos.myexplorervault"])
            XCTAssertTrue(rows[0].isLockedSecureFolder)
            XCTAssertFalse(rows[0].canNavigate)
            XCTAssertEqual(rows[0].displayName(showExtensions: true), "Fotos")
            XCTAssertEqual(rows[0].editableName, "Fotos")
            XCTAssertEqual(rows[0].fileName(forTypedName: "Imagens"), "Imagens.myexplorervault")

            // While the image is being attached the mount point is already there: every listing
            // taken meanwhile still has one row, the package first and then the folder.
            let vault = f.vault, parent = f.parent
            let opening = Task { try await service.unlock(vault, password: "senha") }
            var seen: [[String]] = [], sawMountPoint = false
            while SecureFolderMounts.shared.mountPoint(ofVault: vault) == nil, !opening.isCancelled, seen.count < 100_000 {
                let before = fm.fileExists(atPath: f.folder.path)
                let listed = try await DirectoryReader().entries(at: parent, showHidden: true).map(\.name)
                if before, SecureFolderMounts.shared.mountPoint(ofVault: vault) == nil { sawMountPoint = true }
                if seen.last != listed { seen.append(listed) }
                await Task.yield()
            }
            let opened = try await opening.value
            XCTAssertTrue(seen.allSatisfy { $0 == ["Fotos.myexplorervault"] || $0 == ["Fotos"] }, "\(seen)")
            XCTAssertTrue(sawMountPoint, "No listing was taken while the mount point waited for the image")
            XCTAssertEqual(opened.path, f.folder.path)
            // The content is the folder itself, with no "Files" in between.
            XCTAssertEqual(try names(opened), ["Viagem", "nota.txt"])
            XCTAssertEqual(try Data(contentsOf: opened.appendingPathComponent("Viagem/praia.txt")), Data("praia".utf8))
            XCTAssertTrue(SecureFolderService.isInsideOpenFolder(opened.appendingPathComponent("Viagem")))
            XCTAssertTrue(SecureFolderService.holdsOpenFolder(f.parent))
            XCTAssertEqual(SecureFolderMounts.shared.mountPoint(ofVault: f.vault)?.path, f.folder.path)

            // One row: the folder, open; its package is not listed beside it.
            rows = try await DirectoryReader().entries(at: f.parent, showHidden: true)
            XCTAssertEqual(rows.map(\.name), ["Fotos"])
            XCTAssertTrue(rows[0].isOpenSecureFolder)
            XCTAssertTrue(rows[0].canNavigate)
            XCTAssertEqual(rows[0].secureFolderURL?.path, f.vault.path)
            XCTAssertEqual(rows[0].renamed(to: "Imagens").secureFolderURL?.lastPathComponent, "Imagens.myexplorervault")
            let inside = try await DirectoryReader().entries(at: opened, showHidden: false)
            XCTAssertFalse(inside.contains { $0.secureFolderURL != nil })

            // Asked again while open: the same place, mounted once.
            let again = try await service.unlock(f.vault, password: "mestra")
            XCTAssertEqual(again.path, opened.path)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: config.appendingPathComponent("MountPoints").path).filter { $0.hasSuffix(".json") }.count, 1)

            // The folder, and what holds it, is not carried away while open.
            XCTAssertThrowsError(try LocalTransferRecovery.assertExportable(opened))
            XCTAssertThrowsError(try LocalTransferRecovery.assertExportable(f.parent))
            XCTAssertNoThrow(try LocalTransferRecovery.assertExportable(opened.appendingPathComponent("nota.txt")))

            try Data("nova".utf8).write(to: opened.appendingPathComponent("nova.txt"))
            let locked = try await service.lock(f.vault)
            XCTAssertEqual(locked.path, f.vault.path)
            XCTAssertFalse(fm.fileExists(atPath: f.folder.path))
            XCTAssertFalse(SecureFolderService.isInsideOpenFolder(opened))
            XCTAssertFalse(SecureFolderService.holdsOpenFolder(f.parent))
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: f.parent.path), ["Fotos.myexplorervault"])
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: config.appendingPathComponent("MountPoints").path).isEmpty)
            let reopened = try await service.unlock(f.vault, password: "senha")
            XCTAssertEqual(try Data(contentsOf: reopened.appendingPathComponent("nova.txt")), Data("nova".utf8))
        } catch { await discard(f, [service], settings: config); throw error }
        await discard(f, [service], settings: config)
    }

    func testNeverMountsOverAnExistingName() async throws {
        let config = settings()
        let service = SecureFolderService(directory: config)
        let f = try await fixture(service)
        do {
            // A folder with content, an empty folder and a file: none is the app's to mount over.
            try fm.createDirectory(at: f.folder, withIntermediateDirectories: false)
            try Data("meu".utf8).write(to: f.folder.appendingPathComponent("meu.txt"))
            for attempt in 0..<3 {
                do {
                    _ = try await service.unlock(f.vault, password: "senha")
                    XCTFail("Mounted over an existing item (\(attempt))")
                } catch SecureFolderDiskError.nameTaken(let url) { XCTAssertEqual(url.path, f.folder.path) }
                XCTAssertNil(SecureFolderMounts.shared.mountPoint(ofVault: f.vault))
                XCTAssertTrue(try fm.contentsOfDirectory(atPath: config.appendingPathComponent("MountPoints").path).isEmpty)
                if attempt == 0 {
                    XCTAssertEqual(try Data(contentsOf: f.folder.appendingPathComponent("meu.txt")), Data("meu".utf8))
                    try fm.removeItem(at: f.folder.appendingPathComponent("meu.txt"))
                } else if attempt == 1 {
                    XCTAssertEqual(try fm.contentsOfDirectory(atPath: f.folder.path), [])
                    try fm.removeItem(at: f.folder)
                    try Data("arquivo".utf8).write(to: f.folder)
                } else {
                    XCTAssertEqual(try Data(contentsOf: f.folder), Data("arquivo".utf8))
                    try fm.removeItem(at: f.folder)
                }
            }
            // The parent refuses a new folder: said as such, and nothing is mounted elsewhere.
            XCTAssertEqual(chmod(f.parent.path, 0o500), 0)
            do {
                _ = try await service.unlock(f.vault, password: "senha")
                XCTFail("Opened without a place for the folder")
            } catch SecureFolderDiskError.mountPointDenied(let url) { XCTAssertEqual(url.path, f.folder.path) }
            XCTAssertEqual(chmod(f.parent.path, 0o700), 0)
            let allowed = try await service.unlock(f.vault, password: "senha")
            XCTAssertEqual(allowed.path, f.folder.path)
        } catch { _ = chmod(f.parent.path, 0o700); await discard(f, [service], settings: config); throw error }
        await discard(f, [service], settings: config)
    }

    func testRenameWhileOpenFromTheAppAndFromOutside() async throws {
        let config = settings()
        let service = SecureFolderService(directory: config)
        let f = try await fixture(service)
        do {
            _ = try await service.unlock(f.vault, password: "senha")
            // A name in use, by a folder or by another package, changes nothing.
            try fm.createDirectory(at: f.parent.appendingPathComponent("Ocupada"), withIntermediateDirectories: false)
            try fm.createDirectory(at: f.parent.appendingPathComponent("Outra.myexplorervault"), withIntermediateDirectories: false)
            for name in ["Ocupada", "Outra", "", "a/b", "Nome.myexplorervault"] {
                do { _ = try await service.rename(f.vault, to: name); XCTFail("Renamed to \(name)") } catch {}
            }
            XCTAssertEqual(try names(f.parent), ["Fotos", "Fotos.myexplorervault", "Ocupada", "Outra.myexplorervault"])

            let renamed = try await service.rename(f.vault, to: "Imagens")
            XCTAssertEqual(renamed.vault.lastPathComponent, "Imagens.myexplorervault")
            XCTAssertEqual(renamed.folder.lastPathComponent, "Imagens")
            XCTAssertEqual(try names(f.parent), ["Imagens", "Imagens.myexplorervault", "Ocupada", "Outra.myexplorervault"])
            XCTAssertEqual(try Data(contentsOf: renamed.folder.appendingPathComponent("nota.txt")), Data("nota".utf8))
            XCTAssertNil(SecureFolderMounts.shared.mountPoint(ofVault: f.vault))
            XCTAssertEqual(SecureFolderMounts.shared.mountPoint(ofVault: renamed.vault)?.path, renamed.folder.path)
            XCTAssertFalse(SecureFolderService.isInsideOpenFolder(f.folder))
            let same = try await service.unlock(renamed.vault, password: "senha")
            XCTAssertEqual(same.path, renamed.folder.path)
            let known = await service.knownFolders().map(\.url.lastPathComponent)
            XCTAssertEqual(known, ["Imagens.myexplorervault"])

            // Renamed from outside the app (as the Finder would): the package follows when locked.
            let outside = f.parent.appendingPathComponent("Retratos", isDirectory: true)
            XCTAssertEqual(Darwin.rename(renamed.folder.path, outside.path), 0)
            try Data("fora".utf8).write(to: outside.appendingPathComponent("fora.txt"))
            // Until then the list still shows one row, the folder under its new name, known as open.
            let rows = try await DirectoryReader().entries(at: f.parent, showHidden: false)
            XCTAssertEqual(rows.map(\.name), ["Ocupada", "Outra.myexplorervault", "Retratos"])
            XCTAssertTrue(rows[2].isOpenSecureFolder)
            XCTAssertTrue(SecureFolderService.isInsideOpenFolder(outside.appendingPathComponent("fora.txt")))
            XCTAssertFalse(SecureFolderService.isInsideOpenFolder(renamed.folder))
            let locked = try await service.lock(renamed.vault)
            XCTAssertEqual(locked.lastPathComponent, "Retratos.myexplorervault")
            XCTAssertEqual(try names(f.parent), ["Ocupada", "Outra.myexplorervault", "Retratos.myexplorervault"])
            let reopened = try await service.unlock(locked, password: "senha")
            XCTAssertEqual(reopened.lastPathComponent, "Retratos")
            XCTAssertEqual(try Data(contentsOf: reopened.appendingPathComponent("fora.txt")), Data("fora".utf8))

            // The new name taken by another package: the package keeps its own.
            XCTAssertEqual(Darwin.rename(reopened.path, f.parent.appendingPathComponent("Outra").path), 0)
            let kept = try await service.lock(locked)
            XCTAssertEqual(kept.lastPathComponent, "Retratos.myexplorervault")
            XCTAssertEqual(try names(f.parent), ["Ocupada", "Outra.myexplorervault", "Retratos.myexplorervault"])
        } catch { await discard(f, [service], settings: config); throw error }
        await discard(f, [service], settings: config)
    }

    /// Rewrites the folder as the versions before made it: the content under "Files" in the image,
    /// and credentials that say nothing of the layout.
    private func makeLegacy(_ f: Fixture, secretPassword: String, service: SecureFolderService,
                            prepare: (URL) throws -> Void) async throws {
        let opened = try await service.unlock(f.vault, password: secretPassword)
        let legacy = opened.appendingPathComponent("Files")
        let items = try names(opened)
        try fm.createDirectory(at: legacy, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o750])
        for name in items { try fm.moveItem(at: opened.appendingPathComponent(name), to: legacy.appendingPathComponent(name)) }
        try prepare(opened)
        try await service.lock(f.vault)
        let slot = f.vault.appendingPathComponent("credentials.json")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: slot)) as? [String: Any])
        XCTAssertNotNil(object.removeValue(forKey: "contentAtRoot"))
        try JSONSerialization.data(withJSONObject: object).write(to: slot, options: .atomic)
    }

    func testLegacyContentMovesToTheRootOnceAndReplacesNothing() async throws {
        let config = settings()
        let service = SecureFolderService(directory: config)
        let f = try await fixture(service)
        do {
            try await makeLegacy(f, secretPassword: "senha", service: service) { root in
                // The person's own "Files" inside the folder, and a name the root already has.
                try self.fm.createDirectory(at: root.appendingPathComponent("Files/Files"), withIntermediateDirectories: false)
                try Data("dentro".utf8).write(to: root.appendingPathComponent("Files/Files/dentro.txt"))
                try Data("da pasta".utf8).write(to: root.appendingPathComponent("Files/repetido"))
                try Data("da raiz".utf8).write(to: root.appendingPathComponent("repetido"))
            }
            let opened = try await service.unlock(f.vault, password: "senha")
            XCTAssertEqual(try names(opened), ["Viagem", "nota.txt", "Files", "Files 2", "repetido"])
            XCTAssertEqual(try Data(contentsOf: opened.appendingPathComponent("Viagem/praia.txt")), Data("praia".utf8))
            XCTAssertEqual(try Data(contentsOf: opened.appendingPathComponent("Files/dentro.txt")), Data("dentro".utf8))
            // Never replaced: the root keeps its item, the folder's stays in sight beside it.
            XCTAssertEqual(try Data(contentsOf: opened.appendingPathComponent("repetido")), Data("da raiz".utf8))
            XCTAssertEqual(try Data(contentsOf: opened.appendingPathComponent("Files 2/repetido")), Data("da pasta".utf8))
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: opened.path).filter { $0.hasPrefix(".myexplorer") }, [])
            var info = stat()
            XCTAssertEqual(lstat(opened.path, &info), 0)
            XCTAssertEqual(info.st_mode & 0o7777, 0o750)
            try await service.lock(f.vault)
            // Once: the person's "Files" is not taken for the old layout again.
            let again = try await service.unlock(f.vault, password: "senha")
            XCTAssertEqual(try names(again), ["Viagem", "nota.txt", "Files", "Files 2", "repetido"])
            XCTAssertEqual(try Data(contentsOf: again.appendingPathComponent("Files/dentro.txt")), Data("dentro".utf8))
            // A password reset keeps the note of the layout.
            try await service.lock(f.vault)
            try await service.resetPassword(f.vault, masterPassword: "mestra", newPassword: "outra")
            let afterReset = try await service.unlock(f.vault, password: "outra")
            XCTAssertEqual(try names(afterReset), ["Viagem", "nota.txt", "Files", "Files 2", "repetido"])
        } catch { await discard(f, [service], settings: config); throw error }
        await discard(f, [service], settings: config)
    }

    func testInterruptedLegacyMoveResumes() async throws {
        let config = settings()
        let service = SecureFolderService(directory: config)
        let f = try await fixture(service)
        do {
            // Interrupted after the first rename and one item: the rest waits under the staging name.
            try await makeLegacy(f, secretPassword: "senha", service: service) { root in
                try self.fm.createDirectory(at: root.appendingPathComponent("Files/Files"), withIntermediateDirectories: false)
                try self.fm.moveItem(at: root.appendingPathComponent("Files"), to: root.appendingPathComponent(".myexplorer-legacy-files"))
                try self.fm.moveItem(at: root.appendingPathComponent(".myexplorer-legacy-files/nota.txt"), to: root.appendingPathComponent("nota.txt"))
            }
            var opened = try await service.unlock(f.vault, password: "senha")
            XCTAssertEqual(try names(opened), ["Viagem", "nota.txt", "Files"])
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: opened.appendingPathComponent("Files").path), [])
            try await service.lock(f.vault)

            // Interrupted after everything moved, before the package said so: the mark inside the
            // image keeps the person's "Files" at the root from being taken for the old layout.
            let slot = f.vault.appendingPathComponent("credentials.json")
            let secret = try JSONDecoder().decode(SecureFolderCredentials.self, from: Data(contentsOf: slot)).secret(password: "senha")
            let direct = f.root.appendingPathComponent("Direto", isDirectory: true)
            try fm.createDirectory(at: direct, withIntermediateDirectories: false)
            try SecureFolderDisk.mount(in: f.vault, secret: secret, at: direct)
            do {
                try Data("fica".utf8).write(to: direct.appendingPathComponent("Files/fica.txt"))
                try Data().write(to: direct.appendingPathComponent(".myexplorer-root-layout"))
            } catch { try SecureFolderDisk.unmount(direct); throw error }
            try SecureFolderDisk.unmount(direct)
            try fm.removeItem(at: direct)
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: slot)) as? [String: Any])
            XCTAssertEqual(object.removeValue(forKey: "contentAtRoot") as? Bool, true)
            try JSONSerialization.data(withJSONObject: object).write(to: slot, options: .atomic)
            opened = try await service.unlock(f.vault, password: "senha")
            XCTAssertEqual(try names(opened), ["Viagem", "nota.txt", "Files"])
            XCTAssertEqual(try Data(contentsOf: opened.appendingPathComponent("Files/fica.txt")), Data("fica".utf8))
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: opened.path).filter { $0.hasPrefix(".myexplorer") }, [])
            let noted = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: slot)) as? [String: Any])
            XCTAssertEqual(noted["contentAtRoot"] as? Bool, true)
        } catch { await discard(f, [service], settings: config); throw error }
        await discard(f, [service], settings: config)
    }

    func testCleansUpAfterAnInterruptedRun() async throws {
        let config = settings()
        var interrupted: SecureFolderService? = SecureFolderService(directory: config)
        let f = try await fixture(interrupted!)
        let next = SecureFolderService(directory: config)
        do {
            let opened = try await interrupted!.unlock(f.vault, password: "senha")
            // Another run of the app leaves a folder open in a live one alone.
            try await next.lockAll()
            XCTAssertEqual(try Data(contentsOf: opened.appendingPathComponent("nota.txt")), Data("nota".utf8))
            // The run ends without locking (its lease is let go): the next one unmounts what it
            // left and removes the mount point.
            interrupted = nil
            let records = config.appendingPathComponent("MountPoints")
            // Mount points noted and never mounted: an empty one goes, one with content stays.
            let empty = f.parent.appendingPathComponent("Vazia"), kept = f.parent.appendingPathComponent("Com conteúdo")
            try fm.createDirectory(at: empty, withIntermediateDirectories: false)
            try fm.createDirectory(at: kept, withIntermediateDirectories: false)
            try Data("meu".utf8).write(to: kept.appendingPathComponent("meu.txt"))
            for place in [empty, kept] {
                let note = SecureFolderService.MountRecord(vault: place.path + ".myexplorervault", mountPoint: place.path, device: nil)
                try JSONEncoder().encode(note).write(to: records.appendingPathComponent(UUID().uuidString + ".json"))
            }
            try await next.lockAll()
            XCTAssertEqual(try names(f.parent), ["Fotos.myexplorervault", "Com conteúdo"])
            XCTAssertEqual(try Data(contentsOf: kept.appendingPathComponent("meu.txt")), Data("meu".utf8))
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: records.path).isEmpty)
            XCTAssertFalse(SecureFolderService.isInsideOpenFolder(opened))

            // An empty mount point left behind and still noted is taken again by the next opening.
            try fm.createDirectory(at: f.folder, withIntermediateDirectories: false)
            let note = SecureFolderService.MountRecord(vault: f.vault.path, mountPoint: f.folder.path, device: nil)
            try JSONEncoder().encode(note).write(to: records.appendingPathComponent(UUID().uuidString + ".json"))
            let retaken = try await next.unlock(f.vault, password: "senha")
            XCTAssertEqual(retaken.path, f.folder.path)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: records.path).filter { $0.hasSuffix(".json") }.count, 1)
        } catch { interrupted = nil; await discard(f, [next], settings: config); throw error }
        await discard(f, [next], settings: config)
    }

    /// What is deleted inside an open folder goes to the Trash of the folder's own volume, with
    /// its receipt: listed while the folder is open, gone from the list while it is locked.
    func testWhatIsDeletedInsideStaysInTheFoldersOwnTrash() async throws {
        let config = settings()
        let service = SecureFolderService(directory: config)
        let f = try await fixture(service)
        do {
            var opened = try await service.unlock(f.vault, password: "senha")
            let receipts = config.appendingPathComponent("TrashOrigins")
            let library = TrashLibrary(directory: receipts, roots: TrashLibrary.protectedRoots)
            let journal = LocalTransferService()
            let deletion = StorageDeletionService(clientFactory: { _ in throw CancellationError() }, trash: SystemStorageTrash(),
                                                  trashLibrary: library)
            let note = opened.appendingPathComponent("nota.txt"), trip = opened.appendingPathComponent("Viagem")
            // Searched as any folder while open; the package's own files are never a result.
            var search = ExplorerSearchSpec(folder: f.parent)
            search.scope = .walkFolder
            search.name = "praia"
            var found = try await search.walk()
            XCTAssertEqual(found.urls.map(\.lastPathComponent), ["praia.txt"])
            XCTAssertTrue(ExplorerSearchSpec.mayShow(note))
            XCTAssertFalse(ExplorerSearchSpec.mayShow(f.vault.appendingPathComponent("contents.sparsebundle/Info.plist")))
            XCTAssertNoThrow(try ItemPermissions.inspect(note))
            func delete() async throws {
                let plan = try await deletion.plan(sources: [note, trip], recursive: true)
                _ = try await deletion.execute(planID: plan.id, undoHistory: journal) { _ in true }
            }
            let place = f.folder.resolvingSymlinksInPath().path + "/"
            func listed() async throws -> [TrashEntry] {
                try await library.inventory().entries.filter { $0.location.resolvingSymlinksInPath().path.hasPrefix(place) }
            }
            try await delete()
            XCTAssertEqual(try names(opened), [])
            var entries = try await listed()
            XCTAssertEqual(Set(entries.map(\.name)), ["nota.txt", "Viagem"])
            XCTAssertEqual(Set(entries.compactMap { $0.original?.path }), [note.path, trip.path])
            // Their names are written nowhere outside the folder.
            XCTAssertFalse(fm.fileExists(atPath: receipts.path))

            _ = try await journal.undo()
            XCTAssertEqual(try names(opened), ["Viagem", "nota.txt"])
            XCTAssertEqual(try Data(contentsOf: trip.appendingPathComponent("praia.txt")), Data("praia".utf8))
            entries = try await listed()
            XCTAssertTrue(entries.isEmpty)

            // Locked: nothing of it is listed. Open again (another device number): listed, and put back.
            try await delete()
            _ = try await service.lock(f.vault)
            entries = try await listed()
            XCTAssertTrue(entries.isEmpty)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: f.parent.path), ["Fotos.myexplorervault"])
            found = try await search.walk()
            XCTAssertTrue(found.urls.isEmpty)
            opened = try await service.unlock(f.vault, password: "senha")
            entries = try await listed()
            XCTAssertEqual(Set(entries.compactMap { $0.original?.path }), [note.path, trip.path])
            for entry in entries { _ = try await library.restore(entry, into: nil, keepBoth: false) }
            XCTAssertEqual(try names(opened), ["Viagem", "nota.txt"])
            XCTAssertEqual(try Data(contentsOf: note), Data("nota".utf8))
            entries = try await listed()
            XCTAssertTrue(entries.isEmpty)
            _ = try await service.lock(f.vault)
        } catch { await discard(f, [service], settings: config); throw error }
        await discard(f, [service], settings: config)
    }
}
