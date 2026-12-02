// SPDX-License-Identifier: Apache-2.0
import AppKit
import ExplorerCore
import ExplorerLocalization

#if APP_STORE
/// The App Store updates the app, so Options has no update controls; protected folders are not
/// part of that build either (docs/APP-STORE.md).
typealias OptionsUpdater = Never
#else
typealias OptionsUpdater = GitHubUpdater
#endif

@MainActor
final class OptionsSettingsController: DialogWindowController {
    #if !APP_STORE
    private let updates = NSButton(checkboxWithTitle: L10n.text("updates.option"), target: nil, action: nil)
    private let updateStatus = NSTextField(wrappingLabelWithString: "")
    private let updater: GitHubUpdater?
    let fileViewer = NSButton(checkboxWithTitle: L10n.text("options.file_viewer"), target: nil, action: nil)
    /// Asks before the system setting changes; a smoke run answers by itself.
    var confirmFileViewer: (NSWindow?, @escaping (Bool) -> Void) -> Void = { window, done in
        let alert = NSAlert()
        alert.messageText = L10n.text("options.file_viewer")
        alert.informativeText = L10n.text("options.file_viewer_help")
        alert.addButton(withTitle: L10n.text("options.file_viewer_confirm"))
        alert.addButton(withTitle: L10n.text("dialog.cancel"))
        if let window { alert.beginSheetModal(for: window) { done($0 == .alertFirstButtonReturn) } }
        else { done(alert.runModal() == .alertFirstButtonReturn) }
    }
    #endif
    let confirmDeletion: NSButton
    let recordMacroTiming = NSButton(checkboxWithTitle: L10n.text("options.record_macro_timing"), target: nil, action: nil)
    let selectNextAfterDeletion = NSButton(checkboxWithTitle: L10n.text("options.select_next_after_deletion"), target: nil, action: nil)
    let restoreFolder: NSButton
    let restoreTabs: NSButton
    let expandTree: NSButton
    let autoplayMedia: NSButton
    var onExpandTreeChange: (() -> Void)?
    var onChange: (() -> Void)?
    var onMasterPassword: (() -> Void)?
    var onConnectAssistant: (() -> Void)?
    var onShowFonts: (() -> Void)?
    /// Options › Folder access…, in the App Store build (the sandbox).
    var onFolderAccess: (() -> Void)?
    /// The language of the interface is chosen here; the window is no place for a control that
    /// is used once.
    var onLanguageChange: ((AppLanguage) -> Void)?
    private let language = NSPopUpButton()
    let gitInApp = NSButton(checkboxWithTitle: L10n.text("git.run_in_app"), target: nil, action: nil)
    let gitName = NSTextField(string: "")
    let gitEmail = NSTextField(string: "")
    private let gitIdentityStatus = NSTextField(wrappingLabelWithString: "")
    private var gitHelpLabels: [NSTextField] = []
    private var gitStack: NSStackView?
    let showFavorites = NSButton(checkboxWithTitle: L10n.text("options.show_favorites"), target: nil, action: nil)
    let showRecents = NSButton(checkboxWithTitle: L10n.text("options.show_recents"), target: nil, action: nil)
    let recentLimit = NSPopUpButton()
    /// After how long with no key or click the open protected folders are locked (the direct version).
    let idleLock = NSPopUpButton()
    private let preferences: StartupPreferences
    private let sessionPreferences: SessionPreferences

