// SPDX-License-Identifier: Apache-2.0
import AppKit
import Security
import ExplorerCore
import ExplorerAutomation
import ExplorerLocalization

@MainActor
final class AppAutomation {
    static let shared = AppAutomation()
    nonisolated static let files = SharedFileOperations { try await CloudAccounts.shared.client(id: $0) }
    /// The same operations, and gate, for the window's commands: they wait for their turn on items in use.
    nonisolated static let commands = files.waitingForTurn
    nonisolated static let deletion = StorageDeletionService(clientFactory: { try await CloudAccounts.shared.client(id: $0) }, trashLibrary: .shared)
    private(set) var service: AutomationService?
    private var broker: AutomationBroker?
    private var credentials: [UUID: (CloudCredentials, Date)] = [:]
    private var authenticationWindow: CloudSettingsController?
    var onLanguage: ((AppLanguage) -> Void)?
    let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MyExplorer/Automation", isDirectory: true)
    /// The socket and client files: the app group in a signed build, `/tmp` and the private folder
    /// otherwise; nil in a sandbox without the group (docs/APP-STORE.md, delivery A).
    private(set) lazy var locations = AutomationLocations.current(privateDirectory: directory)
    private var effective: AutomationLocations?
    /// Whether a local root may be granted, and how the folder chosen in the panel is kept. The
    /// direct version reads every folder; the App Store version swaps in its folder grants.
    var folderAccess: (covers: (URL) -> Bool, adopt: (URL) -> Void) = ({ _ in true }, { _ in })
    var isAvailable: Bool { locations != nil }

