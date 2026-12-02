// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import ExplorerCore

struct SecureFolderSettingsTests {
    @Test func disabledMasterRetainsItsIdentityAndRequiresAuthenticationToReactivate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = SecureFolderService(directory: root)
        #expect(await !service.hasMasterPassword)
        try await service.configureMasterPassword(current: nil, new: "original")
        #expect(await service.hasStoredMasterPassword)
        await #expect(throws: (any Error).self) {
            try await service.configureMasterPassword(current: "incorrect", new: nil)
        }
        #expect(await service.hasMasterPassword)
        try await service.configureMasterPassword(current: "original", new: nil)
        let reopened = SecureFolderService(directory: root)
        #expect(await !reopened.hasMasterPassword)
        #expect(await reopened.hasStoredMasterPassword)
        await #expect(throws: (any Error).self) {
            try await reopened.configureMasterPassword(current: nil, new: "new password")
        }
        try await reopened.configureMasterPassword(current: "original", new: "new password")
        #expect(await service.hasMasterPassword)
    }

    @Test func openFolderPathsAreExcludedFromStartupAndRestorableTabs() {
        let parent = URL(fileURLWithPath: "/private/tmp/secure-folder-registry-" + UUID().uuidString, isDirectory: true)
        let vault = parent.appendingPathComponent("Contas.myexplorervault", isDirectory: true)
        let folder = parent.appendingPathComponent("Contas", isDirectory: true)
        let inside = folder.appendingPathComponent("2026/private-name")
        #expect(!SecureFolderService.isInsideOpenFolder(inside))
        SecureFolderMounts.shared.add(vault: vault, mountPoint: folder)
        defer { SecureFolderMounts.shared.remove(vault: vault) }
        #expect(SecureFolderService.isInsideOpenFolder(inside))
        #expect(SecureFolderService.isInsideOpenFolder(folder))
        #expect(StartupPreferences.safeLocation(inside) == nil)
        #expect(!SecureFolderService.isInsideOpenFolder(parent))
        #expect(!SecureFolderService.isInsideOpenFolder(parent.appendingPathComponent("Contas 2")))
        // The folder, and whatever holds it, does not move while open.
        #expect(SecureFolderService.holdsOpenFolder(folder))
        #expect(SecureFolderService.holdsOpenFolder(parent))
        #expect(!SecureFolderService.holdsOpenFolder(inside))
        #expect(SecureFolderMounts.shared.mountPoint(ofVault: vault) == folder)
        #expect(SecureFolderMounts.shared.vault(ofMountPoint: folder) == vault)
        SecureFolderMounts.shared.remove(vault: vault)
        #expect(!SecureFolderService.isInsideOpenFolder(inside))
        #expect(!SecureFolderService.holdsOpenFolder(parent))
    }
}
