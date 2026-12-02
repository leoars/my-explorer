// SPDX-License-Identifier: Apache-2.0
import AppKit
import ExplorerCore
import NetFS

@MainActor
final class SystemVolumeController: NSObject {
    private weak var browser: ExplorerWindowController?
    private var mountRequest: AsyncRequestID?
    private var ejecting = Set<String>()
    private var disconnected: [UUID: String] = [:]
    private let center = NSWorkspace.shared.notificationCenter
    private let recentKey = "network.recentServers"

    init(browser: ExplorerWindowController) { self.browser = browser }

    func start() {
        center.addObserver(self, selector: #selector(unmounted(_:)), name: NSWorkspace.didUnmountNotification, object: nil)
        center.addObserver(self, selector: #selector(mounted(_:)), name: NSWorkspace.didMountNotification, object: nil)
    }

    func stop() {
        center.removeObserver(self)
        if let mountRequest { NetFSMountURLCancel(mountRequest); self.mountRequest = nil }
    }

    func notice(for id: UUID) -> String? {
        disconnected[id].map { L10n.format("volume.removed", $0) }
    }
    func clearNotice(for id: UUID) { disconnected.removeValue(forKey: id) }

    @objc private func mounted(_ note: Notification) { browser?.tree.refresh() }

    @objc private func unmounted(_ note: Notification) {
        guard let root = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL, let browser else { return }
        browser.tree.refresh()
        for tab in browser.workspace.tabs {
            let url = tab.session.history.current.url
            guard url.isFileURL, url.path == root.path || url.path.hasPrefix(root.path + "/") else { continue }
            disconnected[tab.id] = root.lastPathComponent
            tab.prepareForUserNavigation()
            tab.session.navigate(.visit(URL(fileURLWithPath: "/Volumes", isDirectory: true)))
        }
    }

    func remove(_ mount: VolumeMount) {
        guard let browser, let removal = mount.removal else { return }
        if FileCommands.shared.isBusy {
            inform(L10n.text("volume.busy"))
            return
        }
        guard ejecting.insert(mount.url.path).inserted else { return }
        Task {
            defer { ejecting.remove(mount.url.path) }
            do {
                try await Task.detached(priority: .userInitiated) {
                    guard try VolumeMount.identify(at: mount.url) == mount else { throw CocoaError(.fileReadNoSuchFile) }
                    try NSWorkspace.shared.unmountAndEjectDevice(at: mount.url)
                }.value
                browser.tree.refresh()
                inform(L10n.format(removal == .disconnect ? "volume.disconnected" : "volume.ejected", mount.url.lastPathComponent))
            } catch { inform(error.localizedDescription) }
        }
    }

    func promptForServer() {
        guard let window = browser?.window else { return }
        if mountRequest != nil { inform(L10n.text("server.connecting")); return }
        let alert = NSAlert()
        alert.messageText = L10n.text("server.connect")
        alert.informativeText = L10n.text("server.address")
        let field = NSComboBox(frame: NSRect(x: 0, y: 0, width: 360, height: 28))
        field.placeholderString = "smb:// · nfs:// · https:// · ftp://"
        field.setAccessibilityLabel(alert.informativeText)
        field.addItems(withObjectValues: recentServers)
        alert.accessoryView = field
        alert.addButton(withTitle: L10n.text("server.connect"))
        alert.addButton(withTitle: L10n.text("dialog.cancel"))
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.connect(field.stringValue) }
        }
    }

    private var recentServers: [String] {
        (Self.defaults.stringArray(forKey: recentKey) ?? []).compactMap { ServerAddress.parse($0)?.url.absoluteString }
    }

    // Smoke test only: the mount is recorded instead of asked of the system, the messages shown
    // are kept, and the FTP question is answered.
    static var mountForSmoke: ((URL) -> Void)?
    /// Where the recent servers are kept: the app's preferences, or the smoke test's own suite.
    static var defaults: UserDefaults = .standard
    static var ftpAnswerForSmoke: Bool?
    /// Smoke test only: mount as a guest without the system's sign-in window, which nobody answers there.
    static var guestForSmoke = false
    private(set) var lastMessageForSmoke: String?

