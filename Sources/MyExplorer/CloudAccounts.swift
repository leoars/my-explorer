// SPDX-License-Identifier: Apache-2.0
import AppKit
import Security
import LocalAuthentication
import ExplorerCore

enum CloudKeychain {
    static let service = "io.github.leoars.myexplorer.cloud"
    static func save(_ credentials: CloudCredentials, id: UUID, service: String = CloudKeychain.service) throws {
        let values = ["accessKeyID": credentials.accessKeyID, "secretAccessKey": credentials.secretAccessKey,
                      "sessionToken": credentials.sessionToken, "sasToken": credentials.sasToken,
                      "accessToken": credentials.accessToken, "password": credentials.password,
                      "privateKey": credentials.privateKey].compactMapValues { $0 }
        let data = try JSONSerialization.data(withJSONObject: values)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: id.uuidString]
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw CloudFailure(.io) }
        } else if status != errSecSuccess { throw CloudFailure(.io) }
    }
    static func load(id: UUID, allowInteraction: Bool = true, service: String = CloudKeychain.service) throws -> CloudCredentials {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: id.uuidString,
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        if !allowInteraction {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { throw CloudFailure(.notFound) }
        guard status == errSecSuccess,
              let data = result as? Data,
              let values = try JSONSerialization.jsonObject(with: data) as? [String: String] else {
            throw CloudFailure(.authenticationRequired)
        }
        return CloudCredentials(accessKeyID: values["accessKeyID"], secretAccessKey: values["secretAccessKey"],
            sessionToken: values["sessionToken"], sasToken: values["sasToken"], accessToken: values["accessToken"],
            password: values["password"], privateKey: values["privateKey"])
    }
    static func remove(id: UUID, service: String = CloudKeychain.service) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: id.uuidString]
        let result = SecItemDelete(query as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw CloudFailure(.io) }
    }
}

@MainActor
final class CloudAccounts {
    static var shared = CloudAccounts()
    private let defaults: UserDefaults
    private let useKeychain: Bool
    /// The Keychain service; a smoke test that uses the Keychain gives one of its own.
    let keychainService: String
    private var memoryCredentials: [UUID: CloudCredentials] = [:]
    private(set) var connections: [CloudConnection]
    /// Old IDs are used only to restore UI navigation. They never grant cloud access.
    private(set) var connectionAliases: [UUID: UUID] = [:]
    private(set) var revision = UUID()
    var onChange: (() -> Void)?
    var clientFactory: ((CloudConnection, CloudCredentials) throws -> CloudStorageClient)?
    init(defaults: UserDefaults = .standard, useKeychain: Bool = true, keychainService: String = CloudKeychain.service) {
        self.defaults = defaults; self.useKeychain = useKeychain; self.keychainService = keychainService
        connections = defaults.data(forKey: "cloudConnections").flatMap { try? JSONDecoder().decode([CloudConnection].self, from: $0) } ?? []
        for (key, value) in defaults.dictionary(forKey: "cloudConnectionAliases") ?? [:] {
            if let id = UUID(uuidString: key), let target = value as? String, let canonical = UUID(uuidString: target) {
                connectionAliases[id] = canonical
            }
        }
    }
    func client(id: UUID) async throws -> CloudStorageClient {
        guard let connection = connections.first(where: { $0.id == id }) else { throw CloudFailure(.invalidConfiguration) }
        let credentials: CloudCredentials
        if useKeychain {
            let service = keychainService
            do { credentials = try await Task.detached { try CloudKeychain.load(id: id, service: service) }.value }
            catch let error as CloudFailure where error.reason == .notFound { throw CloudFailure(.authenticationRequired) }
        }
        else if let stored = memoryCredentials[id] { credentials = stored }
        else { throw CloudFailure(.authenticationRequired) }
        if let clientFactory { return try clientFactory(connection, credentials) }
        return try CloudStorageClient(connection: connection, credentials: credentials)
    }
    /// The saved credentials of a connection, read off the main thread (the Keychain may ask).
    func credentials(for id: UUID) async throws -> CloudCredentials {
        if useKeychain {
            let service = keychainService
            do { return try await Task.detached { try CloudKeychain.load(id: id, service: service) }.value }
            catch let error as CloudFailure where error.reason == .notFound { throw CloudFailure(.authenticationRequired) }
        }
        guard let stored = memoryCredentials[id] else { throw CloudFailure(.authenticationRequired) }
        return stored
    }

