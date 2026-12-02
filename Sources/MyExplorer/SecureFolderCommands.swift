// SPDX-License-Identifier: Apache-2.0
import AppKit
import CryptoKit
import ExplorerCore
#if APP_STORE
/// The App Store build has no protected folders (docs/APP-STORE.md): the disk images they are
/// made of need hdiutil, out of the sandbox's reach. A protected folder shows as its one locked
/// row; opening it says that it opens in the version from the website.
@MainActor
final class SecureFolderCommands: NSObject {
    var onUnlock: ((URL) -> Void)?
    var onConceal: (([URL]) -> Void)?
    var onChange: (() -> Void)?
    var onRename: ((_ from: URL, _ to: URL) -> Void)?

    func observeSession() {}
    func addCommands(to menu: NSMenu) {}
    func isUnlocked(_ vault: URL) -> Bool { false }
    func sessionPlace(_ url: URL) -> (url: URL, selection: String?) { (url, nil) }
    func lockForExit() async -> Bool { true }
    func lockedPlace(_ url: URL) -> (vault: URL, rest: String)? { nil }
    func open(_ vault: URL, in window: NSWindow?, then: @escaping (URL) -> Void, otherwise: @escaping () -> Void = {}) {
        unlock(vault)
        otherwise()
    }
    func rename(_ vault: URL, to name: String) {}
    func lock(_ vault: URL) {}

    func unlock(_ vault: URL) {
        let alert = NSAlert()
        alert.messageText = L10n.text("vault.store_only")
        alert.informativeText = vault.lastPathComponent + "\n\n" + L10n.text("vault.store_only_detail")
        _ = DialogPlacement.runModal(alert.window) { alert.runModal() }
    }
}
#else

@MainActor
private final class PasswordConfirmation: NSObject {
    let password: NSSecureTextField
    let confirmation: NSSecureTextField
    let hint = NSTextField(wrappingLabelWithString: L10n.text("vault.mismatch"))

    init(password: NSSecureTextField, confirmation: NSSecureTextField) {
        self.password = password
        self.confirmation = confirmation
        super.init()
        hint.isHidden = true
        hint.textColor = .systemRed
    }

    @objc func submit(_ sender: NSButton) {
        guard !password.stringValue.isEmpty, password.stringValue == confirmation.stringValue else {
            hint.isHidden = false
            let field = password.stringValue.isEmpty ? password : confirmation
            field.selectText(nil)
            NSAccessibility.post(element: hint, notification: .announcementRequested,
                                 userInfo: [.announcement: hint.stringValue, .priority: NSAccessibilityPriorityLevel.high.rawValue])
            return
        }
        NSApp.stopModal(withCode: .alertFirstButtonReturn)
    }
}

@MainActor
final class SecureFolderCommands: NSObject, NSMenuItemValidation {
    var onUnlock: ((URL) -> Void)?
    var onConceal: (([URL]) -> Void)?
    var onChange: (() -> Void)?
    /// An open folder took a new name (its package with it): the tabs inside follow.
    var onRename: ((_ from: URL, _ to: URL) -> Void)?
    private let service: SecureFolderService
    /// The folders this app opened: each package and the folder it is open as, beside it.
    private var mounts: [URL: URL] = [:]
    /// The packages the app knows of, to tell an address inside a locked folder without the disk.
    private var known: [URL] = []
    private var operation: Task<Void, Never>?
    private var generation = 0
    private var locking = 0
    private weak var promptWindow: NSWindow?
    /// The password sheet on a window, to take it down when the folders are locked meanwhile.
    private var promptSheet: (parent: NSWindow, sheet: NSWindow)?
    /// "I forgot the master password" was pressed in a prompt: the flow starts once that operation ends.
    private var forgotRequested = false
    /// Smoke test only: answers every question (its title, the fields asked, the buttons) with the
    /// button pressed (0, 1, 2…) and the values typed, instead of showing it.
    var answerForSmoke: ((_ title: String, _ fields: [String], _ buttons: [String]) -> (button: Int, values: [String]))?
    /// Smoke test only: the folders a search would find, instead of Spotlight.
    var searchForSmoke: [URL]?
    var messagesForSmoke: [String] = []
    /// The time with no key or click in the app (Options › General). The clock only has to go
    /// forward; a smoke run puts its own in.
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private lazy var idle = SecureFolderIdleLock(now: clock())
    private var activityMonitor: Any?
    private var idleTimer: Timer?