    /// Go › Connect to Server: SMB, NFS, WebDAV and FTP, as the system mounts them; SFTP opens the
    /// app's own connection, filled in. AFP (which macOS no longer has) is explained, and FTP asked
    /// about once per server, since it mounts read-only and unencrypted.
    func connect(_ text: String) {
        let address: ServerAddress
        switch ServerAddress.check(text) {
        case .accepted(let accepted): address = accepted
        case .unsupported(.afp): inform(L10n.text("server.afp")); return
        case .sftp(let sftp):
            // Not mounted by the system: the app's own connection, filled in from the address.
            lastMessageForSmoke = "sftp:" + sftp.host
            browser?.onConnectSFTP?(sftp); return
        case .invalid: inform(L10n.text("server.address")); return
        }
        guard mountRequest == nil else { inform(L10n.text("server.connecting")); return }
        if address.kind.isReadOnlyUnencrypted, !recentServers.contains(address.url.absoluteString) {
            if let answer = Self.ftpAnswerForSmoke {
                lastMessageForSmoke = L10n.format("server.ftp_warning", address.url.host ?? "")
                if answer { mount(address.url) }
                return
            }
            guard let window = browser?.window, window.isVisible else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L10n.format("server.ftp_warning", address.url.host ?? "")
            alert.informativeText = L10n.text("server.ftp_detail")
            alert.addButton(withTitle: L10n.text("server.connect"))
            alert.addButton(withTitle: L10n.text("dialog.cancel"))
            alert.beginSheetModal(for: window) { [weak self] response in
                if response == .alertFirstButtonReturn { self?.mount(address.url) }
            }
            return
        }
        mount(address.url)
    }

    private func remember(_ url: URL) {
        let recent = [url.absoluteString] + recentServers.filter { $0 != url.absoluteString }
        Self.defaults.set(Array(recent.prefix(10)), forKey: recentKey)
    }

    private func mount(_ url: URL) {
        guard mountRequest == nil else { inform(L10n.text("server.connecting")); return }
        if let record = Self.mountForSmoke { record(url); remember(url); return }
        let options = NSMutableDictionary(dictionary: [kNAUIOptionKey as String: kNAUIOptionAllowUI])
        if Self.guestForSmoke { options[kNAUIOptionKey as String] = kNAUIOptionNoUI; options[kNetFSUseGuestKey as String] = true }
        let result = NetFSMountURLAsync(url as CFURL, nil, nil, nil, options, nil, &mountRequest, .main) {
            [weak self] status, request, paths in
            MainActor.assumeIsolated {
                guard let self, self.mountRequest == request else { return }
                self.mountRequest = nil
                if status == -128 || status == ECANCELED { return }
                var mounts = (paths as? [String] ?? []).filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0) }
                if status == EEXIST && mounts.isEmpty, let existing = Self.existingShare(url) { mounts = [existing] }
                guard !mounts.isEmpty, status == 0 || status == EEXIST else {
                    self.reportConnectionError(status, server: url)
                    return
                }
                self.remember(url)
                self.browser?.tree.refresh()
                for mount in mounts { self.browser?.addTab(at: mount) }
            }
        }
        if result != 0 { mountRequest = nil; reportConnectionError(result, server: url) }
    }

    private static func existingShare(_ server: URL) -> URL? {
        let key: URLResourceKey = .volumeURLForRemountingKey
        return FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [key])?.first { mount in
            guard let remote = try? mount.resourceValues(forKeys: [key]).volumeURLForRemounting,
                  var parts = URLComponents(url: remote, resolvingAgainstBaseURL: false) else { return false }
            parts.user = nil; parts.password = nil
            return parts.url.flatMap { ServerAddress.parse($0.absoluteString)?.url } == server
        }
    }

    private func reportConnectionError(_ status: Int32, server: URL) {
        let error = NSError(domain: status > 0 ? NSPOSIXErrorDomain : NSOSStatusErrorDomain, code: Int(status))
        #if APP_STORE
        // In the sandbox a refusal of the mount itself goes to the Finder, which mounts the share
        // for every app (docs/APP-STORE.md, decision 6); any other failure offers the same way.
        if status == EPERM || status == EACCES { NSWorkspace.shared.open(server); return }
        guard let window = browser?.window, window.isVisible else { return }
        let alert = NSAlert()
        alert.messageText = L10n.format("server.failed", error.localizedDescription)
        alert.addButton(withTitle: L10n.text("access.done"))
        alert.addButton(withTitle: L10n.text("server.finder"))
        alert.buttons[1].setAccessibilityIdentifier("server.finder")
        alert.beginSheetModal(for: window) { response in
            if response == .alertSecondButtonReturn { NSWorkspace.shared.open(server) }
        }
        #else
        inform(L10n.format("server.failed", error.localizedDescription))
        #endif
    }

    private func inform(_ text: String) {
        lastMessageForSmoke = text
        guard let window = browser?.window, window.isVisible else { return }
        let alert = NSAlert()
        alert.messageText = text
        alert.beginSheetModal(for: window, completionHandler: nil)
    }
}