    private func storedCredentials(_ id: UUID, allowInteraction: Bool) throws -> CloudCredentials {
        if useKeychain { return try CloudKeychain.load(id: id, allowInteraction: allowInteraction, service: keychainService) }
        guard let saved = memoryCredentials[id] else { throw CloudFailure(.notFound) }
        return saved
    }

    private static func sameS3Destination(_ lhs: CloudConnection, _ rhs: CloudConnection) -> Bool {
        lhs.provider == .s3 && rhs.provider == .s3 && lhs.bucket == rhs.bucket &&
            (lhs.region ?? "us-east-1") == (rhs.region ?? "us-east-1")
    }

    private static func sameS3Credentials(_ lhs: CloudCredentials, _ rhs: CloudCredentials) -> Bool {
        guard let id = lhs.accessKeyID, !id.isEmpty, let secret = lhs.secretAccessKey, !secret.isEmpty,
              let otherID = rhs.accessKeyID, let otherSecret = rhs.secretAccessKey else { return false }
        return id.utf8.elementsEqual(otherID.utf8) && secret.utf8.elementsEqual(otherSecret.utf8) &&
            (lhs.sessionToken ?? "").utf8.elementsEqual((rhs.sessionToken ?? "").utf8)
    }

    /// Keep identity lookup and publication in one MainActor turn, including concurrent Connect requests.
    @discardableResult
    func save(_ connection: CloudConnection, credentials: CloudCredentials, reuseExistingS3: Bool = false) async throws -> UUID {
        if connection.provider == .sftp {
            // Checked by signing in before saving; here only that it is complete.
            guard connection.host?.isEmpty == false, connection.username?.isEmpty == false,
                  (credentials.password?.isEmpty == false) != (credentials.privateKey?.isEmpty == false) else {
                throw CloudFailure(.invalidConfiguration)
            }
        } else {
            _ = try CloudStorageClient(connection: connection, credentials: credentials)
        }
        if reuseExistingS3 {
            var unavailable: Error?
            for candidate in connections where candidate.id != connection.id && Self.sameS3Destination(connection, candidate) {
                do {
                    let saved = try storedCredentials(candidate.id, allowInteraction: true)
                    if Self.sameS3Credentials(saved, credentials) { return candidate.id }
                } catch let error as CloudFailure where error.reason == .notFound { continue }
                catch { unavailable = error }
            }
            if let unavailable { throw unavailable }
        }
        var updated = connections
        if connection.provider == .sftp || connections.contains(where: { $0.id == connection.id && $0.provider == .sftp }) {
            // Edited: the open session belongs to the old settings.
            let id = connection.id
            Task { await SFTPBrowsing.sessions.forget(id) }
        }
        if let index = updated.firstIndex(where: { $0.id == connection.id }) { updated[index] = connection }
        else { updated.append(connection) }
        let data = try JSONEncoder().encode(updated)
        if useKeychain { try CloudKeychain.save(credentials, id: connection.id, service: keychainService) }
        else { memoryCredentials[connection.id] = credentials }
        if connectionAliases.removeValue(forKey: connection.id) != nil { persistAliases() }
        publish(updated, data: data)
        return connection.id
    }

    /// Compare credentials only for repeated S3 destinations. A locked Keychain defers their migration.
    @discardableResult
    func consolidateDuplicateS3Connections(allowInteraction: Bool = false) -> [UUID: UUID] {
        var aliases: [UUID: UUID] = [:]
        var keys: [UUID: CloudCredentials] = [:]
        var kept: [CloudConnection] = []
        for connection in connections {
            let candidates = kept.filter { Self.sameS3Destination($0, connection) }
            if !candidates.isEmpty, let current = try? storedCredentials(connection.id, allowInteraction: allowInteraction) {
                let match = candidates.first { candidate in
                    if keys[candidate.id] == nil {
                        keys[candidate.id] = try? storedCredentials(candidate.id, allowInteraction: allowInteraction)
                    }
                    return keys[candidate.id].map { Self.sameS3Credentials($0, current) } ?? false
                }
                if let match { aliases[connection.id] = match.id; continue }
                keys[connection.id] = current
            }
            kept.append(connection)
        }
        if !aliases.isEmpty, let data = try? JSONEncoder().encode(kept) {
            connectionAliases = connectionAliases.mapValues { aliases[$0] ?? $0 }
            connectionAliases.merge(aliases) { _, new in new }
            persistAliases()
            let pending = (defaults.stringArray(forKey: "cloudKeychainCleanup") ?? []) + aliases.keys.map(\.uuidString)
            defaults.set(pending, forKey: "cloudKeychainCleanup")
            publish(kept, data: data)
        }
        finishCredentialCleanup()
        return connectionAliases
    }