    init(service: SecureFolderService = .shared) {
        self.service = service
        super.init()
    }

    func observeSession() {
        lockAll(reason: .launch) // Recover mounts and mount points left behind by a previous process.
        observeActivity()
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(sessionLocked),
            name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.willSleepNotification] {
            center.addObserver(self, selector: #selector(sessionLocked), name: name, object: nil)
        }
    }

    /// Notes every key and click of the app, and looks every few seconds whether the open
    /// folders have been left alone for the time chosen in Options.
    func observeActivity() {
        guard activityMonitor == nil else { return }
        activityMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.noteActivity() }
            return event
        }
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.checkIdle() } }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        idleTimer = timer
    }

    func noteActivity() { idle.noteActivity(at: clock()) }
    /// When the last key or click was noted, on `clock`.
    var lastActivity: TimeInterval { idle.lastActivity }

    /// Locks every open folder once the chosen time went by with no key or click.
    func checkIdle() {
        guard !mounts.isEmpty, locking == 0,
              idle.isDue(at: clock(), minutes: ExplorerStyle.browserPreferences.idleLockMinutes) else { return }
        lockAll(reason: .idle)
    }

    func addCommands(to menu: NSMenu) {
        menu.addItem(.separator())
        for (key, action) in [("vault.protect", #selector(chooseFolder)),
                              ("vault.unlock", #selector(chooseVault)),
                              ("vault.lock", #selector(lockOpened))] {
            menu.addItem(withTitle: L10n.text(key), action: action, keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: L10n.text("vault.rebind.menu"), action: #selector(rebindFolders(_:)), keyEquivalent: "").target = self
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(lockOpened) { return !mounts.isEmpty && locking == 0 }
        return operation == nil && locking == 0
    }

    private func selectFolder(vault: Bool) -> URL? {
        let panel = NSOpenPanel()
        panel.title = L10n.text(vault ? "vault.unlock" : "vault.protect")
        panel.canChooseFiles = vault
        panel.canChooseDirectories = true
        panel.canCreateDirectories = !vault
        panel.allowsMultipleSelection = false
        return DialogPlacement.runModal(panel, present: { panel.runModal() }) == .OK ? panel.url : nil
    }

    @objc private func chooseFolder(_ sender: Any?) {
        if let url = selectFolder(vault: false) { protect(url) }
    }

    @objc private func chooseVault(_ sender: Any?) {
        if let url = selectFolder(vault: true) { unlock(url) }
    }

    private func run(_ work: @escaping @MainActor (Int) async throws -> Void) {
        guard operation == nil, locking == 0 else { NSSound.beep(); return }
        let expected = generation
        operation = Task {
            do { try await work(expected) }
            catch { if expected == generation { report(error) } }
            operation = nil
            if forgotRequested, expected == generation {
                forgotRequested = false
                forgotMaster()
            }
        }
    }

    func protect(_ url: URL) {
        run { [self] expected in
            // Where the folder is decides first: no password is asked for one that cannot be
            // protected. Off the main thread: on a network volume the check may have to wait.
            if let problem = await Task.detached(priority: .userInitiated, operation: { SecureFolderService.locationProblem(url) }).value {
                throw problem
            }
            var newMaster: String?
            if !(await service.hasMasterPassword) {
                guard let password = try await setMasterPassword(expected: expected, detail: url.path) else { return }
                newMaster = password
            }
            let keys = newMaster == nil ? ["vault.master", "vault.new", "vault.confirm"] : ["vault.new", "vault.confirm"]
            guard generation == expected,
                  let values = prompt("vault.protect", keys, detail: url.path + "\n\n" + L10n.text("vault.close_files")) else { return }
            let folderPassword = values[values.count - 2]
            guard generation == expected else { return }
            _ = try await service.protect(url, password: folderPassword, masterPassword: newMaster ?? values[0])
            onConceal?([url])
            await refreshKnown()
            onChange?()
        }
    }

    /// From the File menu: the folder opens in the window in front.
    func unlock(_ vault: URL) {
        open(vault, in: NSApp.keyWindow ?? NSApp.mainWindow) { [weak self] in self?.onUnlock?($0) }
    }

    /// Opens a protected folder for a window and hands over the folder it is open as, beside its
    /// package. Open already, nothing is asked; locked, the password is asked on a sheet of the
    /// window. `otherwise` is called when the folder was not opened (cancelled, refused, an error).
    func open(_ vault: URL, in window: NSWindow?, then: @escaping (URL) -> Void, otherwise: @escaping () -> Void = {}) {
        if let mount = SecureFolderMounts.shared.mountPoint(ofVault: vault), locking == 0 { then(mount); return }
        guard operation == nil, locking == 0 else { NSSound.beep(); otherwise(); return }
        run { [self] expected in
            var entered = false
            defer { if !entered { otherwise() } }
            guard SecureFolderService.isVault(vault) else { message("vault.select"); return }
            let name = SecureFolderService.folderName(ofVault: vault)
            var opened: URL?
            // The fingerprint first, for a folder whose key is kept for it. Cancelled, refused or
            // no longer opening the folder, the password is asked.
            if let key = await service.touchIDKey(for: vault, reason: L10n.format("vault.touch_id.reason", name)) {
                guard expected == generation else { return }
                opened = try await service.unlock(vault, with: key)
            }
            if opened == nil {
                guard expected == generation else { return }
                let kept = service.offersTouchID ? await service.keepsTouchID(vault) : nil
                guard let answer = await askToOpen(name, touchID: kept, in: window), expected == generation else { return }
                opened = try await service.unlock(vault, password: answer.password, touchID: answer.touchID)
            }
            guard let mount = opened else { return }
            mounts[vault.standardizedFileURL] = mount
            noteActivity()
            await refreshKnown()
            onChange?()
            if expected == generation { entered = true; then(mount) }
        }
    }

    func isUnlocked(_ vault: URL) -> Bool { openKey(vault) != nil }

    /// The package as this app noted it when it opened the folder, whichever path names it now.
    private func openKey(_ vault: URL) -> URL? {
        let key = vault.standardizedFileURL
        if mounts[key] != nil { return key }
        let resolved = key.resolvingSymlinksInPath().path
        return mounts.keys.first { $0.resolvingSymlinksInPath().path == resolved }
    }

    /// The locked protected folder that an address leads into (`Parent/Name/…` while only
    /// `Parent/Name.myexplorervault` exists), among the folders the app knows of, and the rest of
    /// the address inside it. No disk access: the caller checks that nothing else has the folder's name.
    func lockedPlace(_ url: URL) -> (vault: URL, rest: String)? {
        guard url.isFileURL else { return nil }
        // A favorite is kept by its resolved path (/private/tmp), a folder maybe as it was typed (/tmp).
        func plain(_ url: URL) -> String { SecureFolderMounts.plain(url.standardizedFileURL.path) }
        let path = plain(url)
        for vault in known where SecureFolderMounts.shared.mountPoint(ofVault: vault) == nil {
            let folder = plain(vault.deletingPathExtension())
            if path == folder || path.hasPrefix(folder + "/") { return (vault, String(path.dropFirst(folder.count))) }
        }
        return nil
    }

    private func refreshKnown() async {
        known = await service.knownFolders().filter { $0.binding != .missing }.map(\.url.standardizedFileURL)
    }

    /// Renames an open folder: its mount point and its package together.
    func rename(_ vault: URL, to name: String) {
        run { [self] _ in
            guard let key = openKey(vault), let old = mounts[key] else { return }
            let renamed = try await service.rename(vault, to: name)
            mounts.removeValue(forKey: key)
            mounts[renamed.vault.standardizedFileURL] = renamed.folder
            await refreshKnown()
            onRename?(old, renamed.folder)
            onChange?()
        }
    }

    func lock(_ vault: URL) {
        run { [self] _ in
            guard let key = openKey(vault), let opened = mounts[key] else { return }
            // Renamed from outside the app while open, it is where the mount table says.
            let mount = SecureFolderMounts.shared.mountPoint(ofVault: key) ?? opened
            onConceal?([mount])
            do {
                do { try await service.lock(vault) }
                catch SecureFolderDiskError.inUse(let folder) {
                    // The tabs have left already; kept open, the folder stays listed as open.
                    guard confirmForce(folder) else { onChange?(); return }
                    try await service.lock(vault, force: true)
                }
            } catch {
                onChange?()
                throw error
            }
            mounts.removeValue(forKey: key)
            await refreshKnown()
            onChange?()
        }
    }

    func reset(_ vault: URL) {
        run { [self] _ in
            guard let passwords = prompt("vault.reset", ["vault.master", "vault.new", "vault.confirm"], detail: vault.lastPathComponent) else { return }
            try await service.resetPassword(vault, masterPassword: passwords[0], newPassword: passwords[1])
        }
    }

    @objc func configureMaster(_ sender: Any?) {
        run { [self] expected in
            let active = await service.hasMasterPassword
            guard expected == generation else { return }
            if active {
                let choice = NSAlert()
                choice.messageText = L10n.text("vault.master")
                for key in ["vault.change", "vault.disable", "dialog.cancel", "vault.forgot"] {
                    choice.addButton(withTitle: L10n.text(key))
                }
                let response = answerForSmoke.map { NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                    + $0("vault.master", [], ["vault.change", "vault.disable", "dialog.cancel", "vault.forgot"]).button) } ?? runModal(choice)
                if response.rawValue == NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1 { forgotRequested = true; return }
                if response == .alertSecondButtonReturn {
                    guard let password = prompt("vault.disable", ["vault.current"])?.first else { return }
                    try await service.configureMasterPassword(current: password, new: nil)
                    return
                }
                guard response == .alertFirstButtonReturn else { return }
            }
            _ = try await setMasterPassword(expected: expected)
        }
    }

    private func setMasterPassword(expected: Int, detail: String = "") async throws -> String? {
        let stored = await service.hasStoredMasterPassword
        let keys = stored ? ["vault.current", "vault.new", "vault.confirm"] : ["vault.new", "vault.confirm"]
        guard generation == expected, let values = prompt("vault.master", keys, detail: detail) else { return nil }
        let password = values[values.count - 2]
        guard generation == expected else { return nil }
        try await service.configureMasterPassword(current: stored ? values[0] : nil, new: password)
        return password
    }

    private struct PasswordForm {
        let alert: NSAlert
        let fields: [NSSecureTextField]
        let validation: PasswordConfirmation?
        let offersForgot: Bool
        /// "Open with Touch ID", in the question that opens a folder on a Mac with fingerprints.
        var touchID: NSButton?
    }

    /// The answer of the smoke test to a password question, when it answers them.
    private func smokeAnswer(_ title: String, _ keys: [String], offersForgot: Bool) -> [String]?? {
        guard let answer = answerForSmoke else { return nil }
        let buttons = ["dialog.confirm", "dialog.cancel"] + (offersForgot ? ["vault.forgot"] : [])
        let (button, values) = answer(title, keys, buttons)
        if button == 2, offersForgot { forgotRequested = true; return .some(nil) }
        return .some(button == 0 ? values : nil)
    }

    private func passwordForm(_ title: String, _ keys: [String], detail: String, offersForgot: Bool, touchID: Bool? = nil) -> PasswordForm {
        let alert = NSAlert()
        alert.messageText = L10n.text(title)
        alert.informativeText = detail
        // NSAlert uses the accessory's frame when sizing the modal. Give it the
        // full measured form, including space around the native focus ring.
        let labels = keys.map { NSTextField(labelWithString: L10n.text($0)) }
        let fields = labels.map { label in
            let field = NSSecureTextField()
            field.setAccessibilityLabel(label.stringValue)
            return field
        }
        let padding: CGFloat = 8
        let width = max(320, labels.map { ceil($0.intrinsicContentSize.width) }.max() ?? 0)
        let form = NSView()
        var y = padding
        let validation = keys.last == "vault.confirm"
            ? PasswordConfirmation(password: fields[fields.count - 2], confirmation: fields[fields.count - 1]) : nil
        var box: NSButton?
        if let touchID {
            let button = NSButton(checkboxWithTitle: L10n.text("vault.touch_id"), target: nil, action: nil)
            button.state = touchID ? .on : .off
            button.setAccessibilityIdentifier("vault.touchID")
            button.frame = NSRect(x: padding, y: y, width: width, height: ceil(button.intrinsicContentSize.height))
            form.addSubview(button)
            y = button.frame.maxY + 12
            box = button
        }
        if let hint = validation?.hint {
            hint.preferredMaxLayoutWidth = width
            hint.frame = NSRect(x: padding, y: y, width: width, height: ceil(hint.intrinsicContentSize.height))
            form.addSubview(hint)
            y = hint.frame.maxY + 8
        }
        for index in labels.indices.reversed() {
            let field = fields[index]
            let label = labels[index]
            field.frame = NSRect(x: padding, y: y, width: width, height: ceil(field.intrinsicContentSize.height))
            y = field.frame.maxY + 10
            label.frame = NSRect(x: padding, y: y, width: width, height: ceil(label.intrinsicContentSize.height))
            y = label.frame.maxY + (index == 0 ? padding : 14)
        }
        form.setFrameSize(NSSize(width: width + 2 * padding, height: y))
        for (label, field) in zip(labels, fields) {
            form.addSubview(label)
            form.addSubview(field)
        }
        alert.accessoryView = form
        let submit = alert.addButton(withTitle: L10n.text("dialog.confirm"))
        if let validation {
            submit.target = validation
            submit.action = #selector(PasswordConfirmation.submit(_:))
        }
        alert.addButton(withTitle: L10n.text("dialog.cancel"))
        if offersForgot { alert.addButton(withTitle: L10n.text("vault.forgot")) }
        alert.window.initialFirstResponder = fields.first
        return PasswordForm(alert: alert, fields: fields, validation: validation, offersForgot: offersForgot, touchID: box)
    }

    private func prompt(_ title: String, _ keys: [String], detail: String = "") -> [String]? {
        // Where the master password is asked, there is a way out for one forgotten.
        let offersForgot = keys.contains { ["vault.master", "vault.current", "vault.either"].contains($0) }
        if let answered = smokeAnswer(title, keys, offersForgot: offersForgot) { return answered }
        let form = passwordForm(title, keys, detail: detail, offersForgot: offersForgot)
        let response = withExtendedLifetime(form.validation, { runModal(form.alert) })
        if response == .alertThirdButtonReturn, offersForgot { forgotRequested = true; return nil }
        guard response == .alertFirstButtonReturn else { return nil }
        return form.fields.map(\.stringValue)
    }

    /// The password of a folder being opened, on a sheet of the window it opens in (app-modal when
    /// there is no window to hang it on). `touchID`: whether the "Open with Touch ID" box starts
    /// checked, nil on a Mac (or in a build) where a fingerprint cannot open folders: no box then.
    private func askToOpen(_ name: String, touchID: Bool?, in window: NSWindow?) async -> (password: String, touchID: Bool?)? {
        if let answer = answerForSmoke {
            // The box is one more field for the smoke test, answered "on" or "off".
            let (button, values) = answer("vault.unlock", ["vault.either"] + (touchID == nil ? [] : ["vault.touch_id"]),
                                          ["dialog.confirm", "dialog.cancel", "vault.forgot"])
            if button == 2 { forgotRequested = true; return nil }
            guard button == 0, let password = values.first else { return nil }
            let box = touchID.map { kept in values.count > 1 && ["on", "off"].contains(values[1]) ? values[1] == "on" : kept }
            return (password, box)
        }
        let form = passwordForm("vault.unlock", ["vault.either"], detail: name, offersForgot: true, touchID: touchID)
        let response: NSApplication.ModalResponse
        if let window, window.isVisible, window.attachedSheet == nil {
            promptSheet = (window, form.alert.window)
            response = await form.alert.beginSheetModal(for: window)
            promptSheet = nil
        } else {
            response = runModal(form.alert)
        }
        if response == .alertThirdButtonReturn { forgotRequested = true; return nil }
        guard response == .alertFirstButtonReturn else { return nil }
        return (form.fields[0].stringValue, form.touchID.map { $0.state == .on })
    }

    /// Another app has a file of the folder open: whether to lock it all the same.
    private func confirmForce(_ folder: URL) -> Bool {
        choose("vault.in_use.title", detail: L10n.format("vault.in_use.detail", folder.lastPathComponent) + "\n\n" + L10n.text("vault.in_use.loss"),
               buttons: ["vault.in_use.force", "dialog.cancel"], style: .warning) == 0
    }

    /// A question with buttons only; the index of the button pressed.
    private func choose(_ title: String, detail: String, buttons: [String], style: NSAlert.Style = .informational) -> Int {
        if let answer = answerForSmoke { return answer(title, [], buttons).button }
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = L10n.text(title)
        alert.informativeText = detail
        for key in buttons { alert.addButton(withTitle: L10n.text(key)) }
        return runModal(alert).rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    }

    // MARK: A forgotten master password

    /// The protected folders of this Mac: the ones the app noted, and those Spotlight finds
    /// (folders protected before the app noted them). Spotlight may miss folders out of its index.
    private func searchFolders() async -> [URL] {
        if let found = searchForSmoke { return found }
        return await Task.detached(priority: .userInitiated) { () -> [URL] in
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
            process.arguments = ["kMDItemFSName == '*.myexplorervault'c"]
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return [] }
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: output, as: UTF8.self).split(separator: "\n").map { URL(fileURLWithPath: String($0), isDirectory: true) }
                .filter { SecureFolderService.isVault($0) }
        }.value
    }

    /// Nobody can recover a master password, the app included: a new one is made. The folders keep
    /// opening with their own passwords; each is then bound to the new master with its password.
    func forgotMaster() {
        run { [self] expected in
            let folders = await service.knownFolders(adding: await searchFolders()).filter { $0.binding != .missing }
            guard expected == generation else { return }
            var detail = L10n.text("vault.forgot.detail")
            if folders.isEmpty {
                detail = L10n.text("vault.forgot.none")
            } else {
                detail += "\n\n" + L10n.text("vault.forgot.found") + "\n" + folders.map { "• " + $0.url.deletingPathExtension().lastPathComponent }.joined(separator: "\n")
            }
            guard choose("vault.forgot.title", detail: detail, buttons: ["vault.forgot.create", "dialog.cancel"], style: .warning) == 0,
                  let values = prompt("vault.forgot.create", ["vault.new", "vault.confirm"]), expected == generation else { return }
            let master = values[0]
            try await service.resetMasterPassword(new: master)
            onChange?()
            try await rebindLoop(master: master, expected: expected)
        }
    }

    /// Continues binding the folders to the master password, later (File menu).
    @objc func rebindFolders(_ sender: Any?) {
        run { [self] expected in
            guard await service.hasMasterPassword else { message("vault.rebind.no_master"); return }
            guard let master = prompt("vault.rebind.title", ["vault.master"])?.first, expected == generation else { return }
            guard !(await service.knownFolders().isEmpty) else { message("vault.rebind.done"); return }
            try await rebindLoop(master: master, expected: expected)
        }
    }

    private func rebindLoop(master: String, expected: Int) async throws {
        var offeredPrevious = false
        var skipped = Set<UUID>()
        while expected == generation {
            let pending = await service.knownFolders().filter { $0.binding != .current && !skipped.contains($0.id) }
            // The old master, once: every folder it opens in one step.
            if !offeredPrevious, await service.hasPreviousMaster, pending.contains(where: { $0.binding == .previousMaster }) {
                offeredPrevious = true
                let names = pending.filter { $0.binding == .previousMaster }.map { "• " + $0.url.deletingPathExtension().lastPathComponent }
                let answer = choose("vault.rebind.title", detail: L10n.text("vault.rebind.previous_detail") + "\n" + names.joined(separator: "\n"),
                                    buttons: ["vault.rebind.previous", "vault.rebind.one_by_one"])
                if answer == 0, let old = prompt("vault.rebind.previous", ["vault.previous_master"])?.first {
                    do {
                        let count = try await service.rebindAll(previousMasterPassword: old, masterPassword: master)
                        message("vault.rebind.title", detail: L10n.format("vault.rebind.rebound_all", L10n.current.number(count)))
                    } catch { report(error) }
                    continue
                }
            }
            guard let folder = pending.first else {
                message("vault.rebind.done")
                return
            }
            let name = folder.url.deletingPathExtension().lastPathComponent
            if folder.binding == .missing {
                if choose("vault.rebind.title", detail: L10n.format("vault.rebind.missing", name), buttons: ["vault.rebind.forget", "vault.rebind.skip"]) == 0 {
                    try await service.forgetFolder(folder.id)
                } else { skipped.insert(folder.id) }
                continue
            }
            // Found by a search, it may already open with the master.
            if folder.binding == .unknown, await service.opensWithMaster(folder.url, masterPassword: master) { continue }
            let answer = choose("vault.rebind.title", detail: L10n.format("vault.rebind.folder", name) + "\n\n" + L10n.text("vault.rebind.loss"),
                                buttons: ["vault.rebind.type", "vault.rebind.skip", "vault.rebind.stop"])
            if answer == 2 { return }
            guard answer == 0, let password = prompt("vault.rebind.type", ["vault.folder_password"], detail: name)?.first else {
                skipped.insert(folder.id); continue
            }
            do { try await service.rebind(folder.url, folderPassword: password, masterPassword: master) }
            catch { report(error) }
        }
    }

    private func message(_ key: String, detail: String = "") {
        if let answer = answerForSmoke { _ = answer(key, [], []); messagesForSmoke.append(detail); return }
        let alert = NSAlert()
        alert.messageText = L10n.text(key)
        alert.informativeText = detail
        _ = runModal(alert)
    }

    private func runModal(_ alert: NSAlert) -> NSApplication.ModalResponse {
        promptWindow = alert.window
        defer { promptWindow = nil }
        return DialogPlacement.runModal(alert.window) { alert.runModal() }
    }

    private func report(_ error: Error) {
        let detail: String
        switch error {
        case CryptoKitError.authenticationFailure:
            detail = L10n.text("vault.bad_password")
        case let error as SecureFolderDiskError:
            switch error {
            case .unsupportedLocation: detail = L10n.text("vault.location")
            case .synchronizedLocation: detail = L10n.text("vault.synchronized")
            case .unsupportedItem: detail = L10n.text("vault.item")
            case .sourceChanged: detail = L10n.text("vault.changed")
            case .verificationFailed: detail = L10n.text("vault.verification")
            case .diskUtilityFailed(let code): detail = L10n.format("vault.utility", String(code))
            case .recoveryRequired(let url): detail = L10n.format("vault.recovery", url.path)
            case .nameTaken(let url): detail = L10n.format("vault.name_taken", url.lastPathComponent)
            case .mountPointDenied(let url): detail = L10n.format("vault.place_denied", url.lastPathComponent, url.deletingLastPathComponent().path)
            case .attachFailed(let url, let code): detail = L10n.format("vault.attach_failed", url.lastPathComponent, String(code))
            case .inUse(let url): detail = L10n.format("vault.in_use.detail", url.lastPathComponent)
            case .ancestorMoved(let now, let opened):
                let moved = SecureFolderMounts.movedAncestor(from: opened, to: now)
                detail = L10n.format("vault.ancestor_moved", now.lastPathComponent, moved?.now.lastPathComponent ?? "", moved?.was.path ?? opened.deletingLastPathComponent().path)
            }
        default:
            detail = error.localizedDescription
        }
        message("vault.error", detail: detail)
    }

    /// What is saved for a tab at `url`, for the next launch: a place inside an open protected
    /// folder is saved as the folder above it, with the protected folder (locked by then) selected.
    func sessionPlace(_ url: URL) -> (url: URL, selection: String?) {
        guard let package = mounts.first(where: { Self.contains(url, in: SecureFolderMounts.shared.mountPoint(ofVault: $0.key) ?? $0.value) })?.key else {
            return (url, nil)
        }
        return (package.deletingLastPathComponent(), package.lastPathComponent)
    }

    @objc private func sessionLocked(_ sender: Notification) {
        let reason: SecureFolderLockReason = sender.name == NSWorkspace.willSleepNotification ? .sleep
            : sender.name == NSWorkspace.sessionDidResignActiveNotification ? .userSwitched : .screenLocked
        lockAll(reason: reason)
    }
    @objc private func lockOpened(_ sender: Any?) { lockAll(reason: .manual) }

    /// Locks every open folder. The reason decides what happens to one that another app still
    /// has a file open in: asked by the person, it is said and they decide; with the screen
    /// locked, the Mac going to sleep, another user coming in, the idle time over or the app
    /// quitting, it is locked all the same.
    func lockAll(reason: SecureFolderLockReason = .manual) {
        invalidate()
        Task { _ = await finishLock(reason) }
    }

    func lockForExit() async -> Bool {
        invalidate()
        return await finishLock(.quit)
    }

    private func invalidate() {
        generation += 1
        operation?.cancel()
        locking += 1
        if let window = promptWindow, NSApp.modalWindow === window { NSApp.abortModal() }
        if let asking = promptSheet { asking.parent.endSheet(asking.sheet, returnCode: .abort) }
        if !mounts.isEmpty { onConceal?(mounts.map { SecureFolderMounts.shared.mountPoint(ofVault: $0.key) ?? $0.value }) }
    }

    private func finishLock(_ reason: SecureFolderLockReason) async -> Bool {
        defer { locking -= 1 }
        await operation?.value
        var force = reason.forcesWithoutAsking
        while true {
            do {
                try await service.lockAll(force: force)
                mounts.removeAll()
                await refreshKnown()
                onChange?()
                return true
            } catch {
                // What could not be unmounted stays open, and stays listed as such.
                mounts = mounts.filter { SecureFolderMounts.shared.mountPoint(ofVault: $0.key) != nil }
                onChange?()
                if !force, case SecureFolderDiskError.inUse(let folder) = error {
                    guard confirmForce(folder) else { return false }
                    force = true
                    continue
                }
                report(error)
                return false
            }
        }
    }
}
#endif

extension SecureFolderCommands {
    nonisolated static func contains(_ url: URL, in root: URL, resolving: Bool = true) -> Bool {
        guard url.isFileURL else { return false }
        let path = url.standardizedFileURL.path
        let prefix = root.standardizedFileURL.path
        if path == prefix || path.hasPrefix(prefix + "/") { return true }
        guard resolving else { return false }
        // Sessions retain the path entered by the user, including symbolic links.
        // Compare filesystem identities while the volume is still mounted.
        var relation: FileManager.URLRelationship = .other
        let target = url.resolvingSymlinksInPath()
        do {
            try FileManager.default.getRelationship(&relation, ofDirectoryAt: root.resolvingSymlinksInPath(), toItemAt: target)
            return relation == .contains || relation == .same
        } catch {
            return false
        }
    }
}
