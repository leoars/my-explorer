// SPDX-License-Identifier: Apache-2.0
import Foundation

/// One open connection per remote file system (SFTP), shared by the windows and the tree:
/// requests made while it opens wait for that same attempt (so two tabs never ask twice about
/// a server's key), it closes after a while unused, and a read that finds it gone opens it again
/// once. Writes are never repeated by themselves.
public actor RemoteSessions {
    public struct Session: Sendable {
        public let fileSystem: any RemoteFileSystem
        /// Where the connection's keys start: its start folder, or the account's home.
        public let root: String
        public init(fileSystem: any RemoteFileSystem, root: String) { self.fileSystem = fileSystem; self.root = root }
    }
    /// Opens a connection; `interactive` says a person is there to answer about the server's key.
    public typealias Connector = @Sendable (_ id: UUID, _ interactive: Bool) async throws -> Session

    private let connector: Connector
    private let idle: Duration
    private let isConnectionLost: @Sendable (Error) -> Bool
    private var open: [UUID: (session: Session, used: ContinuousClock.Instant)] = [:]
    private var opening: [UUID: (task: Task<Session, Error>, interactive: Bool)] = [:]
    private var generation: [UUID: Int] = [:]

    public init(idle: Duration = .seconds(300), isConnectionLost: @escaping @Sendable (Error) -> Bool,
                connector: @escaping Connector) {
        self.idle = idle; self.isConnectionLost = isConnectionLost; self.connector = connector
    }

    /// The open session, or a new one.
    public func session(_ id: UUID, interactive: Bool) async throws -> Session {
        while true {
            if let current = open[id] {
                open[id]?.used = .now
                return current.session
            }
            guard let attempt = opening[id] else { break }
            do { return try await attempt.task.value }
            catch {
                // An attempt nobody could answer for may fail where this one, with a person, would not.
                guard interactive, !attempt.interactive else { throw error }
                if opening[id]?.task == attempt.task { opening[id] = nil }
            }
        }
        let started = generation[id, default: 0]
        let connector = self.connector
        let task = Task { try await connector(id, interactive) }
        opening[id] = (task, interactive)
        defer { if opening[id]?.task == task { opening[id] = nil } }
        let session = try await task.value
        // Forgotten (the connection removed or edited) while it opened: not kept.
        guard generation[id, default: 0] == started else {
            await session.fileSystem.close()
            throw CancellationError()
        }
        open[id] = (session, .now)
        scheduleIdleCheck(id)
        return session
    }

    /// Reads through the session; a connection found gone is opened again, once.
    public func read<T: Sendable>(_ id: UUID, interactive: Bool,
                                  _ operation: @Sendable (Session) async throws -> T) async throws -> T {
        let session = try await session(id, interactive: interactive)
        do {
            return try await operation(session)
        } catch where isConnectionLost(error) {
            await drop(id, ifStill: session)
            return try await operation(try await self.session(id, interactive: interactive))
        }
    }

    /// Writes through the session, never repeated.
    public func write<T: Sendable>(_ id: UUID, interactive: Bool,
                                   _ operation: @Sendable (Session) async throws -> T) async throws -> T {
        let session = try await session(id, interactive: interactive)
        do { return try await operation(session) }
        catch where isConnectionLost(error) { await drop(id, ifStill: session); throw error }
    }

    /// Closes and forgets the connection (removed or edited); an attempt under way is not kept.
    public func forget(_ id: UUID) async {
        generation[id, default: 0] += 1
        opening[id]?.task.cancel()
        opening[id] = nil
        if let current = open.removeValue(forKey: id) { await current.session.fileSystem.close() }
    }

    public func isOpen(_ id: UUID) -> Bool { open[id] != nil }

    private func drop(_ id: UUID, ifStill session: Session) async {
        guard let current = open[id], current.session.fileSystem as AnyObject === session.fileSystem as AnyObject else { return }
        open[id] = nil
        await session.fileSystem.close()
    }

    private func scheduleIdleCheck(_ id: UUID) {
        let idle = self.idle
        Task { [weak self] in
            try? await Task.sleep(for: idle)
            await self?.closeIfIdle(id)
        }
    }

    private func closeIfIdle(_ id: UUID) async {
        guard let current = open[id] else { return }
        if current.used.duration(to: .now) >= idle {
            open[id] = nil
            await current.session.fileSystem.close()
        } else {
            scheduleIdleCheck(id)
        }
    }
}

public enum RemoteEntries {
    /// The items of a remote folder as the list shows them, under `folderKey` (empty or ending in "/").
    public static func entries(_ items: [RemoteItem], connectionID: UUID, folderKey: String, showHidden: Bool) -> [FileEntry] {
        items.compactMap { item in
            guard !item.name.isEmpty, item.name != ".", item.name != "..", !item.name.contains("/"),
                  showHidden || !item.name.hasPrefix(".") else { return nil }
            let key = folderKey + item.name + (item.isDirectory ? "/" : "")
            return FileEntry(url: RemoteLocation.url(connectionID: connectionID, key: key), name: item.name,
                             isDirectory: item.isDirectory, isSymbolicLink: item.isSymbolicLink,
                             size: item.isDirectory ? nil : item.size, modified: item.modified)
        }
    }
}