    private func persistAliases() {
        defaults.set(Dictionary(uniqueKeysWithValues: connectionAliases.map { ($0.key.uuidString, $0.value.uuidString) }),
                     forKey: "cloudConnectionAliases")
    }

    private func publish(_ updated: [CloudConnection], data: Data) {
        defaults.set(data, forKey: "cloudConnections")
        connections = updated
        revision = UUID()
        onChange?()
    }

    private func finishCredentialCleanup() {
        guard let pending = defaults.stringArray(forKey: "cloudKeychainCleanup"), !pending.isEmpty else { return }
        let remainder = pending.filter { raw in
            guard let id = UUID(uuidString: raw), !connections.contains(where: { $0.id == id }) else { return false }
            do {
                if useKeychain { try CloudKeychain.remove(id: id, service: keychainService) }
                memoryCredentials[id] = nil
                return false
            } catch { return true }
        }
        if remainder.isEmpty { defaults.removeObject(forKey: "cloudKeychainCleanup") }
        else { defaults.set(remainder, forKey: "cloudKeychainCleanup") }
    }

    func remove(_ id: UUID) throws {
        Task { await SFTPBrowsing.sessions.forget(id) }
        let updated = connections.filter { $0.id != id }
        let data = try JSONEncoder().encode(updated)
        if useKeychain { try CloudKeychain.remove(id: id, service: keychainService) }
        memoryCredentials[id] = nil
        connectionAliases = connectionAliases.filter { $0.key != id && $0.value != id }
        persistAliases()
        publish(updated, data: data)
    }
    /// What may be done at a place: everything on this Mac and in the object stores; on an SFTP
    /// server what that client can do so far.
    func capabilities(for url: URL) -> RemoteCapabilities {
        guard let location = RemoteLocation.parse(url) else { return .all }
        guard let connection = connections.first(where: { $0.id == location.connectionID }) else { return [] }
        return connection.provider == .sftp ? SFTPBrowsing.capabilities : .all
    }
    func allows(_ urls: [URL], _ needed: RemoteCapabilities) -> Bool {
        urls.allSatisfy { capabilities(for: $0).isSuperset(of: needed) }
    }

    func title(for url: URL) -> String {
        if let group = FolderShortcutGroup(url: url) { return group.title }
        if url.scheme == RemoteLocation.scheme && (url.host == nil || url.host == "") { return L10n.text("cloud.title") }
        guard let location = RemoteLocation.parse(url), let connection = connections.first(where: { $0.id == location.connectionID }) else { return url.lastPathComponent }
        return location.key.isEmpty ? connection.name : url.lastPathComponent
    }
    func address(for url: URL) -> String {
        if let group = FolderShortcutGroup(url: url) { return group.title }
        if url.scheme == RemoteLocation.scheme && (url.host == nil || url.host == "") { return L10n.text("cloud.title") }
        guard let location = RemoteLocation.parse(url), let connection = connections.first(where: { $0.id == location.connectionID }) else {
            if let inside = ArchiveLocation.parse(url) { return URL(fileURLWithPath: inside.archive.path + "/" + inside.key).path }
            return url.isFileURL ? url.path : url.absoluteString
        }
        let base: String
        switch connection.provider {
        case .s3: base = "s3://\(connection.bucket)"
        case .azure: base = "azure://\(connection.account ?? "")/\(connection.bucket)"
        case .gcs: base = "gs://\(connection.bucket)"
        case .sftp: return Self.sftpAddress(connection) + location.key
        }
        return base + "/" + location.key
    }
    /// "sftp://name@server:port/start/": never a password; the key of a location follows it.
    static func sftpAddress(_ connection: CloudConnection) -> String {
        let host = connection.host ?? "", user = connection.username.map { $0 + "@" } ?? ""
        let port = connection.sftpPort == 22 ? "" : ":\(connection.sftpPort)"
        let start = (connection.startPath ?? "").split(separator: "/").joined(separator: "/")
        return "sftp://" + user + (host.contains(":") ? "[\(host)]" : host) + port + (start.isEmpty ? "/~/" : "/" + start + "/")
    }

