// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import ExplorerCore

struct SyncedFoldersTests {
    private func withHome(_ body: (URL) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("SyncedFolders-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try body(home)
    }
    @discardableResult private func folder(_ path: String, in home: URL) throws -> URL {
        let url = home.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func info(_ accounts: [String: Any], in home: URL) throws {
        try folder(".dropbox", in: home)
        try JSONSerialization.data(withJSONObject: accounts).write(to: home.appendingPathComponent(".dropbox/info.json"))
    }
    private func find(_ home: URL) -> [SyncedFolder] { SyncedFolder.Service.allCases.flatMap { SyncedFolders.find($0, home: home) } }
    private func paths(_ found: [SyncedFolder]) -> [String] { found.map { $0.url.resolvingSymlinksInPath().path } }
    private func path(_ url: URL) -> String { url.resolvingSymlinksInPath().path }

    @Test func nothingWithoutTheFolders() throws {
        try withHome { home in
            #expect(find(home).isEmpty)
            // A file by that name is not the folder; neither is what macOS set aside.
            try Data().write(to: home.appendingPathComponent("Dropbox"))
            try folder("Library/CloudStorage/Dropbox-Team (03-12-2026 11:31)", in: home)
            try folder("Library/CloudStorage/iCloudDrive-iCloudDrive (03-12-2026 11:31)", in: home)
            #expect(find(home).isEmpty)
        }
    }

    @Test func iCloudDriveComesFirst() throws {
        try withHome { home in
            let dropbox = try folder("Dropbox", in: home)
            let drive = try folder("Library/Mobile Documents/com~apple~CloudDocs", in: home)
            let found = find(home)
            #expect(found.map(\.title) == ["iCloud Drive", "Dropbox"])
            #expect(found.map(\.service) == [.iCloudDrive, .dropbox])
            #expect(paths(found) == [path(drive), path(dropbox)])
            #expect(SyncedFolders.title(for: drive) == "iCloud Drive" && SyncedFolders.title(for: dropbox) == nil)
            // In the list (Recent, Favorites) too, and only as the name shown.
            let entry = FolderShortcutGroup.entry(for: drive, missing: false)
            #expect(entry.displayName(showExtensions: true) == "iCloud Drive" && entry.name == "com~apple~CloudDocs")
        }
    }

    @Test func theAppSaysWhereItsFoldersAre() throws {
        try withHome { home in
            try folder("Dropbox", in: home)
            let personal = try folder("Disk/Dropbox (Personal)", in: home), team = try folder("Disk/Dropbox (Team)", in: home)
            try info(["personal": ["path": personal.path], "business": ["path": team.path]], in: home)
            let found = find(home)
            #expect(found.map(\.title) == ["Dropbox (Personal)", "Dropbox (Team)"])
            #expect(paths(found) == [path(personal), path(team)])
        }
    }

    @Test func aStaleOrDamagedFileFallsBackToTheUsualPlaces() throws {
        try withHome { home in
            let usual = try folder("Dropbox", in: home)
            try info(["personal": ["path": home.appendingPathComponent("Gone").path], "other": 3, "relative": ["path": "Dropbox"]], in: home)
            #expect(paths(find(home)) == [path(usual)])
            try Data("{".utf8).write(to: home.appendingPathComponent(".dropbox/info.json"))
            #expect(paths(find(home)) == [path(usual)])
        }
    }

    @Test func aLinkToTheFolderInCloudStorageIsTheSameFolder() throws {
        try withHome { home in
            let real = try folder("Library/CloudStorage/Dropbox", in: home)
            let link = home.appendingPathComponent("Dropbox")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
            #expect(paths(find(home)) == [path(real)])
            // Told by the app through the link: the folder itself, which the tree can open.
            try info(["personal": ["path": link.path]], in: home)
            let found = find(home)
            #expect(found.count == 1 && found[0].url.path.hasSuffix("/Library/CloudStorage/Dropbox"))
        }
    }
}
