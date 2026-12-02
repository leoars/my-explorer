// SPDX-License-Identifier: Apache-2.0
import Foundation
import CryptoKit
import XCTest
@testable import ExplorerCore

/// Exercises the public service on a disposable, separately mounted exFAT filesystem.
/// All mountpoints, source data, credentials and disk images belong to this fixture.
final class SecureFolderVolumeTests: XCTestCase {
    @MainActor
    func testProtectionAndMasterRecoveryAcrossExternalVolumeReconnect() async throws {
        let files = FileManager.default
        let fixture = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("secure-folder-volume-" + UUID().uuidString)
        try files.createDirectory(at: fixture, withIntermediateDirectories: false)
        let volume = fixture.appendingPathComponent("volume")
        let image = fixture.appendingPathComponent("external.sparseimage")
        let config = fixture.appendingPathComponent("settings")
        try files.createDirectory(at: volume, withIntermediateDirectories: false)
        try files.createDirectory(at: config, withIntermediateDirectories: false)
        var service = SecureFolderService(directory: config)
        var attached = false

        do {
            try diskImage(["create", "-size", "512m", "-fs", "ExFAT", "-type", "SPARSE",
                           "-volname", "VaultTest", image.path])
            let attach = ["attach", "-nobrowse", "-noautoopen", "-mountpoint", volume.path, image.path]
            try diskImage(attach)
            attached = true

            let source = volume.appendingPathComponent("Research")
            try files.createDirectory(at: source.appendingPathComponent("empty"), withIntermediateDirectories: true)
            let filename = "confidential-" + UUID().uuidString + ".txt"
            let content = Data(UUID().uuidString.utf8)
            try content.write(to: source.appendingPathComponent(filename))

            try await service.configureMasterPassword(current: nil, new: "master-one")
            let external = try await service.protect(source, password: "folder-one", masterPassword: "master-one")
            XCTAssertTrue(SecureFolderService.isVault(external))
            XCTAssertFalse(files.fileExists(atPath: source.path))
            XCTAssertFalse(try files.subpathsOfDirectory(atPath: external.path).contains { $0.contains(filename) })
            // hdiutil is refused a mount point on a volume without owners (exFAT, FAT): the image
            // is attached without mounting and its volume mounted there by hand. The folder opens
            // in its own place, and locking leaves neither a mount nor an attached image.
            let inPlace = try await service.unlock(external, password: "folder-one")
            XCTAssertEqual(inPlace.pathComponents.suffix(2), source.pathComponents.suffix(2))
            XCTAssertEqual(try Data(contentsOf: inPlace.appendingPathComponent(filename)), content)
            try Data("written on exFAT".utf8).write(to: inPlace.appendingPathComponent("added.txt"))
            XCTAssertFalse(SecureFolderDisk.attachedDevices(ofImageIn: external).isEmpty)
            try await service.lock(external)
            XCTAssertFalse(files.fileExists(atPath: source.path))
            XCTAssertTrue(SecureFolderDisk.attachedDevices(ofImageIn: external).isEmpty)
            XCTAssertTrue(try files.contentsOfDirectory(atPath: config.appendingPathComponent("MountPoints").path).isEmpty)
            // In use, it stays open until forced, there too.
            _ = try await service.unlock(external, password: "folder-one")
            XCTAssertEqual(try Data(contentsOf: inPlace.appendingPathComponent("added.txt")), Data("written on exFAT".utf8))
            let held = try FileHandle(forReadingFrom: inPlace.appendingPathComponent("added.txt"))
            do { try await service.lock(external); XCTFail("Locked with a file open") } catch SecureFolderDiskError.inUse {}
            try await service.lock(external, force: true)
            try? held.close()
            XCTAssertFalse(files.fileExists(atPath: source.path))
            XCTAssertTrue(SecureFolderDisk.attachedDevices(ofImageIn: external).isEmpty)
            // What a run that ended without locking left mounted there is cleaned up by the next.
            var interrupted: SecureFolderService? = SecureFolderService(directory: config)
            _ = try await interrupted?.unlock(external, password: "folder-one")
            interrupted = nil
            try await SecureFolderService(directory: config).lockAll()
            XCTAssertFalse(files.fileExists(atPath: source.path))
            XCTAssertTrue(SecureFolderDisk.attachedDevices(ofImageIn: external).isEmpty)
            XCTAssertTrue(try files.contentsOfDirectory(atPath: config.appendingPathComponent("MountPoints").path).isEmpty)
            print("exFAT leftovers beside the package:", try files.contentsOfDirectory(atPath: volume.path).sorted())
            let home = fixture.appendingPathComponent("home", isDirectory: true)
            try files.createDirectory(at: home, withIntermediateDirectories: false)
            let vault = home.appendingPathComponent(external.lastPathComponent, isDirectory: true)
            try files.moveItem(at: external, to: vault)
            let opened = home.appendingPathComponent("Research", isDirectory: true)
            let firstMount = try await service.unlock(vault, password: "folder-one")
            XCTAssertEqual(try Data(contentsOf: firstMount.appendingPathComponent(filename)), content)
            XCTAssertTrue(files.fileExists(atPath: firstMount.appendingPathComponent("empty").path))
            // Replacing credentials in a restored package must never reuse a mount from a different vault.
            let slot = vault.appendingPathComponent("credentials.json")
            let originalCredentials = try Data(contentsOf: slot)
            let other = try SecureFolderCredentials(id: UUID(), secret: Data([5]), password: "other-folder",
                                                    recoveryKey: SymmetricKey(size: .bits256))
            try JSONEncoder().encode(other).write(to: slot, options: .atomic)
            do {
                _ = try await service.unlock(vault, password: "other-folder")
                XCTFail("Reused a mount belonging to a different vault")
            } catch SecureFolderDiskError.sourceChanged {}
            try originalCredentials.write(to: slot, options: .atomic)
            // A second instance must leave live mounts alone, then recover them after their owner exits.
            let restarted = SecureFolderService(directory: config)
            try await restarted.lockAll()
            XCTAssertEqual(try Data(contentsOf: firstMount.appendingPathComponent(filename)), content)
            service = restarted
            try await restarted.lockAll()
            XCTAssertFalse(files.fileExists(atPath: firstMount.appendingPathComponent(filename).path))
            // The folder was open in its own place, and nothing is left of that.
            XCTAssertEqual(firstMount.pathComponents.suffix(2), opened.pathComponents.suffix(2))
            XCTAssertFalse(files.fileExists(atPath: opened.path))
            XCTAssertTrue(try files.contentsOfDirectory(atPath: config.appendingPathComponent("MountPoints").path).isEmpty)
            XCTAssertTrue(try files.contentsOfDirectory(atPath: config.appendingPathComponent("Mounts").path).isEmpty)

            try diskImage(["detach", volume.path])
            attached = false
            // No vault metadata is reachable while the master password rotates.
            try await restarted.configureMasterPassword(current: "master-one", new: "master-two")
            try diskImage(attach)
            attached = true

            let recovered = try await restarted.unlock(vault, password: "master-two")
            XCTAssertEqual(try Data(contentsOf: recovered.appendingPathComponent(filename)), content)
            try await restarted.lock(vault)
            try await restarted.resetPassword(vault, masterPassword: "master-two", newPassword: "folder-two")
            try await restarted.configureMasterPassword(current: "master-two", new: nil)
            do {
                _ = try await restarted.unlock(vault, password: "incorrect")
                XCTFail("Accepted an incorrect folder password")
            } catch CryptoKitError.authenticationFailure {}
            let finalMount = try await restarted.unlock(vault, password: "folder-two")
            XCTAssertEqual(try Data(contentsOf: finalMount.appendingPathComponent(filename)), content)
            try await restarted.lockAll()
            try diskImage(["detach", volume.path])
            attached = false
            try files.removeItem(at: fixture)
        } catch {
            // Keep the fixture when an unmount fails, rather than recursively deleting a live volume.
            try? await service.lockAll()
            if attached { try diskImage(["detach", volume.path]) }
            try files.removeItem(at: fixture)
            throw error
        }
    }

    private func diskImage(_ arguments: [String]) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        task.arguments = arguments
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        task.standardError = errors
        try task.run()
        let diagnostics = errors.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        if task.terminationStatus != 0 {
            throw NSError(domain: "SecureFolderVolumeFixture", code: Int(task.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: String(decoding: diagnostics, as: UTF8.self)])
        }
    }
}