    func resolve(_ text: String) -> URL? {
        // sftp://name@server:port/path of a saved connection (same server, port and name): its key,
        // when the path lies under the connection's start folder.
        if case .sftp(let address) = ServerAddress.check(text) {
            for connection in connections where connection.provider == .sftp && connection.host?.lowercased() == address.host &&
                connection.sftpPort == address.port && (address.username == nil || address.username == connection.username) {
                let start = connection.startPath ?? ""
                if address.path == "/~" || address.path.hasPrefix("/~/") {
                    guard start.isEmpty else { continue }
                    let rest = address.path.dropFirst(2).split(separator: "/").joined(separator: "/")
                    return RemoteLocation.url(connectionID: connection.id, key: rest.isEmpty ? "" : rest + "/")
                }
                guard !start.isEmpty, let key = SFTPPaths.key(absolute: address.path.isEmpty ? "/" : address.path, root: start, isDirectory: true) else { continue }
                return RemoteLocation.url(connectionID: connection.id, key: key)
            }
        }
        for connection in connections {
            let root = address(for: RemoteLocation.url(connectionID: connection.id))
            if text == String(root.dropLast()) { return RemoteLocation.url(connectionID: connection.id) }
            if text.hasPrefix(root) { return RemoteLocation.url(connectionID: connection.id, key: String(text.dropFirst(root.count))) }
        }
        return nil
    }
}

struct ApplicationDirectoryReader: DirectoryReading {
    let purpose: DirectoryReader.Purpose
    init() { self.init(purpose: .foreground) }
    init(purpose: DirectoryReader.Purpose) { self.purpose = purpose }

    func entries(at url: URL, showHidden: Bool) async throws -> [FileEntry] {
        if url.scheme == RemoteLocation.scheme && (url.host == nil || url.host == "") {
            return await CloudAccounts.shared.connections.map { connection in
                FileEntry(url: RemoteLocation.url(connectionID: connection.id), name: connection.name, isDirectory: true)
            }
        }
        if let group = FolderShortcutGroup(url: url) { return try await Self.entries(of: group) }
        if url.isFileURL { return try await DirectoryReader(purpose: purpose).entries(at: url, showHidden: showHidden) }
        if let inside = ArchiveLocation.parse(url) { return try await ArchiveBrowsing.list(inside, showHidden: showHidden) }
        if await SFTPBrowsing.isSFTP(url) {
            return try await SFTPBrowsing.list(url, showHidden: showHidden, interactive: purpose == .foreground)
        }
        return try await AppAutomation.files.list(url, hidden: showHidden)
    }

    /// The folders of the favorites or of the recent folders, in the group's own order: the
    /// favorites as the person put them, the recent folders newest first, kept stable while in use
    /// (`FolderTreeController.recentsAsShown`). A favorite that is gone stays, faded; a recent
    /// folder that is gone is not one any more.
    @MainActor
    private static func folders(of group: FolderShortcutGroup) -> (folders: [URL], missing: Set<String>) {
        let shortcuts = ExplorerStyle.folderShortcuts, presence = FolderPresence.shared
        switch group {
        case .favorites:
            let favorites = shortcuts.favorites
            return (favorites, Set(favorites.filter { !presence.exists($0) }.map(\.path)))
        case .recents:
            let recents = shortcuts.visibleRecents(exists: presence.exists)
            return (FolderShortcutGroup.stableRecents(recents, shown: FolderTreeController.recentsAsShown ?? []), [])
        }
    }

    private static func entries(of group: FolderShortcutGroup) async throws -> [FileEntry] {
        let (folders, missing) = await folders(of: group)
        let entries = try await FolderShortcutGroup.entries(for: folders, missing: missing)
        // A connection's root, kept as a favorite, shows the connection's name.
        let names = await MainActor.run { Dictionary(CloudAccounts.shared.connections.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first }) }
        return entries.map { entry in
            guard entry.name.isEmpty, let location = RemoteLocation.parse(entry.url), let name = names[location.connectionID] else { return entry }
            return FileEntry(url: entry.url, name: name, isDirectory: true, kind: entry.kind)
        }
    }
}

extension FolderShortcutGroup {
    /// The group's name in the person's language, as in the tree.
    @MainActor var title: String { L10n.text(self == .favorites ? "tree.favorites" : "tree.recents") }
}
