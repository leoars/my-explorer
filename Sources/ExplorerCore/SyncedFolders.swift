// SPDX-License-Identifier: Apache-2.0
import Foundation

/// A folder of this Mac that a cloud service keeps in sync: iCloud Drive, or the folder of the
/// Dropbox app. An ordinary folder for everything else; only where it is has to be found out.
public struct SyncedFolder: Equatable, Sendable {
    public enum Service: String, CaseIterable, Sendable { case iCloudDrive, dropbox }
    public let service: Service
    public let url: URL
    /// The service's own name, the same in every language; with several Dropbox accounts, the
    /// name of each one's folder.
    public let title: String
    public init(service: Service, url: URL, title: String) { self.service = service; self.url = url; self.title = title }
}

public enum SyncedFolders {
    static let iCloudDriveName = "com~apple~CloudDocs"

    /// The folders of a service under a home folder. Nothing inside a synced folder is read, so
    /// nothing is downloaded. A Dropbox folder may be on a disk that stopped answering: not to be
    /// called on the main thread nor on Swift's shared threads.
    public static func find(_ service: SyncedFolder.Service, home: URL) -> [SyncedFolder] {
        let library = home.appendingPathComponent("Library", isDirectory: true)
        switch service {
        case .iCloudDrive:
            let drive = library.appendingPathComponent("Mobile Documents/\(iCloudDriveName)", isDirectory: true)
            return FolderShortcuts.folderExists(drive) ? [SyncedFolder(service: service, url: drive, title: "iCloud Drive")] : []
        case .dropbox:
            let folders = dropboxFolders(home: home, library: library)
            return folders.map { SyncedFolder(service: service, url: $0, title: folders.count == 1 ? "Dropbox" : $0.lastPathComponent) }
        }
    }

    /// The name to show for a folder whose name on disk means nothing to a person; nil for any other.
    public static func title(for url: URL) -> String? {
        url.isFileURL && url.lastPathComponent == iCloudDriveName ? "iCloud Drive" : nil
    }

    /// Where the Dropbox app says its folders are; without that (the sandbox does not let the App
    /// Store build read the file), the places it uses unless told otherwise.
    private static func dropboxFolders(home: URL, library: URL) -> [URL] {
        let told = existing(accountFolders(home.appendingPathComponent(".dropbox/info.json")))
        if !told.isEmpty { return told }
        let storage = library.appendingPathComponent("CloudStorage", isDirectory: true)
        // Names with a date in parentheses are what macOS sets aside when an account is removed.
        let listed = ((try? FileManager.default.contentsOfDirectory(atPath: storage.path)) ?? [])
            .filter { $0.hasPrefix("Dropbox-") && !$0.contains(" (") }.sorted()
        return existing((["Dropbox"] + listed).map { storage.appendingPathComponent($0, isDirectory: true) }
            + [home.appendingPathComponent("Dropbox", isDirectory: true)])
    }

    /// `info.json`, which Dropbox documents for finding its folders: one object per account
    /// ("personal", "business"), each with the `path` of its folder.
    private static func accountFolders(_ file: URL) -> [URL] {
        guard let size = try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int, size <= 65_536,
              let data = try? Data(contentsOf: file),
              let accounts = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return accounts.sorted { $0.key > $1.key }.compactMap { _, account in
            guard let path = (account as? [String: Any])?["path"] as? String, path.hasPrefix("/"), path != "/" else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        }
    }

    /// The folders that exist, each one once: `~/Dropbox` may be a link to the folder in CloudStorage.
    private static func existing(_ folders: [URL]) -> [URL] {
        var seen = Set<String>()
        return folders.compactMap { folder in
            guard FolderShortcuts.folderExists(folder) else { return nil }
            let resolved = folder.resolvingSymlinksInPath()
            guard seen.insert(resolved.path).inserted else { return nil }
            let isLink = (try? FileManager.default.destinationOfSymbolicLink(atPath: folder.path)) != nil
            return isLink ? resolved : folder
        }
    }
}