    init(preferences: StartupPreferences, sessionPreferences: SessionPreferences, updater: OptionsUpdater? = nil) {
        #if !APP_STORE
        self.updater = updater
        #endif
        self.preferences = preferences
        self.sessionPreferences = sessionPreferences
        confirmDeletion = NSButton(checkboxWithTitle: L10n.text("options.confirm_deletion"), target: nil, action: nil)
        restoreTabs = NSButton(checkboxWithTitle: L10n.text("options.restore_tabs"), target: nil, action: nil)
        restoreFolder = NSButton(checkboxWithTitle: L10n.text("options.restore_folder"), target: nil, action: nil)
        expandTree = NSButton(checkboxWithTitle: L10n.text("options.expand_tree"), target: nil, action: nil)
        autoplayMedia = NSButton(checkboxWithTitle: L10n.text("options.autoplay_media"), target: nil, action: nil)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 684),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = L10n.text("options.title")
        window.isReleasedWhenClosed = false
        super.init(window: window)
        confirmDeletion.target = self
        confirmDeletion.action = #selector(deletionChanged)
        confirmDeletion.state = ExplorerStyle.browserPreferences.confirmDeletion ? .on : .off
        confirmDeletion.setAccessibilityIdentifier("options.confirmDeletion")
        selectNextAfterDeletion.target = self
        selectNextAfterDeletion.action = #selector(selectNextChanged)
        selectNextAfterDeletion.state = ExplorerStyle.browserPreferences.selectNextAfterDeletion ? .on : .off
        selectNextAfterDeletion.setAccessibilityIdentifier("options.selectNextAfterDeletion")
        let selectNextHelp = NSTextField(wrappingLabelWithString: L10n.text("options.select_next_after_deletion_help"))
        selectNextHelp.textColor = .secondaryLabelColor
        recordMacroTiming.target = self
        recordMacroTiming.action = #selector(macroTimingChanged)
        recordMacroTiming.state = ExplorerStyle.browserPreferences.recordMacroTiming ? .on : .off
        recordMacroTiming.setAccessibilityIdentifier("options.recordMacroTiming")
        let macroTimingHelp = NSTextField(wrappingLabelWithString: L10n.text("options.record_macro_timing_help"))
        macroTimingHelp.textColor = .secondaryLabelColor
        expandTree.target = self
        expandTree.action = #selector(expandTreeChanged)
        expandTree.state = ExplorerStyle.browserPreferences.expandTreeToOpenFolder ? .on : .off
        expandTree.setAccessibilityIdentifier("options.expandTree")
        let expandTreeHelp = NSTextField(wrappingLabelWithString: L10n.text("options.expand_tree_help"))
        expandTreeHelp.textColor = .secondaryLabelColor
        autoplayMedia.target = self
        autoplayMedia.action = #selector(autoplayMediaChanged)
        autoplayMedia.state = ExplorerStyle.browserPreferences.autoplayMedia ? .on : .off
        autoplayMedia.setAccessibilityIdentifier("options.autoplayMedia")
        let autoplayHelp = NSTextField(wrappingLabelWithString: L10n.text("options.autoplay_media_help"))
        autoplayHelp.textColor = .secondaryLabelColor
        restoreTabs.target = self; restoreTabs.action = #selector(tabsChanged)
        restoreTabs.state = sessionPreferences.restoreTabs ? .on : .off
        restoreTabs.setAccessibilityIdentifier("options.restoreTabs")
        restoreFolder.isEnabled = !sessionPreferences.restoreTabs
        restoreFolder.target = self; restoreFolder.action = #selector(changed)
        restoreFolder.state = preferences.restoreLastFolder ? .on : .off
        restoreFolder.setAccessibilityIdentifier("options.restoreLastFolder")
        let help = NSTextField(wrappingLabelWithString: L10n.text("options.restore_help"))
        help.textColor = .secondaryLabelColor
        let fonts = NSButton(title: L10n.text("font.title"), target: self, action: #selector(showFonts))
        fonts.bezelStyle = .rounded
        let tabsHelp = NSTextField(wrappingLabelWithString: L10n.text("options.restore_tabs_help"))
        tabsHelp.textColor = .secondaryLabelColor
        #if !APP_STORE
        let master = NSButton(title: L10n.text("vault.master"), target: self, action: #selector(configureMaster))
        idleLock.addItems(withTitles: SecureFolderIdleLock.choices.map {
            $0 == 0 ? L10n.text("options.idle_lock.never")
                : L10n.format("options.idle_lock.minutes", NumberFormatter.localizedString(from: NSNumber(value: $0), number: .none))
        })
        idleLock.selectItem(at: SecureFolderIdleLock.choices.firstIndex(of: ExplorerStyle.browserPreferences.idleLockMinutes) ?? 0)
        idleLock.target = self; idleLock.action = #selector(idleLockChanged)
        idleLock.setAccessibilityLabel(L10n.text("options.idle_lock"))
        idleLock.setAccessibilityIdentifier("options.idleLock")
        let idleRow = NSStackView(views: [NSTextField(labelWithString: L10n.text("options.idle_lock")), idleLock])
        idleRow.spacing = 10
        let idleHelp = NSTextField(wrappingLabelWithString: L10n.text("options.idle_lock_help"))
        idleHelp.textColor = .secondaryLabelColor
        fileViewer.target = self
        fileViewer.action = #selector(fileViewerChanged)
        fileViewer.setAccessibilityIdentifier("options.fileViewer")
        refreshFileViewer()
        let fileViewerHelp = NSTextField(wrappingLabelWithString: L10n.text("options.file_viewer_help"))
        fileViewerHelp.textColor = .secondaryLabelColor
        updates.target = self
        updates.action = #selector(toggleUpdates)
        updates.isEnabled = updater?.canChangePreference == true
        updates.state = updater?.enabled == true ? .on : .off
        updates.setAccessibilityIdentifier("options.automaticUpdates")
        let checkNow = NSButton(title: L10n.text("updates.check_now"), target: self, action: #selector(checkForUpdates))
        checkNow.setAccessibilityIdentifier("options.checkForUpdates")
        checkNow.isEnabled = updater?.canCheckNow == true
        let updateControls = NSStackView(views: [updates, checkNow])
        updateControls.spacing = 12
        updateStatus.textColor = .secondaryLabelColor
        updateStatus.stringValue = L10n.text(updater?.status ?? "updates.idle")
        updater?.changed = { [weak self] in
            guard let self, let updater = self.updater else { return }
            self.updates.isEnabled = updater.canChangePreference
            checkNow.isEnabled = updater.canCheckNow
            self.updateStatus.stringValue = L10n.text(updater.status)
        }
        #endif
        language.addItems(withTitles: AppLanguage.allCases.map { $0 == .system ? L10n.text("language.system") : $0.nativeName })
        language.selectItem(at: AppLanguage.allCases.firstIndex(of: L10n.preferences.selection) ?? 0)
        language.target = self; language.action = #selector(languageChanged)
        language.setAccessibilityLabel(L10n.text("language.accessibility"))
        language.setAccessibilityIdentifier("options.language")
        let languageRow = NSStackView(views: [NSTextField(labelWithString: L10n.text("language.label")), language])
        languageRow.spacing = 10
        // Favorite and recent folders: what the tree shows and how many recent folders it keeps.
        let shortcuts = ExplorerStyle.folderShortcuts
        let shortcutsTitle = NSTextField(labelWithString: L10n.text("options.shortcuts"))
        shortcutsTitle.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        showFavorites.target = self; showFavorites.action = #selector(shortcutsChanged)
        showFavorites.state = shortcuts.showFavorites ? .on : .off
        showFavorites.setAccessibilityIdentifier("options.showFavorites")
        showRecents.target = self; showRecents.action = #selector(shortcutsChanged)
        showRecents.state = shortcuts.showRecents ? .on : .off
        showRecents.setAccessibilityIdentifier("options.showRecents")
        recentLimit.addItems(withTitles: FolderShortcuts.recentLimits.map { NumberFormatter.localizedString(from: NSNumber(value: $0), number: .none) })
        recentLimit.selectItem(at: FolderShortcuts.recentLimits.firstIndex(of: shortcuts.recentLimit) ?? 0)
        recentLimit.target = self; recentLimit.action = #selector(recentLimitChanged)
        recentLimit.isEnabled = shortcuts.showRecents
        recentLimit.setAccessibilityLabel(L10n.text("options.recent_limit"))
        recentLimit.setAccessibilityIdentifier("options.recentLimit")
        let clearRecents = NSButton(title: L10n.text("recents.clear"), target: self, action: #selector(clearRecentFolders))
        clearRecents.setAccessibilityIdentifier("options.clearRecents")
        let limitRow = NSStackView(views: [NSTextField(labelWithString: L10n.text("options.recent_limit")), recentLimit, clearRecents])
        limitRow.spacing = 10
        let recentsHelp = NSTextField(wrappingLabelWithString: L10n.text("options.recents_help"))
        recentsHelp.textColor = .secondaryLabelColor
        let shortcutsSection = NSStackView(views: [shortcutsTitle, showFavorites, showRecents, limitRow, recentsHelp])
        shortcutsSection.orientation = .vertical; shortcutsSection.alignment = .leading; shortcutsSection.spacing = 8
        #if APP_STORE
        let folderAccess = NSButton(title: L10n.text("access.options"), target: self, action: #selector(showFolderAccess))
        folderAccess.setAccessibilityIdentifier("options.folderAccess")
        let accessRow = NSStackView(views: [fonts, folderAccess])
        accessRow.spacing = 10
        let stack = NSStackView(views: [languageRow, restoreTabs, tabsHelp, restoreFolder, help, expandTree, expandTreeHelp, shortcutsSection, autoplayMedia, autoplayHelp, confirmDeletion, selectNextAfterDeletion, selectNextHelp, recordMacroTiming, macroTimingHelp, accessRow])
        #else
        let stack = NSStackView(views: [languageRow, restoreTabs, tabsHelp, restoreFolder, help, expandTree, expandTreeHelp, shortcutsSection, autoplayMedia, autoplayHelp, confirmDeletion, selectNextAfterDeletion, selectNextHelp, recordMacroTiming, macroTimingHelp, fileViewer, fileViewerHelp, updateControls, updateStatus, fonts, master, idleRow, idleHelp])
        #endif
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        let general = NSTabViewItem(identifier: "general")
        general.label = L10n.text("options.general")
        let generalView = NSView()
        general.view = generalView
        generalView.addSubview(stack)

        let integrations = NSTabViewItem(identifier: "integrations")
        integrations.label = L10n.text("options.integrations")
        let integrationsView = NSView()
        integrations.view = integrationsView
        let connect = NSButton(title: L10n.text("automation.title"), target: self, action: #selector(connectAssistant))
        connect.setAccessibilityIdentifier("options.connectAssistant")
        connect.translatesAutoresizingMaskIntoConstraints = false
        integrationsView.addSubview(connect)
        // Git: where the actions run (the direct version may choose) and the commit identity used
        // inside the app when the repository has none (docs/APP-STORE.md, delivery G).
        let gitTitle = NSTextField(labelWithString: L10n.text("git.options_title"))
        gitTitle.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        gitInApp.state = GitExecution.defaults.bool(forKey: GitExecution.inAppKey) ? .on : .off
        gitInApp.target = self; gitInApp.action = #selector(gitInAppChanged)
        gitInApp.setAccessibilityIdentifier("options.gitInApp")
        gitInApp.isHidden = !GitExecution.canChoose
        let inAppHelp = NSTextField(wrappingLabelWithString: L10n.text("git.run_in_app_help"))
        inAppHelp.textColor = .secondaryLabelColor; inAppHelp.isHidden = !GitExecution.canChoose
        gitName.stringValue = GitExecution.defaults.string(forKey: GitExecution.nameKey) ?? ""
        gitEmail.stringValue = GitExecution.defaults.string(forKey: GitExecution.emailKey) ?? ""
        for (field, key) in [(gitName, "git.identity_name"), (gitEmail, "git.identity_email")] {
            field.placeholderString = L10n.text(key); field.setAccessibilityLabel(L10n.text(key))
            field.target = self; field.action = #selector(gitIdentityChanged)
            field.delegate = self
            field.widthAnchor.constraint(equalToConstant: 260).isActive = true
        }
        gitName.setAccessibilityIdentifier("options.gitName"); gitEmail.setAccessibilityIdentifier("options.gitEmail")
        let identityTitle = NSTextField(labelWithString: L10n.text("git.identity_title"))
        let identityRow = NSStackView(views: [gitName, gitEmail]); identityRow.spacing = 10
        let identityHelp = NSTextField(wrappingLabelWithString: L10n.text("git.identity_help"))
        identityHelp.textColor = .secondaryLabelColor
        gitIdentityStatus.textColor = .systemRed
        let gitStack = NSStackView(views: [gitTitle, gitInApp, inAppHelp, identityTitle, identityRow, identityHelp, gitIdentityStatus])
        gitStack.orientation = .vertical; gitStack.alignment = .leading; gitStack.spacing = 8
        gitStack.translatesAutoresizingMaskIntoConstraints = false
        integrationsView.addSubview(gitStack)
        gitHelpLabels = [inAppHelp, identityHelp, gitIdentityStatus]
        self.gitStack = gitStack

        let tabs = NSTabView()
        tabs.addTabViewItem(general)
        tabs.addTabViewItem(integrations)
        tabs.selectTabViewItem(general)
        tabs.translatesAutoresizingMaskIntoConstraints = false
        guard let content = window.contentView else { return }
        content.addSubview(tabs)
        NSLayoutConstraint.activate([
            tabs.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            tabs.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            tabs.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            tabs.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(equalTo: generalView.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: generalView.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: generalView.topAnchor, constant: 16),
            help.widthAnchor.constraint(equalTo: stack.widthAnchor),
            tabsHelp.widthAnchor.constraint(equalTo: stack.widthAnchor),
            expandTreeHelp.widthAnchor.constraint(equalTo: stack.widthAnchor),
            autoplayHelp.widthAnchor.constraint(equalTo: stack.widthAnchor),
            recentsHelp.widthAnchor.constraint(equalTo: stack.widthAnchor),
            selectNextHelp.widthAnchor.constraint(equalTo: stack.widthAnchor),
            macroTimingHelp.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        NSLayoutConstraint.activate([
            connect.leadingAnchor.constraint(equalTo: integrationsView.leadingAnchor, constant: 16),
            connect.topAnchor.constraint(equalTo: integrationsView.topAnchor, constant: 16),
            gitStack.leadingAnchor.constraint(equalTo: integrationsView.leadingAnchor, constant: 16),
            gitStack.trailingAnchor.constraint(equalTo: integrationsView.trailingAnchor, constant: -16),
            gitStack.topAnchor.constraint(equalTo: connect.bottomAnchor, constant: 24)
        ] + gitHelpLabels.map { $0.widthAnchor.constraint(equalTo: gitStack.widthAnchor) })
        #if !APP_STORE
        updateStatus.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        idleHelp.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        #endif
        // Tall enough for everything the General tab holds, in any language and font size.
        generalView.layoutSubtreeIfNeeded()
        let needed = stack.fittingSize.height + 16 + 16 + 12 + 12 + 40
        #if APP_STORE
        // Without the update and protected-folder controls the tab is shorter than the window.
        window.setContentSize(NSSize(width: window.frame.width, height: needed))
        #else
        if needed > window.frame.height { window.setContentSize(NSSize(width: window.frame.width, height: needed)) }
        #endif
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    #if !APP_STORE
    /// The checkbox shows the system's value, which another app may have changed meanwhile.
    func refreshFileViewer() { fileViewer.state = ExplorerStyle.fileViewer.isEnabled ? .on : .off }
    @objc private func fileViewerChanged(_ sender: NSButton) {
        guard sender.state == .on else { ExplorerStyle.fileViewer.disable(); refreshFileViewer(); return }
        confirmFileViewer(window) { [weak self] confirmed in
            if confirmed { ExplorerStyle.fileViewer.enable() }
            self?.refreshFileViewer()
        }
    }
    @objc private func checkForUpdates() { if let window { updater?.checkNow(from: window) } }
    @objc private func toggleUpdates(_ sender: NSButton) {
        updater?.setEnabled(sender.state == .on)
    }
    #endif
    @objc private func gitInAppChanged(_ sender: NSButton) {
        GitExecution.defaults.set(sender.state == .on, forKey: GitExecution.inAppKey)
    }
    /// Saved as typed; an identity that is not empty and not valid is shown and not used.
    @objc func gitIdentityChanged(_ sender: Any?) {
        let name = gitName.stringValue.trimmingCharacters(in: .whitespaces), email = gitEmail.stringValue.trimmingCharacters(in: .whitespaces)
        GitExecution.defaults.set(name, forKey: GitExecution.nameKey)
        GitExecution.defaults.set(email, forKey: GitExecution.emailKey)
        let empty = name.isEmpty && email.isEmpty
        gitIdentityStatus.stringValue = empty || GitRepositoryIdentity.isValid(name: name, email: email) ? "" : L10n.text("git.identity_invalid")
    }
    @objc private func expandTreeChanged(_ sender: NSButton) {
        ExplorerStyle.browserPreferences.expandTreeToOpenFolder = sender.state == .on
        onExpandTreeChange?()
    }
    @objc private func autoplayMediaChanged(_ sender: NSButton) {
        ExplorerStyle.browserPreferences.autoplayMedia = sender.state == .on
    }
    @objc private func deletionChanged(_ sender: NSButton) {
        ExplorerStyle.browserPreferences.confirmDeletion = sender.state == .on
    }
    @objc private func macroTimingChanged(_ sender: NSButton) {
        ExplorerStyle.browserPreferences.recordMacroTiming = sender.state == .on
    }
    @objc private func selectNextChanged(_ sender: NSButton) {
        ExplorerStyle.browserPreferences.selectNextAfterDeletion = sender.state == .on
    }
    @objc private func changed(_ sender: NSButton) { preferences.setRestoreLastFolder(sender.state == .on); onChange?() }
    @objc private func tabsChanged(_ sender: NSButton) {
        sessionPreferences.setRestoreTabs(sender.state == .on)
        restoreFolder.isEnabled = !sessionPreferences.restoreTabs
        onChange?()
    }
    @objc private func shortcutsChanged(_ sender: NSButton) {
        let shortcuts = ExplorerStyle.folderShortcuts
        if sender === showFavorites { shortcuts.showFavorites = sender.state == .on }
        if sender === showRecents { shortcuts.showRecents = sender.state == .on }
        recentLimit.isEnabled = shortcuts.showRecents
    }
    @objc private func recentLimitChanged(_ sender: NSPopUpButton) {
        guard FolderShortcuts.recentLimits.indices.contains(sender.indexOfSelectedItem) else { return }
        ExplorerStyle.folderShortcuts.recentLimit = FolderShortcuts.recentLimits[sender.indexOfSelectedItem]
    }
    @objc private func clearRecentFolders(_ sender: Any?) { ExplorerStyle.folderShortcuts.clearRecents() }
    @objc private func idleLockChanged(_ sender: NSPopUpButton) {
        guard SecureFolderIdleLock.choices.indices.contains(sender.indexOfSelectedItem) else { return }
        ExplorerStyle.browserPreferences.idleLockMinutes = SecureFolderIdleLock.choices[sender.indexOfSelectedItem]
    }
    @objc private func configureMaster(_ sender: Any?) { onMasterPassword?() }
    @objc private func connectAssistant() { onConnectAssistant?() }
    @objc private func showFonts(_ sender: Any?) { onShowFonts?() }
    @objc private func showFolderAccess(_ sender: Any?) { onFolderAccess?() }
    @objc private func languageChanged(_ sender: NSPopUpButton) {
        guard AppLanguage.allCases.indices.contains(sender.indexOfSelectedItem) else { return }
        onLanguageChange?(AppLanguage.allCases[sender.indexOfSelectedItem])
    }
}

extension OptionsSettingsController: NSTextFieldDelegate {
    /// The Git identity is kept when a field loses focus, not only on Return.
    func controlTextDidEndEditing(_ notification: Notification) {
        if let field = notification.object as? NSTextField, field === gitName || field === gitEmail { gitIdentityChanged(field) }
    }
}
