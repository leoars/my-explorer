// SPDX-License-Identifier: Apache-2.0
import AppKit
import ExplorerCore
import ExplorerSFTP

/// Opens SFTP connections for the app: the sign-in from the saved credentials, the server's key
/// checked against the keys the person trusted, and a sheet the first time.
enum SFTPConnector {
    /// Nothing typed or chosen, and nothing saved for the connection.
    enum MissingCredential: Error { case password, key }

    static func authentication(_ credentials: CloudCredentials) throws -> SFTPClient.Authentication {
        if let key = credentials.privateKey, !key.isEmpty { return .key(try SFTPKeyReader.read(key)) }
        if let password = credentials.password, !password.isEmpty { return .password(password) }
        throw SFTPError.authenticationFailed
    }

    /// Signs in and makes sure the start folder can be read; `window` is where the questions go.
    static func connect(_ connection: CloudConnection, credentials: CloudCredentials, window: NSWindow?,
                        knownHosts: SFTPKnownHosts = .shared) async throws -> (client: SFTPClient, root: String) {
        guard connection.provider == .sftp, let host = connection.host, !host.isEmpty,
              let user = connection.username, !user.isEmpty else { throw CloudFailure(.invalidConfiguration) }
        let port = connection.sftpPort
        let client = try await SFTPClient.connect(to: .init(host: host, port: port, user: user),
                                                  authentication: try authentication(credentials)) { type, fingerprint in
            await SFTPTrust.check(host: host, port: port, type: type, fingerprint: fingerprint, window: window, knownHosts: knownHosts)
        }
        do {
            let start = connection.startPath ?? ""
            let root = start.isEmpty ? try await client.home() : start
            guard try await client.item(at: root).isDirectory else { throw SFTPError.status(.noSuchFile, message: "") }
            return (client, root)
        } catch {
            await client.close()
            throw error
        }
    }
}

/// The question about a server's key. A key never seen asks the person (a sheet, which closes by
/// itself if the connection goes away); a key other than the one trusted stops the connection
/// with an alert that only informs.
@MainActor
enum SFTPTrust {
    /// Smoke test only: the answer to the question about a new key, and what was shown.
    static var answerForSmoke: Bool?
    static var shownForSmoke: [String] = []

    nonisolated static func check(host: String, port: Int, type: String, fingerprint: String, window: NSWindow?,
                                  knownHosts: SFTPKnownHosts) async -> SFTPClient.HostKeyVerdict {
        switch knownHosts.check(host: host, port: port, type: type, fingerprint: fingerprint) {
        case .trusted: return .trusted
        case .changed(let expected):
            await warnChanged(host: host, port: port, expected: expected, found: fingerprint, window: window)
            return .changed(expected: expected)
        case .unknown:
            guard await ask(host: host, port: port, type: type, fingerprint: fingerprint, window: window) else { return .rejected }
            do { try knownHosts.trust(host: host, port: port, type: type, fingerprint: fingerprint) } catch { return .rejected }
            return .trusted
        }
    }

    private static func ask(host: String, port: Int, type: String, fingerprint: String, window: NSWindow?) async -> Bool {
        // Without a window (the tree, a reading in the background) nobody is asked.
        guard let window, window.isVisible else { return false }
        if let answer = answerForSmoke { shownForSmoke.append("trust \(host):\(port) \(fingerprint)"); return answer }
        let alert = NSAlert()
        alert.messageText = L10n.text("sftp.trust.title")
        alert.informativeText = L10n.format("sftp.trust.detail", host, String(port)) + "\n\n" + L10n.text("sftp.trust.check")
        let key = NSTextField(wrappingLabelWithString: type + "\n" + fingerprint)
        key.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        key.isSelectable = true
        key.frame = NSRect(x: 0, y: 0, width: 360, height: 36)
        key.setAccessibilityIdentifier("sftp.trust.fingerprint")
        alert.accessoryView = key
        alert.addButton(withTitle: L10n.text("sftp.trust.button"))
        alert.addButton(withTitle: L10n.text("dialog.cancel"))
        return await withTaskCancellationHandler {
            await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
        } onCancel: {
            // The connection went away: the sheet closes, as refused.
            Task { @MainActor in
                if let sheet = window.attachedSheet, sheet === alert.window { window.endSheet(sheet, returnCode: .alertSecondButtonReturn) }
            }
        }
    }

    private static func warnChanged(host: String, port: Int, expected: String, found: String, window: NSWindow?) async {
        guard let window, window.isVisible else { return }
        if answerForSmoke != nil { shownForSmoke.append("changed \(host):\(port) \(expected) \(found)"); return }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = L10n.format("sftp.changed.title", host)
        alert.informativeText = L10n.format("sftp.changed.detail", expected, found)
        await alert.beginSheetModal(for: window)
    }
}

/// What to tell the person about an SFTP error or a refused key.
enum SFTPMessages {
    @MainActor static func text(for error: Error) -> String {
        if let refusal = error as? SFTPKeyReader.Refusal {
            switch refusal {
            case .passphraseProtected: return L10n.text("sftp.key.passphrase")
            case .unsupportedType(let type): return L10n.format("sftp.key.unsupported", type)
            case .unreadable: return L10n.text("sftp.key.unreadable")
            }
        }
        if let failure = error as? CloudFailure, failure.reason == .invalidConfiguration { return L10n.text("cloud.sftp.host_needed") }
        if let failure = error as? ArchiveFailure { return ArchiveBrowsing.message(for: failure) }
        guard let error = error as? SFTPError else { return L10n.text("cloud.error.io") }
        switch error {
        case .authenticationFailed: return L10n.text("sftp.error.authentication")
        case .hostKeyRejected: return L10n.text("sftp.error.rejected")
        case .hostKeyChanged: return L10n.text("sftp.error.changed")
        case .closedBeforeGreeting: return L10n.text("sftp.error.closed_before_greeting")
        case .timedOut: return L10n.text("sftp.error.timeout")
        case .unreachable: return L10n.text("sftp.error.unreachable")
        case .connectionLost, .badReply: return L10n.text("sftp.error.lost")
        case .cancelled: return ""
        case .status(let code, _):
            switch code {
            case .noSuchFile: return L10n.text("sftp.error.no_such_file")
            case .permissionDenied: return L10n.text("sftp.error.permission")
            default: return L10n.text("sftp.error.failure")
            }
        }
    }
}
