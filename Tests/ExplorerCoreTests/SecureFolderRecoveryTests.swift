// SPDX-License-Identifier: Apache-2.0
import CryptoKit
import XCTest
@testable import ExplorerCore

/// A forgotten master password: a new one, and the folders bound to it again, with no back door.
/// The folders here are only their credentials (no encrypted image is made or mounted).
final class SecureFolderRecoveryTests: XCTestCase {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vault-recovery-\(UUID())", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    /// A protected folder bound to no master yet (a key nobody has), opening with `password`.
    private func folder(_ name: String, in root: URL, password: String) throws -> URL {
        let vault = root.appendingPathComponent(name + ".myexplorervault", isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        let credentials = try SecureFolderCredentials(id: UUID(), secret: Data(repeating: 7, count: 32), password: password,
                                                      recoveryKey: SymmetricKey(size: .bits256))
        try JSONEncoder().encode(credentials).write(to: vault.appendingPathComponent("credentials.json"))
        return vault
    }
    private func bytes(_ vault: URL) throws -> Data { try Data(contentsOf: vault.appendingPathComponent("credentials.json")) }

    func testForgottenMasterAndRebinding() async throws {
        let base = try root(), config = base.appendingPathComponent("config", isDirectory: true)
        let service = SecureFolderService(directory: config)
        try await service.configureMasterPassword(current: nil, new: "antiga")
        let a = try folder("A", in: base, password: "senha A"), b = try folder("B", in: base, password: "senha B")
        // Found by a search: known, not yet known to open with the master.
        var known = await service.knownFolders(adding: [a, b])
        XCTAssertEqual(known.map(\.binding), [.unknown, .unknown])
        try await service.rebind(a, folderPassword: "senha A", masterPassword: "antiga")
        try await service.rebind(b, folderPassword: "senha B", masterPassword: "antiga")
        known = await service.knownFolders()
        XCTAssertEqual(known.map(\.binding), [.current, .current])

        // Forgotten: a new master; the folders still open with their own password, not with the new master.
        try await service.resetMasterPassword(new: "nova")
        let previous = await service.hasPreviousMaster
        XCTAssertTrue(previous)
        known = await service.knownFolders()
        XCTAssertEqual(known.map(\.binding), [.previousMaster, .previousMaster])
        var opens = await service.opensWithMaster(a, masterPassword: "nova")
        XCTAssertFalse(opens)
        opens = await service.opensWithMaster(a, masterPassword: "antiga")
        XCTAssertFalse(opens, "the old master is not the current one")

        // A wrong folder password changes nothing, byte for byte.
        let before = try bytes(a)
        do { try await service.rebind(a, folderPassword: "errada", masterPassword: "nova"); XCTFail() } catch {}
        XCTAssertEqual(try bytes(a), before)
        do { try await service.rebind(a, folderPassword: "senha A", masterPassword: "errada"); XCTFail() } catch {}
        XCTAssertEqual(try bytes(a), before)

        // The right one: the new master opens it; its own password still does.
        try await service.rebind(a, folderPassword: "senha A", masterPassword: "nova")
        opens = await service.opensWithMaster(a, masterPassword: "nova")
        XCTAssertTrue(opens)
        let credentials = try JSONDecoder().decode(SecureFolderCredentials.self, from: try bytes(a))
        XCTAssertEqual(try credentials.secret(password: "senha A"), Data(repeating: 7, count: 32))
        known = await service.knownFolders()
        XCTAssertEqual(known.map(\.binding), [.current, .previousMaster])
        var kept = await service.hasPreviousMaster
        XCTAssertTrue(kept, "B still needs the old master")

        // The old master remembered: B too, with no folder password; the old master then goes.
        do { _ = try await service.rebindAll(previousMasterPassword: "errada", masterPassword: "nova"); XCTFail() } catch {}
        let count = try await service.rebindAll(previousMasterPassword: "antiga", masterPassword: "nova")
        XCTAssertEqual(count, 1)
        known = await service.knownFolders()
        XCTAssertEqual(known.map(\.binding), [.current, .current])
        kept = await service.hasPreviousMaster
        XCTAssertFalse(kept)
        let bCredentials = try JSONDecoder().decode(SecureFolderCredentials.self, from: try bytes(b))
        XCTAssertEqual(try bCredentials.secret(password: "senha B"), Data(repeating: 7, count: 32))
    }

    func testResetWithoutFoldersAsksNothingAndKeepsNothing() async throws {
        let config = try root().appendingPathComponent("config", isDirectory: true)
        let service = SecureFolderService(directory: config)
        try await service.resetMasterPassword(new: "primeira")
        try await service.configureMasterPassword(current: "primeira", new: "segunda")
        try await service.resetMasterPassword(new: "terceira")
        let kept = await service.hasPreviousMaster
        XCTAssertFalse(kept, "no folder needs the old one")
        let has = await service.hasMasterPassword
        XCTAssertTrue(has)
        do { try await service.configureMasterPassword(current: "segunda", new: "x"); XCTFail() } catch {}
        try await service.configureMasterPassword(current: "terceira", new: "quarta")
    }

    func testMovedAndMissingFolders() async throws {
        let base = try root(), config = base.appendingPathComponent("config", isDirectory: true)
        let service = SecureFolderService(directory: config)
        try await service.configureMasterPassword(current: nil, new: "m")
        let a = try folder("A", in: base, password: "p")
        try await service.rebind(a, folderPassword: "p", masterPassword: "m")
        // Moved: found by its bookmark, and noted where it is now.
        let moved = base.appendingPathComponent("Outro nome.myexplorervault", isDirectory: true)
        try FileManager.default.moveItem(at: a, to: moved)
        var known = await service.knownFolders()
        XCTAssertEqual(known.first?.url.standardizedFileURL.path, moved.standardizedFileURL.path)
        XCTAssertEqual(known.first?.binding, .current)
        // Gone: missing, and forgotten on request.
        try FileManager.default.removeItem(at: moved)
        known = await service.knownFolders()
        XCTAssertEqual(known.map(\.binding), [.missing])
        try await service.forgetFolder(known[0].id)
        known = await service.knownFolders()
        XCTAssertTrue(known.isEmpty)
        // Kept in a file of its own, with no secret in it.
        let registry = try String(contentsOf: config.appendingPathComponent("vaults.json"), encoding: .utf8)
        XCTAssertFalse(registry.contains("ciphertext") || registry.contains("salt"))
    }
}
