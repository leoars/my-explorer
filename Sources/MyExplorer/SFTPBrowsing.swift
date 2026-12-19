// SPDX-License-Identifier: Apache-2.0
import AppKit
import ExplorerCore
import ExplorerSFTP

/// An SFTP error with the message the person reads, for the list and the tree.
struct SFTPFailure: PresentableFailure, LocalizedError {
    let underlying: Error
    let presentableMessage: String
    var errorDescription: String? { presentableMessage }
}

/// Browsing SFTP connections: one shared session per connection (`RemoteSessions`). Only a request
/// that came from a window may ask about the server's key; the tree and other background readings
/// never do, and fail with the message until the connection is opened in a window.
enum SFTPBrowsing {
    static let capabilities: RemoteCapabilities = .all
    /// Copies, moves, new folders, renames and deletions, through the shared sessions (a window
    /// asked for them, so the question about a key may be shown).
    static let transfers = RemoteTransferService { id in try await sessions.session(id, interactive: true) }

    /// Whether the place goes through `transfers`: on an SFTP server or inside a ZIP of this Mac.
    @MainActor static func handles(_ url: URL) -> Bool { ArchiveLocation.parse(url) != nil || isSFTP(url) }
    /// The server or the ZIP a place is in: items move only within one of them.
    @MainActor static func container(of url: URL) -> String? {
        if let inside = ArchiveLocation.parse(url) { return inside.archive.path }
        return isSFTP(url) ? RemoteLocation.parse(url)?.connectionID.uuidString : nil
    }
    /// The place's path in its server or ZIP; empty for the top.
    static func key(of url: URL) -> String? { ArchiveLocation.parse(url)?.key ?? RemoteLocation.parse(url)?.key }

    static let sessions = RemoteSessions(isConnectionLost: { ($0 as? SFTPError) == .connectionLost }) { id, interactive in
        let (connection, window) = await MainActor.run { () -> (CloudConnection?, NSWindow?) in
            (CloudAccounts.shared.connections.first { $0.id == id && $0.provider == .sftp },
             interactive ? SFTPBrowsing.windowForQuestions() : nil)
        }
        guard let connection else { throw CloudFailure(.invalidConfiguration) }
        let credentials = try await CloudAccounts.shared.credentials(for: id)
        let (client, root) = try await SFTPConnector.connect(connection, credentials: credentials, window: window)
        return RemoteSessions.Session(fileSystem: client, root: root)
    }

    @MainActor static func isSFTP(_ url: URL) -> Bool {
        guard let location = RemoteLocation.parse(url) else { return false }
        return CloudAccounts.shared.connections.contains { $0.id == location.connectionID && $0.provider == .sftp }
    }

    /// The window a question about a server's key goes to: the frontmost window of the app.
    @MainActor static func windowForQuestions() -> NSWindow? {
        if let window = NSApp.keyWindow ?? NSApp.mainWindow, window.isVisible { return window }
        return NSApp.orderedWindows.first { $0.isVisible && $0.windowController is ExplorerWindowController }
    }

    /// The folder's items; `interactive` when a window asked for them.
    static func list(_ url: URL, showHidden: Bool, interactive: Bool) async throws -> [FileEntry] {
        guard let location = RemoteLocation.parse(url) else { throw CloudFailure(.invalidConfiguration) }
        let folderKey = location.key.isEmpty || location.key.hasSuffix("/") ? location.key : location.key + "/"
        do {
            let items = try await sessions.read(location.connectionID, interactive: interactive) { session in
                try await session.fileSystem.list(try SFTPPaths.absolute(key: folderKey, root: session.root))
            }
            return EntryOrdering.sorted(RemoteEntries.entries(items, connectionID: location.connectionID,
                                                              folderKey: folderKey, showHidden: showHidden))
        } catch {
            throw await presentable(error)
        }
    }

    /// One item, with its permissions (for Properties).
    static func item(_ url: URL) async throws -> RemoteItem {
        guard let location = RemoteLocation.parse(url) else { throw CloudFailure(.invalidConfiguration) }
        do {
            return try await sessions.read(location.connectionID, interactive: true) { session in
                try await session.fileSystem.item(at: try SFTPPaths.absolute(key: location.key, root: session.root))
            }
        } catch { throw await presentable(error) }
    }

    /// Downloads a file to `destination`, a new local file.
    static func download(_ url: URL, to destination: URL, progress: RemoteProgress?) async throws {
        if let inside = ArchiveLocation.parse(url) {
            do { try await ArchiveFileSystem(archive: inside.archive).download(inside.key, to: destination, progress: progress) }
            catch { throw await ArchiveBrowsing.presentable(error) }
            return
        }
        guard let location = RemoteLocation.parse(url) else { throw CloudFailure(.invalidConfiguration) }
        do {
            try await sessions.read(location.connectionID, interactive: true) { session in
                try await session.fileSystem.download(try SFTPPaths.absolute(key: location.key, root: session.root),
                                                      to: destination, progress: progress)
            }
        } catch { throw await presentable(error) }
    }

    static func presentable(_ error: Error) async -> Error {
        if error is CancellationError || (error as? SFTPError) == .cancelled { return CancellationError() }
        if error is SFTPFailure { return error }
        if let failure = error as? CloudFailure, failure.reason == .authenticationRequired {
            return SFTPFailure(underlying: error, presentableMessage: await L10n.text("sftp.error.credentials_missing"))
        }
        var message = await SFTPMessages.text(for: error)
        if (error as? SFTPError) == .authenticationFailed { message += " " + (await L10n.text("sftp.error.check_settings")) }
        return SFTPFailure(underlying: error, presentableMessage: message)
    }
}

/// Browsing a ZIP of this Mac as a folder.
enum ArchiveBrowsing {
    static func list(_ location: ArchiveLocation, showHidden: Bool) async throws -> [FileEntry] {
        guard (try? location.archive.checkResourceIsReachable()) == true else { throw CocoaError(.fileReadNoSuchFile) }
        do {
            let items = try await ArchiveFileSystem(archive: location.archive).list("/" + location.key)
            return EntryOrdering.sorted(items.compactMap { item in
                // "__MACOSX" holds the Finder's own notes about the other items.
                guard showHidden || !item.name.hasPrefix(".") && item.name != "__MACOSX" else { return nil }
                return FileEntry(url: ArchiveLocation(archive: location.archive, key: location.key + item.name + (item.isDirectory ? "/" : "")).url,
                                 name: item.name, isDirectory: item.isDirectory, isSymbolicLink: item.isSymbolicLink,
                                 size: item.size, modified: item.modified)
            })
        } catch { throw await presentable(error) }
    }

    /// An error of a ZIP with the message the person reads.
    @MainActor static func presentable(_ error: Error) -> Error {
        guard let failure = error as? ArchiveFailure else { return error }
        return failure.reason == .cancelled ? CancellationError() : SFTPFailure(underlying: error, presentableMessage: message(for: failure))
    }
    @MainActor static func message(for failure: ArchiveFailure) -> String {
        L10n.text(failure.reason == .limitExceeded ? "zip.error.limit" : "archive.error.\(failure.reason.rawValue)")
    }
}