    func start(directory override: URL? = nil, socketURL socketOverride: URL? = nil) async throws {
        guard service == nil else { return }
        let chosen: AutomationLocations
        if let override, let socketOverride {
            chosen = AutomationLocations(socket: socketOverride, clients: override.appendingPathComponent("clients", isDirectory: true), state: override, shared: false)
        } else {
            guard let locations else { throw AutomationError.unavailable }
            chosen = locations
        }
        let environment = AutomationEnvironment(connections: { await CloudAccounts.shared.connections }, revision: { await CloudAccounts.shared.revision.uuidString },
            authenticate: { connection in await self.authenticate(connection) },
            authenticated: { id in await self.hasCredentials(id) },
            apply: { connection in try await self.apply(connection) },
            preferences: { await self.preferences() }, updatePreferences: { args in try await self.updatePreferences(args) })
        let service = try AutomationService(files: Self.files, deletion: Self.deletion, environment: environment, stateURL: chosen.state.appendingPathComponent("state.json"))
        if chosen.shared {
            // The shared folder is the socket's parent: private to this user before anything is made in it.
            let automation = chosen.socket.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: automation.path) {
                try FileManager.default.createDirectory(at: automation, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
        }
        let broker = AutomationBroker(socketURL: chosen.socket, helperURL: Self.helperURL, handler: { await service.handle($0) })
        try broker.start()
        effective = chosen
        self.service = service; self.broker = broker
        await migrateClients(service: service, to: chosen)
    }
    static var helperURL: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/myexplorer-cli") }
    /// Accesses made before the app group point at the old socket: their `client.json` (under the
    /// private folder) is pointed at the new one, so the assistant's `mcp.json` keeps working.
    private func migrateClients(service: AutomationService, to locations: AutomationLocations) async {
        guard locations.shared else { return }
        let old = locations.state.appendingPathComponent("clients", isDirectory: true)
        guard old.standardizedFileURL != locations.clients.standardizedFileURL else { return }
        for grant in await service.grants() {
            let config = old.appendingPathComponent("\(grant.id.uuidString)/client.json")
            do { _ = try AutomationLocations.migrateClient(config: config, socketPath: locations.socket.path, clientID: grant.id.uuidString) }
            catch { NSLog("My Explorer could not update the automation client %@: %@", grant.id.uuidString, String(describing: error)) }
        }
    }
    /// Revokes the access and removes its files (token, `client.json`, `mcp.json`), wherever they are.
    func revoke(_ id: UUID) async throws {
        guard let service else { throw AutomationError.unavailable }
        try await service.revoke(id)
        for folder in Set([effective?.clients, effective?.state.appendingPathComponent("clients", isDirectory: true)].compactMap { $0 }) {
            let client = folder.appendingPathComponent(id.uuidString, isDirectory: true)
            var info = stat()
            if lstat(client.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() { try? FileManager.default.removeItem(at: client) }
        }
    }
    func shutdown() async {
        broker?.stop(); await service?.shutdown()
        broker = nil; service = nil; credentials.removeAll()
    }
    private func hasCredentials(_ id: UUID) -> Bool {
        credentials = credentials.filter { $0.value.1 > Date() }
        return credentials[id] != nil
    }
    private func authenticate(_ connection: CloudConnection) {
        guard !hasCredentials(connection.id) else { return }
        if let window = authenticationWindow, window.automationConnectionID == connection.id { window.showWindow(nil); return }
        authenticationWindow?.close()
        let controller = CloudSettingsController(draft: connection)
        controller.onAuthenticate = { [weak self] connection, credentials in
            self?.credentials[connection.id] = (credentials, Date().addingTimeInterval(900))
        }
        authenticationWindow = controller
        controller.showWindow(nil); NSApp.activate(ignoringOtherApps: true)
    }
    private func apply(_ connection: CloudConnection) async throws {
        guard hasCredentials(connection.id), let value = credentials[connection.id] else { throw AutomationError.needsInput }
        try await CloudAccounts.shared.save(connection, credentials: value.0)
        credentials[connection.id] = nil
    }
    private func preferences() -> JSONValue {
        .object(["language": .string(L10n.preferences.selection.rawValue), "showFileExtensions": .bool(ExplorerStyle.preferences.showFileExtensions),
                 "fonts": .object(Dictionary(uniqueKeysWithValues: FontArea.allCases.map { ($0.rawValue, .number(ExplorerStyle.preferences.fontSize(for: $0))) }))])
    }
    private func updatePreferences(_ args: JSONValue) throws -> JSONValue {
        if let language = args["language"]?.stringValue, let selection = AppLanguage(rawValue: language) { onLanguage?(selection) }
        if let visible = args["showFileExtensions"]?.boolValue { ExplorerStyle.preferences.setShowFileExtensions(visible) }
        if let fonts = args["fonts"]?.objectValue {
            for (key, value) in fonts { if let area = FontArea(rawValue: key), case .number(let size) = value { ExplorerStyle.preferences.setFontSize(size, for: area) } }
        }
        return preferences()
    }
    func createAccess(name: String, root: URL?, connection: CloudConnection?, prefix: String, operations: Set<String>, recursive: Bool) async throws -> URL {
        guard let service, let locations = effective else { throw AutomationError.unavailable }
        guard !name.isEmpty, !operations.isEmpty, AutomationGrant.safeKey(prefix) else { throw AutomationError.invalidArguments }
        // The App Store version reads only the folders the person granted: a root outside them is refused.
        if let root, !folderAccess.covers(root) || !folderAccess.covers(root.resolvingSymlinksInPath()) { throw AutomationError.forbidden }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw AutomationError.io }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        let grant = AutomationGrant(name: name, token: token, expires: Date().addingTimeInterval(86400), operations: operations,
            localRoots: root.map { [$0.resolvingSymlinksInPath().standardizedFileURL.path] } ?? [],
            cloudScopes: connection.map { [AutomationCloudScope(connectionID: $0.id, prefix: prefix)] } ?? [], recursive: recursive)
        let clientDirectory = locations.clients.appendingPathComponent(grant.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: clientDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tokenURL = clientDirectory.appendingPathComponent("access.token"), configURL = clientDirectory.appendingPathComponent("client.json")
        try Data(token.utf8).write(to: tokenURL, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenURL.path)
        let config: [String: Any] = ["socketPath": locations.socket.path, "clientID": grant.id.uuidString, "tokenFile": tokenURL.path]
        try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]).write(to: configURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        let mcp: [String: Any] = ["mcpServers": ["my-explorer": ["command": Self.helperURL.path,
            "args": ["mcp", "--config", configURL.path]]]]
        try JSONSerialization.data(withJSONObject: mcp, options: [.prettyPrinted, .sortedKeys]).write(to: clientDirectory.appendingPathComponent("mcp.json"))
        try await service.grant(grant)
        return configURL
    }
}
