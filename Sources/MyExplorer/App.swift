// SPDX-License-Identifier: Apache-2.0
import AppKit
import AVFoundation
import PDFKit
import Quartz
import ExplorerCore
import ExplorerLocalization
import ExplorerAutomation
import ExplorerClipboard
import os

/// What reaches the app from outside: the kind of event and how many items, never the paths.
private let externalLog = Logger(subsystem: "io.github.leoars.myexplorer", category: "external-open")

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    /// Every browser window, as in Windows, each with its own tabs. `controller` is the one the
    /// app-wide commands and the saved session follow: the window in front, or the last one used.
    private(set) var windows: [ExplorerWindowController] = []
    private weak var activeWindow: ExplorerWindowController?
    var controller: ExplorerWindowController? {
        get {
            if let key = NSApp.keyWindow?.windowController as? ExplorerWindowController, windows.contains(where: { $0 === key }) { return key }
            return activeWindow ?? windows.last
        }
        set {
            guard let newValue else { return }
            if !windows.contains(where: { $0 === newValue }) { windows.append(newValue) }
            activeWindow = newValue
        }
    }
    private let secureFolders = SecureFolderCommands()
    private var mediaViewer: MediaViewerWindowController?
    private var ocrViewer: OCRWindowController?
    private var ocrBatchViewer: OCRBatchWindowController?
    private var fontSettings: FontSettingsController?
    private var restartingForUpdate = false
    private var settlingCopies = false
    #if !APP_STORE
    private var updater: GitHubUpdater?
    #endif
    private var optionsSettings: OptionsSettingsController?
    private var startupPreferences = StartupPreferences()
    private var sessionPreferences = SessionPreferences()
    private var sessionSaveTask: Task<Void, Never>?
    private var lastSessionState: (tabs: [SessionTabState], activeIndex: Int)?
    private var cloudSettings: CloudSettingsController?
    private var automationSettings: AutomationSettingsController?
    #if APP_STORE
    private var folderAccess: FolderAccessWindowController?
    #endif
    private var smokeDefaultsName: String?
    private var terminationRequested = false
    private var terminationReady = false
    private var automationHost = false
    /// Items handed over from outside (the Dock, `open -a`, another app) before the first window
    /// exists; `applicationDidFinishLaunching` opens them after the restored tabs.
    private var pendingExternalURLs: [URL] = []
    private var launched = false
    /// Set by the launch smoke's preparation, once it has written the session the next run reads.
    private var sessionFrozen = false
    private var interruptionAlert: NSAlert?
    private var quitSmokeExpectation: (code: OperationInterruptionCode?, destination: URL, files: [String: Data])?

    #if !APP_STORE
    /// Gives an installed copy the custom Finder icon that escapes the grey plate. Only copies in
    /// an Applications folder qualify, so build output and test bundles keep a clean signature.
    private static func applyFinderIcon(_ icon: NSImage) {
        let bundle = Bundle.main.bundleURL.standardizedFileURL
        let arguments = ProcessInfo.processInfo.arguments
        let folders = ["/Applications", NSHomeDirectory() + "/Applications"]
        guard bundle.pathExtension == "app", folders.contains(bundle.deletingLastPathComponent().path),
              !arguments.contains("--smoke-test"), !arguments.contains("--automation-host"),
              !CustomBundleIcon.isPresent(at: bundle), FileManager.default.isWritableFile(atPath: bundle.path) else { return }
        _ = NSWorkspace.shared.setIcon(icon, forFile: bundle.path)
    }
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        let arguments = ProcessInfo.processInfo.arguments
        ControlEditingKeys.install()
        // macOS frames free-form icons in a grey plate; drawing the Dock tile ourselves keeps the
        // artwork edge to edge with a transparent background.
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"), let icon = NSImage(contentsOf: url) {
            let tile = NSImageView(image: icon)
            tile.imageScaling = .scaleProportionallyUpOrDown
            NSApp.dockTile.contentView = tile
            NSApp.dockTile.display()
            #if !APP_STORE
            // The App Store copy is sealed by the store; its icon is the one in the bundle.
            Self.applyFinderIcon(icon)
            #endif
        }
        #if APP_STORE
        // No test harness and no automation host in the App Store build (docs/APP-STORE.md).
        let smoke = false
        #else
        let smoke = arguments.contains("--smoke-test")
        automationHost = arguments.contains("--automation-host") && !smoke
        #endif
        if smoke {
            let suiteIndex = arguments.firstIndex(of: "--smoke-suite")
            let requestedSuite = suiteIndex.flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
            let name = requestedSuite.flatMap { $0.hasPrefix("MyExplorer.Smoke.") ? $0 : nil } ?? "MyExplorer.Smoke.\(UUID().uuidString)"
            smokeDefaultsName = name
            L10n.preferences = LanguagePreferences(defaults: UserDefaults(suiteName: name)!)
            ExplorerStyle.preferences = DisplayPreferences(defaults: UserDefaults(suiteName: name)!)
            GitExecution.defaults = UserDefaults(suiteName: name)!
            startupPreferences = StartupPreferences(defaults: UserDefaults(suiteName: name)!)
            sessionPreferences = SessionPreferences(defaults: UserDefaults(suiteName: name)!)
            FileCommands.shared.interruptionStore = OperationInterruptionStore(defaults: UserDefaults(suiteName: name)!)
            ExplorerStyle.browserPreferences = BrowserViewPreferences(defaults: UserDefaults(suiteName: name)!)
            ExplorerStyle.browserPreferences.expandTreeToOpenFolder = false
            ExplorerStyle.folderViewModes = FolderViewModes(defaults: UserDefaults(suiteName: name)!)
            ExplorerStyle.folderGroupings = FolderGroupings(defaults: UserDefaults(suiteName: name)!)
            SystemVolumeController.defaults = UserDefaults(suiteName: name)!
            // A smoke run never looks for servers: macOS would ask the test build for Local Network.
            NetworkBrowser.disabledForSmoke = true
            ExplorerStyle.folderShortcuts = FolderShortcuts(defaults: UserDefaults(suiteName: name)!)
            FinderTagStyle.seenDefaults = UserDefaults(suiteName: name)!
            // Every row's way to its item and back is checked after each rebuild of the list.
            ExplorerWindowController.checksRowsForSmoke = true
            #if !APP_STORE
            // A smoke run never changes the system's file viewer: the setting lives in memory.
            final class SmokeViewerValue: @unchecked Sendable { var value: String? }
            let viewerValue = SmokeViewerValue()
            ExplorerStyle.fileViewer = FileViewerDefaults(identifier: Bundle.main.bundleIdentifier ?? "io.github.leoars.myexplorer",
                setting: FileViewerSetting(read: { viewerValue.value }, write: { viewerValue.value = $0 }),
                defaults: UserDefaults(suiteName: name)!)
            #endif
            // The graphical tests find the places of the tree by their rows; the two groups would
            // push them down. The groups have their own test, which turns them on.
            if !ProcessInfo.processInfo.arguments.contains("--shortcuts-smoke") {
                ExplorerStyle.folderShortcuts.showFavorites = false
                ExplorerStyle.folderShortcuts.showRecents = false
            }
            // A smoke run must never read or modify real connections or Keychain credentials.
            CloudAccounts.shared = CloudAccounts(defaults: UserDefaults(suiteName: name)!, useKeychain: false)
            // Nor the servers' keys the person trusted.
            SFTPKnownHosts.shared = SFTPKnownHosts(file: FileManager.default.temporaryDirectory
                .appendingPathComponent("\(name)-SFTPKnownHosts.json"))
            L10n.preferences.select(.portuguese)
        }
        ExplorerStyle.preferences.onChange = { [weak self] change in
            switch change {
            case .fileNames: self?.windows.forEach { $0.refreshFileNames() }
            case .fonts:
                self?.fontSettings?.refreshValues()
                self?.rebuildInterface()
            case .preview: self?.windows.forEach { $0.updatePreviewVisibility() }
            }
        }
        // From the File menu: the folder opens in the tab in front, where it always was.
        secureFolders.onUnlock = { [weak self] url in self?.controller?.navigate(.visit(url)) }
        secureFolders.onChange = { [weak self] in
            self?.windows.forEach { $0.secureFoldersChanged() }
            self?.forgetPictures()
            // A favorite or a recent folder inside a protected folder is there, open or locked.
            FolderPresence.shared.recheck()
        }
        FolderPresence.shared.isInsideLockedFolder = { [weak self] in self?.secureFolders.lockedPlace($0) != nil }
        secureFolders.onRename = { [weak self] old, new in self?.windows.forEach { $0.secureFolderRenamed(from: old, to: new) } }
        secureFolders.onConceal = { [weak self] roots in
            guard let self else { return }
            self.windows.forEach { $0.concealSecureFolders(roots) }
            self.forgetPictures()
            func affected(_ url: URL) -> Bool { roots.contains { SecureFolderCommands.contains(url, in: $0) } }
            if self.mediaViewer?.usesFiles(where: affected) == true { self.mediaViewer?.close() }
            if self.ocrViewer?.usesFiles(where: affected) == true { self.ocrViewer?.close() }
            if self.ocrBatchViewer?.usesFiles(where: affected) == true { self.ocrBatchViewer?.close() }
        }
        if !automationHost && !smoke { secureFolders.observeSession() }
        NotificationCenter.default.addObserver(self, selector: #selector(shortcutFoldersChanged), name: FolderShortcuts.didChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowBecameKey(_:)), name: NSWindow.didBecomeKeyNotification, object: nil)
        installMenu()
        #if APP_STORE
        // Folder access (docs/APP-STORE.md, stage 2): start the granted folders' access before the
        // first listing, so the restored tabs, the startup folder and the tree can read them.
        if arguments.contains("--reset-folder-access") { SandboxAccess.shared.reset() }
        SandboxAccess.shared.activate()
        SandboxAccess.shared.onChange = { [weak self] in
            self?.windows.forEach { $0.folderAccessChanged() }
            self?.folderAccess?.reload()
        }
        #endif
        let pathIndex = arguments.firstIndex(of: "--directory")
        let path = pathIndex.flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        #if APP_STORE
        let fixtureRoot: URL? = nil
        let sidebarHome: URL? = nil
        #else
        let fixtureIndex = arguments.firstIndex(of: "--session-fixture-root")
        let fixtureRoot = smoke ? fixtureIndex.flatMap { arguments.indices.contains($0 + 1) ? URL(fileURLWithPath: arguments[$0 + 1], isDirectory: true) : nil } : nil
        #endif
        let fallback = fixtureRoot ?? RealHome.url
        if !automationHost && !smoke { _ = CloudAccounts.shared.consolidateDuplicateS3Connections() }
        let aliases = CloudAccounts.shared.connectionAliases
        // Cloud favorites follow a connection that now goes by another id.
        ExplorerStyle.folderShortcuts.resolveAliases(aliases)
        let connectionIDs = Set(CloudAccounts.shared.connections.map(\.id)).union(aliases.keys)
        let plan = path == nil ? sessionPreferences.restorationPlan(fallback: fallback, availableConnectionIDs: connectionIDs)?.resolvingCloudAliases(aliases) : nil
        // Folders handed over at launch: with the tabs restored they are added after them; without,
        // the first one takes the place of the startup folder, as --directory does.
        // A smoke run takes no items from outside; its launch test passes them as arguments.
        let launchItems = smoke ? arguments.indices.filter { arguments[$0] == "--external-at-launch" && arguments.indices.contains($0 + 1) }
            .map { URL(fileURLWithPath: arguments[$0 + 1]) } : pendingExternalURLs
        var external = ExternalOpen.plan(launchItems)
        pendingExternalURLs = []
        #if APP_STORE
        // Folders from outside come with their access: kept as grants before any tab reads them. A
        // file whose folder is not allowed waits for the panel, once the window is up.
        for target in external.targets where target.selection.isEmpty { SandboxAccess.shared.adopt(target.folder) }
        let launchNeedsPanel = external.targets.contains(where: Self.needsPanel)
        #endif
        let firstExternal = path == nil && plan == nil && external.targets.first.map({ !Self.needsPanel($0) }) == true
            ? external.targets.removeFirst() : nil
        let initial = path.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? firstExternal?.folder
            ?? plan.map { $0.tabs[$0.activeIndex].url }
            ?? RemoteLocation.resolvingAliases(in: startupPreferences.initialURL(fallback: fallback, availableConnectionIDs: connectionIDs), aliases: aliases)
        if !automationHost {
            let workspace = ExplorerWorkspace(reader: ApplicationDirectoryReader(), observerFactory: { DirectoryWatcher() })
            var fallbackTabs: Set<UUID> = []
            if let plan {
                for (index, state) in plan.tabs.enumerated() {
                    let tab = workspace.addTab(at: state.url, select: false, sortKey: state.sortKey, sortAscending: state.sortAscending,
                        showHidden: state.showHidden, startLoading: false, restorationFallback: fallback,
                        initialSelection: state.initialSelection)
                    if plan.fallbackReasons[index] != nil { fallbackTabs.insert(tab.id) }
                }
                workspace.select(workspace.tabs[plan.activeIndex].id)
            } else {
                let view = ExplorerStyle.browserPreferences
                workspace.addTab(at: initial, sortKey: view.sortKey, sortAscending: view.sortAscending,
                    showHidden: view.showHidden || firstExternal?.needsHidden == true,
                    restorationFallback: path == nil && firstExternal == nil && startupPreferences.restoreLastFolder ? fallback : nil,
                    initialSelection: firstExternal.flatMap { $0.selection.isEmpty ? nil : $0.selectedIdentities })
            }
            #if !APP_STORE
            let sidebarHome = smoke ? (fixtureRoot ?? initial) : nil
            #endif
            controller = ExplorerWindowController(initialURL: initial, sidebarHome: sidebarHome, existingWorkspace: workspace)
            controller?.restorationFallbackTabs = fallbackTabs
        }
        if let controller { configureCallbacks(controller); scheduleSessionSave() }
        launched = true
        externalLog.info("launch finished pending=\(external.targets.count, privacy: .public)")
        if !external.targets.isEmpty { openExternal(external) }
        if arguments.contains("--dark") { controller?.window?.appearance = NSAppearance(named: .darkAqua) }
        if arguments.contains("--light") { controller?.window?.appearance = NSAppearance(named: .aqua) }
        controller?.showWindow(nil)
        if !automationHost { NSApp.activate(ignoringOtherApps: true) }
        // The assistant connection (MCP), in both versions (docs/APP-STORE.md, delivery A).
        if !smoke { AppAutomation.shared.onLanguage = { [weak self] language in self?.changeLanguage(language) } }
        #if APP_STORE
        // The store updates the app. Automation reads only the granted folders; a folder chosen for
        // an access becomes a grant.
        AppAutomation.shared.folderAccess = ({ SandboxAccess.shared.covers($0) }, { SandboxAccess.shared.adopt($0) })
        Task { try? await AppAutomation.shared.start() }
        showInterruptionNotices()
        // The panel for a file from outside comes first; the first-launch question waits for the next launch.
        if !launchNeedsPanel, let window = controller?.window { SandboxAccess.shared.askOnFirstLaunch(in: window) }
        #else
        if smoke { runSmokeTest(root: initial, arguments: arguments) }
        else {
            Task { try? await AppAutomation.shared.start() }
            if !automationHost {
                updater = GitHubUpdater()
                updater?.requestRestart = { [weak self] in
                    guard let self, !self.terminationRequested else { return }
                    self.restartingForUpdate = true
                    NSApp.terminate(nil)
                }
                updater?.start()
                showInterruptionNotices()
                FullDiskAccessCheck.runIfDue(in: { [weak self] in self?.controller?.window })
            }
        }
        #endif
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !automationHost }

    /// Folders or files handed over by the Dock, `open -a`, another app or the system: each folder
    /// opens in a tab of the window in front (the tab that already shows it, or a new one), and a
    /// file opens its folder with it selected.
    func application(_ application: NSApplication, open urls: [URL]) {
        externalLog.info("event odoc items=\(urls.count, privacy: .public) launched=\(self.launched, privacy: .public)")
        // A smoke run checks its own fixtures; it never takes items from outside.
        guard smokeDefaultsName == nil, !ProcessInfo.processInfo.arguments.contains("--smoke-test") else { return }
        receiveExternal(urls)
    }

    private func receiveExternal(_ urls: [URL]) {
        guard launched else { pendingExternalURLs += urls; return }
        let plan = ExternalOpen.plan(urls)
        guard !plan.targets.isEmpty else {
            if !plan.missing.isEmpty || !plan.ignored.isEmpty { NSSound.beep() }
            return
        }
        openExternal(plan)
    }

    private func openExternal(_ plan: ExternalOpen.Plan) {
        #if APP_STORE
        Task { @MainActor in self.showExternal(await self.allowedExternalTargets(plan.targets)) }
        #else
        showExternal(plan.targets)
        #endif
    }

    /// In the sandbox, a file from outside brings access to itself only: the tab needs its folder.
    private static func needsPanel(_ target: ExternalOpen.Target) -> Bool {
        #if APP_STORE
        !target.selection.isEmpty && !SandboxAccess.shared.covers(target.folder)
        #else
        false
        #endif
    }

    #if APP_STORE
    /// Folders are kept as grants; a file whose folder is not allowed asks for the folder, one panel
    /// per folder in turn. Cancelling one cancels those after it, and their tabs do not open.
    private func allowedExternalTargets(_ targets: [ExternalOpen.Target]) async -> [ExternalOpen.Target] {
        var allowed: [ExternalOpen.Target] = []
        var refused: [ExternalOpen.Target] = []
        for target in targets {
            if target.selection.isEmpty { SandboxAccess.shared.adopt(target.folder) }
            else if Self.needsPanel(target) {
                if refused.isEmpty {
                    _ = await SandboxAccess.shared.request(.folder(target.folder), in: controller?.window, marksAnswered: false)
                }
                if Self.needsPanel(target) { refused.append(target); continue }
            }
            allowed.append(target)
        }
        if let first = refused.first, let item = first.selection.first {
            let alert = NSAlert()
            alert.messageText = L10n.format("access.external.title", item.lastPathComponent)
            alert.informativeText = L10n.format("access.external.message", first.folder.lastPathComponent)
            if let window = controller?.window, window.isVisible { alert.beginSheetModal(for: window, completionHandler: nil) }
            else { alert.runModal() }
        }
        return allowed
    }
    #endif

    private func showExternal(_ targets: [ExternalOpen.Target]) {
        var targets = targets
        guard !targets.isEmpty else { return }
        if controller == nil {
            // No window (the automation host, or every window closed): one opens on the first target.
            let first = targets.removeFirst()
            openWindow(at: first.folder, selecting: first.selection.isEmpty ? nil : first.selectedIdentities, showHidden: first.needsHidden)
        }
        guard let front = controller else { return }
        // A folder already open in any window is shown there; the others go to the window in front.
        var browser = front
        for target in targets {
            let owner = windows.first { $0.workspace.tab(showing: target.folder) != nil } ?? front
            owner.openExternal(target)
            browser = owner
        }
        if let window = browser.window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
        controller = browser
        NSApp.activate(ignoringOtherApps: true)
        scheduleSessionSave()
    }
    /// Files of ZIPs changed in other apps are offered before anything closes; `quit` runs after it,
    /// unless one could not be written. False when there is nothing to offer.
    private func settlesOpenedCopies(then quit: @escaping @MainActor () -> Void) -> Bool {
        guard FileCommands.shared.hasUnsettledCopies, !FileCommands.shared.shuttingDown else { return false }
        guard !settlingCopies else { return true }
        settlingCopies = true
        Task {
            let settled = await FileCommands.shared.settleOpenedCopies()
            settlingCopies = false
            if settled { quit(); return }
            #if !APP_STORE
            if restartingForUpdate { restartingForUpdate = false; updater?.cancel() }
            #endif
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationReady { return .terminateNow }
        guard !terminationRequested else { return .terminateCancel }
        guard !settlesOpenedCopies(then: { sender.terminate(nil) }) else { return .terminateCancel }
        terminationRequested = true
        #if !APP_STORE
        if !restartingForUpdate { updater?.cancel() }
        #endif
        controller?.savePresentation()
        sessionSaveTask?.cancel(); sessionSaveTask = nil
        saveSession()
        // Locking the protected folders on the way out moves the tabs that were inside; what was
        // just saved (the folder above, the protected one selected) is what the next launch gets.
        sessionFrozen = true
        mediaViewer?.close()
        ocrViewer?.close(); ocrBatchViewer?.close()
        FileCommands.shared.prepareToQuit()
        if let controller {
            startupPreferences.remember(url: secureFolders.sessionPlace(controller.workspace.activeTab?.session.history.current.url ?? controller.lastLocation).url)
        }
        if FileCommands.shared.isBusy { FileCommands.shared.cancel(nil) }
        // Return to the normal run loop before awaiting actor jobs. terminateLater can
        // enter an AppKit modal loop while the caller still occupies the main actor.
        Task {
            while let task = FileCommands.shared.task { await task.value }
            if !automationHost, smokeDefaultsName == nil, await !secureFolders.lockForExit() {
                #if !APP_STORE
                if restartingForUpdate { restartingForUpdate = false; updater?.cancel() }
                #endif
                FileCommands.shared.resumeAfterCancelledQuit()
                terminationRequested = false
                sessionFrozen = false
                return
            }
            #if !APP_STORE
            if restartingForUpdate, let updater {
                do { try await updater.installForRestart() }
                catch {
                    restartingForUpdate = false
                    terminationRequested = false
                    sessionFrozen = false
                    FileCommands.shared.resumeAfterCancelledQuit()
                    updater.cancel()
                    updater.reportFailure()
                    return
                }
            }
            #endif
            await AppAutomation.shared.shutdown()
            await AppAutomation.files.clearLocalTransferHistory()
            terminationReady = true
            DispatchQueue.main.async { sender.terminate(nil) }
        }
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        #if !APP_STORE
        if restartingForUpdate {
            do { try UpdateInstaller.reopenAfterExit(Bundle.main.bundleURL) }
            catch { NSLog("Unable to reopen updated My Explorer: %@", error.localizedDescription) }
        }
        verifyQuitOperationSmoke()
        let arguments = ProcessInfo.processInfo.arguments
        if smokeDefaultsName != nil, let index = arguments.firstIndex(of: "--external-launch-prepare"), arguments.indices.contains(index + 1),
           let rootIndex = arguments.firstIndex(of: "--directory"), arguments.indices.contains(rootIndex + 1) {
            // Written last, so nothing the window saves while closing replaces it.
            sessionSaveTask?.cancel()
            let root = URL(fileURLWithPath: arguments[rootIndex + 1], isDirectory: true)
            let on = arguments[index + 1] == "on"
            sessionPreferences.setRestoreTabs(on)
            if on { sessionPreferences.remember(tabs: ["Documents", "Downloads"].map { SessionTabState(url: root.appendingPathComponent($0)) }, activeIndex: 0) }
            // The window closes after this and would save its own tab over the prepared session.
            sessionFrozen = true
            return
        }
        #endif
        if let smokeDefaultsName, !ProcessInfo.processInfo.arguments.contains("--close-main-window-smoke"), !ProcessInfo.processInfo.arguments.contains("--save-layout-smoke"), !ProcessInfo.processInfo.arguments.contains("--save-tabs-smoke"), !ProcessInfo.processInfo.arguments.contains("--restore-tabs-smoke") {
            UserDefaults.standard.removePersistentDomain(forName: smokeDefaultsName)
        }
    }

    private func changeLanguage(_ language: AppLanguage) {
        guard language != L10n.preferences.selection else { return }
        let previousCloudText = Dictionary(uniqueKeysWithValues: Self.cloudSettingsKeys.map { ($0, L10n.text($0)) })
        automationSettings?.close(); automationSettings = nil
        #if APP_STORE
        folderAccess?.close(); folderAccess = nil
        #endif
        L10n.preferences.select(language)
        relocalizeCloudSettings(previousText: previousCloudText)
        let settingsVisible = fontSettings?.window?.isVisible == true
        let optionsVisible = optionsSettings?.window?.isVisible == true
        optionsSettings?.close(); optionsSettings = nil
        fontSettings?.close(); fontSettings = nil
        rebuildInterface()
        if settingsVisible { showFontSettings(nil) }
        if optionsVisible { showOptions(nil) }
    }

    private func rebuildInterface() {
        guard !windows.isEmpty else { return }
        let mediaFocused = NSApp.keyWindow === mediaViewer?.window
        let ocrFocused = NSApp.keyWindow === ocrViewer?.window
        let batchFocused = NSApp.keyWindow === ocrBatchViewer?.window
        let front = controller
        installMenu()
        // Each window is made again in the new language, in its place, with its tabs.
        var rebuilt: [ExplorerWindowController] = [], newFront: ExplorerWindowController?
        for previous in windows {
            guard let active = previous.workspace.activeTab else { rebuilt.append(previous); continue }
            let treeFocused = previous.window?.firstResponder === previous.tree.outline
            previous.prepareForLanguageChange()
            let next = ExplorerWindowController(initialURL: active.session.history.current.url,
                                                sidebarHome: previous.sidebarHome, existingWorkspace: previous.workspace,
                                                existingTree: previous.tree)
            next.restorationFallbackTabs = previous.restorationFallbackTabs
            configureCallbacks(next)
            next.window?.appearance = previous.window?.appearance
            if let frame = previous.window?.frame { next.window?.setFrame(frame, display: false) }
            next.showWindow(nil)
            next.restorePresentation(from: previous)
            if treeFocused { next.window?.makeFirstResponder(next.tree.outline) }
            rebuilt.append(next)
            if previous === front { newFront = next }
            // Closing the old one must not count as closing a window of the person's.
            previous.onClose = nil
            previous.close()
        }
        windows = rebuilt
        activeWindow = newFront ?? rebuilt.last
        FileCommands.shared.owner = activeWindow
        activeWindow?.window?.makeKeyAndOrderFront(nil)
        FileCommands.shared.relocalize()
        mediaViewer?.reloadAppearance()
        ocrViewer?.reloadAppearance(); ocrBatchViewer?.reloadAppearance()
        if mediaFocused { mediaViewer?.window?.makeKeyAndOrderFront(nil) }
        if ocrFocused { ocrViewer?.window?.makeKeyAndOrderFront(nil) }
        if batchFocused { ocrBatchViewer?.window?.makeKeyAndOrderFront(nil) }
        if fontSettings?.window?.isVisible == true { fontSettings?.window?.makeKeyAndOrderFront(nil) }
        if cloudSettings?.window?.isVisible == true { cloudSettings?.window?.makeKeyAndOrderFront(nil) }
        if optionsSettings?.window?.isVisible == true { optionsSettings?.window?.makeKeyAndOrderFront(nil) }
    }

    /// File › New window, and the Dock icon's menu: another window on the folder of the one in
    /// front (as Ctrl+N in Windows), a little below and to the right of it.
    @objc func newWindow(_ sender: Any?) {
        let source = controller
        openWindow(at: source?.workspace.activeTab?.session.history.current.url ?? source?.lastLocation ?? RealHome.url)
    }

    private func openWindow(at url: URL, selecting selection: Set<String>? = nil, showHidden: Bool = false) {
        let source = controller
        let view = ExplorerStyle.browserPreferences
        let workspace = ExplorerWorkspace(reader: ApplicationDirectoryReader(), observerFactory: { DirectoryWatcher() })
        workspace.addTab(at: url, sortKey: source?.workspace.activeTab?.sortKey ?? view.sortKey,
                         sortAscending: source?.workspace.activeTab?.sortAscending ?? view.sortAscending,
                         showHidden: showHidden || (source?.session.showHidden ?? view.showHidden), initialSelection: selection)
        let next = ExplorerWindowController(initialURL: url, sidebarHome: source?.sidebarHome, existingWorkspace: workspace)
        configureCallbacks(next)
        next.window?.appearance = source?.window?.appearance
        if let frame = source?.window?.frame, let window = next.window {
            window.setFrame(frame, display: false)
            window.setFrameTopLeftPoint(window.cascadeTopLeft(from: NSPoint(x: frame.minX, y: frame.maxY)))
        }
        controller = next
        next.showWindow(nil)
        next.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        scheduleSessionSave()
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let item = menu.addItem(withTitle: L10n.text("command.new_window"), action: #selector(newWindow(_:)), keyEquivalent: "")
        item.target = self
        return menu
    }

    @objc private func windowBecameKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let browser = windows.first(where: { $0.window === window }) else { return }
        activeWindow = browser
        // Operations under way keep reporting to the windows they started in.
        FileCommands.shared.owner = browser
        scheduleSessionSave()
    }

    private func configureCallbacks(_ controller: ExplorerWindowController) {
        controller.secureFolders = secureFolders
        controller.onOpenMedia = { [weak self, weak controller] entries, url in
            guard let self else { return }
            if self.mediaViewer == nil { self.mediaViewer = MediaViewerWindowController() }
            self.mediaViewer?.onExtractText = { [weak self] url in self?.showOCR(url) }
            self.mediaViewer?.window?.appearance = controller?.window?.appearance
            // The viewer plays by itself: the same video must not go on playing in the pane.
            controller?.pausePreviewPlayback()
            self.mediaViewer?.open(entries: entries, selectedURL: url)
        }
        controller.onLanguageChange = { [weak self] in self?.changeLanguage($0) }
        controller.onExtractText = { [weak self] url in self?.showOCR(url) }
        controller.onBatchOCR = { [weak self] urls in self?.showBatchOCR(urls) }
        controller.onShowFontSettings = { [weak self] in self?.showFontSettings(nil) }
        controller.onManageCloud = { [weak self] in self?.showCloudSettings(nil) }
        controller.onConnectSFTP = { [weak self] address in
            self?.showCloudSettings(nil)
            self?.cloudSettings?.prefill(address)
        }
        controller.onShowOptions = { [weak self] in self?.showOptions(nil) }
        controller.onSessionChange = { [weak self] in self?.scheduleSessionSave() }
        controller.onClose = { [weak self, weak controller] url in
            guard let self else { return }
            // Another window stays open: only this one goes, with its tabs.
            if let controller, self.windows.contains(where: { $0 === controller }), self.windows.count > 1 {
                self.windows.removeAll { $0 === controller }
                if self.activeWindow === controller || self.activeWindow == nil { self.activeWindow = self.windows.last }
                if FileCommands.shared.owner === controller { FileCommands.shared.owner = self.activeWindow }
                self.scheduleSessionSave()
                return
            }
            self.saveSession()
            self.startupPreferences.remember(url: self.secureFolders.sessionPlace(url).url)
            self.requestQuit(nil)
        }
    }

    /// Pictures decoded from protected folders are kept in memory only, and not past their
    /// locking: before it, and again once it is done (one may have been decoded in between).
    private func forgetPictures() {
        Thumbnails.shared.removeAll()
        Task { await PreviewImageLoader.shared.removeAll() }
    }

    @objc private func requestQuit(_ sender: Any?) {
        guard !settlesOpenedCopies(then: { self.requestQuit(nil) }) else { return }
        ocrViewer?.close(); ocrBatchViewer?.close()
        // AppKit can defer terminate while a progress sheet is open. Resolve decisions
        // before requesting termination, rather than waiting for the termination delegate.
        FileCommands.shared.prepareToQuit()
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }

    private func captureSession() {
        guard let workspace = controller?.workspace, !workspace.tabs.isEmpty else { return }
        let folders = controller?.secureFolders ?? secureFolders
        let tabs = workspace.tabs.map { tab in
            let place = folders.sessionPlace(tab.session.history.current.url)
            return SessionTabState(url: place.url, sortKey: tab.sortKey, sortAscending: tab.sortAscending,
                                   showHidden: tab.session.showHidden, selection: place.selection)
        }
        lastSessionState = (tabs, workspace.tabs.firstIndex { $0.id == workspace.activeID } ?? 0)
    }

    private func scheduleSessionSave() {
        captureSession()
        sessionSaveTask?.cancel()
        guard sessionPreferences.restoreTabs else { sessionSaveTask = nil; return }
        sessionSaveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            self?.saveSession()
        }
    }

    private func saveSession() {
        guard !sessionFrozen else { return }
        captureSession()
        guard let state = lastSessionState else { return }
        sessionPreferences.remember(tabs: state.tabs, activeIndex: state.activeIndex)
    }

    /// The favorites and the recent folders in the Navigate menu. They are rebuilt whenever the
    /// lists change, so that Control+1 to Control+9 always reach the first nine favorites.
    private let favoriteFoldersMenu = NSMenu()
    private let recentFoldersMenu = NSMenu()
    private lazy var favoriteMenuUpdater = ShortcutMenuUpdater { [weak self] in self?.updateCurrentFolderItem() }
    private lazy var recentMenuUpdater = ShortcutMenuUpdater { [weak self] in self?.rebuildRecentFoldersMenu() }
    private var favoritesInMenu: [URL]?

    private func shortcutFolderItem(_ url: URL) -> NSMenuItem {
        let item = NSMenuItem(title: FolderTreeController.displayName(url), action: #selector(openShortcutFolder(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = url
        item.toolTip = url.path
        item.image = PremiumIcons.image(.folder, side: 16)
        return item
    }

    private func emptyShortcutItem() -> NSMenuItem {
        let item = NSMenuItem(title: L10n.text("shortcuts.empty"), action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    /// The favorites carry Control+1 to Control+9, so their menu is ready before it is opened; it is
    /// built again only when the favorites change, never while it is open on a visit.
    private func rebuildShortcutMenus(force: Bool = false) {
        let favorites = ExplorerStyle.folderShortcuts.favorites
        recentFoldersMenu.delegate = recentMenuUpdater
        if recentFoldersMenu.items.isEmpty { rebuildRecentFoldersMenu() }
        guard force || favorites != favoritesInMenu else { return }
        favoritesInMenu = favorites
        favoriteFoldersMenu.removeAllItems()
        for (index, url) in favorites.enumerated() {
            let item = shortcutFolderItem(url)
            if index < 9 {
                item.keyEquivalent = String(index + 1)
                item.keyEquivalentModifierMask = .control
            }
            favoriteFoldersMenu.addItem(item)
        }
        if favorites.isEmpty { favoriteFoldersMenu.addItem(emptyShortcutItem()) }
        favoriteFoldersMenu.addItem(.separator())
        let current = NSMenuItem(title: L10n.text("favorites.add_current"), action: #selector(ExplorerWindowController.toggleCurrentFolderFavorite(_:)), keyEquivalent: "")
        current.tag = Self.currentFolderTag
        favoriteFoldersMenu.addItem(current)
        favoriteFoldersMenu.delegate = favoriteMenuUpdater
        ExplorerStyle.configureMenu(favoriteFoldersMenu)
    }

    /// The recent folders change at every visit and carry no shortcut: built as the menu opens.
    private func rebuildRecentFoldersMenu() {
        recentFoldersMenu.removeAllItems()
        let recents = ExplorerStyle.folderShortcuts.visibleRecents(exists: FolderPresence.shared.exists)
        for url in recents { recentFoldersMenu.addItem(shortcutFolderItem(url)) }
        if recents.isEmpty { recentFoldersMenu.addItem(emptyShortcutItem()) }
        recentFoldersMenu.addItem(.separator())
        let clear = recentFoldersMenu.addItem(withTitle: L10n.text("recents.clear"), action: #selector(clearRecentFolders(_:)), keyEquivalent: "")
        clear.target = self
        ExplorerStyle.configureMenu(recentFoldersMenu)
    }

    private static let currentFolderTag = 7_301

    /// "Add this folder" or "Remove this folder", for the folder open in the window.
    private func updateCurrentFolderItem() {
        guard let item = favoriteFoldersMenu.item(withTag: Self.currentFolderTag) else { return }
        let url = controller?.session.history.current.url
        let favorite = url.map(ExplorerStyle.folderShortcuts.isFavorite) ?? false
        item.title = L10n.text(favorite ? "favorites.remove_current" : "favorites.add_current")
    }

    @objc private func shortcutFoldersChanged(_ notification: Notification) {
        guard notification.object as AnyObject? === ExplorerStyle.folderShortcuts else { return }
        rebuildShortcutMenus()
    }

    @objc private func openShortcutFolder(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL, let controller else { return }
        controller.window?.makeKeyAndOrderFront(nil)
        controller.navigate(.visit(url))
    }

    @objc private func clearRecentFolders(_ sender: Any?) { ExplorerStyle.folderShortcuts.clearRecents() }

    private func installMenu() {
        let main = NSMenu()
        func menu(_ key: String) -> NSMenu {
            let item = NSMenuItem(title: L10n.text(key), action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: item.title)
            item.submenu = submenu
            main.addItem(item)
            return submenu
        }
        /// An entry handled by this object; `mask` nil keeps Command alone.
        @discardableResult
        func add(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String = "", mask: NSEvent.ModifierFlags? = nil,
                 target: AnyObject? = nil, own: Bool = true) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = own ? self : target
            if let mask { item.keyEquivalentModifierMask = mask }
            return item
        }
        /// The names of the navigation buttons carry their shortcut in parentheses; a menu shows it by itself.
        func plain(_ key: String) -> String {
            let title = L10n.text(key)
            return title.components(separatedBy: " (").first?.components(separatedBy: "（").first?.trimmingCharacters(in: .whitespaces) ?? title
        }

        // The application's own menu: About, Options, updates, Services, hiding and quitting.
        let app = NSMenuItem(); main.addItem(app)
        let appMenu = NSMenu(); app.submenu = appMenu
        add(appMenu, L10n.text("app.about"), #selector(showAbout))
        appMenu.addItem(.separator())
        add(appMenu, L10n.text("options.title"), #selector(showOptions), ",")
        #if !APP_STORE
        add(appMenu, L10n.text("updates.check_menu"), #selector(checkForUpdates))
        #endif
        appMenu.addItem(.separator())
        let services = NSMenu(title: L10n.text("quick.services"))
        appMenu.addItem(withTitle: services.title, action: nil, keyEquivalent: "").submenu = services
        NSApp.registerServicesMenuSendTypes(ExplorerTableView.serviceTypes, returnTypes: [])
        NSApp.servicesMenu = services
        appMenu.addItem(.separator())
        add(appMenu, L10n.text("app.hide"), #selector(NSApplication.hide(_:)), "h", own: false)
        add(appMenu, L10n.text("app.hide_others"), #selector(NSApplication.hideOtherApplications(_:)), "h", mask: [.command, .option], own: false)
        add(appMenu, L10n.text("app.show_all"), #selector(NSApplication.unhideAllApplications(_:)), own: false)
        appMenu.addItem(.separator())
        add(appMenu, L10n.text("app.quit"), #selector(requestQuit), "q")

        // File: tabs, then what is done to the selected items. Those go to the window in front,
        // which decides whether each applies to its selection.
        let fileMenu = menu("menu.file")
        add(fileMenu, L10n.text("command.new_window"), #selector(newWindow), "n")
        add(fileMenu, L10n.text("command.new_tab"), #selector(newTab), "t")
        add(fileMenu, L10n.text("command.new_folder"), #selector(ExplorerWindowController.newFolder(_:)), "n", mask: [.command, .shift], own: false)
        add(fileMenu, L10n.text("command.close_tab"), #selector(closeTab), "w")
        fileMenu.addItem(.separator())
        add(fileMenu, L10n.text("command.open"), #selector(ExplorerWindowController.openSelected(_:)), own: false)
        add(fileMenu, L10n.text("command.rename"), #selector(ExplorerWindowController.renameInList(_:)), own: false)
        add(fileMenu, L10n.text("command.duplicate"), #selector(ExplorerWindowController.duplicateFiles(_:)), "d", own: false)
        add(fileMenu, L10n.text("command.make_alias"), #selector(ExplorerWindowController.makeAliases(_:)), "a", mask: [.control, .command], own: false)
        add(fileMenu, L10n.text("command.share"), #selector(ExplorerWindowController.shareFiles(_:)), own: false)
        add(fileMenu, L10n.text("command.compress"), #selector(ExplorerWindowController.compressFiles(_:)), own: false)
        add(fileMenu, L10n.text("command.trash"), #selector(ExplorerWindowController.trashFiles(_:)), own: false)
        add(fileMenu, L10n.text("command.properties"), #selector(ExplorerWindowController.properties(_:)), own: false)
        fileMenu.addItem(.separator())
        add(fileMenu, L10n.text("ocr.title"), #selector(extractText))
        add(fileMenu, L10n.text("ocr.batch.title"), #selector(batchOCR))
        secureFolders.addCommands(to: fileMenu)

        let editMenu = menu("menu.edit")
        add(editMenu, L10n.text("command.undo_files"), #selector(undoFiles), "z")
        editMenu.addItem(.separator())
        add(editMenu, L10n.text("command.cut_files"), #selector(cut), "x")
        add(editMenu, L10n.text("command.copy_files"), #selector(copy(_:)), "c")
        add(editMenu, L10n.text("command.paste_files"), #selector(paste), "v")
        add(editMenu, L10n.text("command.move_here"), #selector(moveFilesHere), "v", mask: [.command, .option])
        editMenu.addItem(.separator())
        add(editMenu, L10n.text("command.select_all"), #selector(NSText.selectAll(_:)), "a", own: false)
        add(editMenu, L10n.text("command.copy_path"), #selector(ExplorerWindowController.copyPath(_:)), own: false)

        // View: only what changes what the window shows. Settings live in Options.
        let viewMenu = menu("menu.view")
        for item in ExplorerWindowController.viewModeItems(target: nil) { viewMenu.addItem(item) }
        viewMenu.addItem(.separator())
        let sortItem = viewMenu.addItem(withTitle: L10n.text("view.sort_by"), action: nil, keyEquivalent: "")
        sortItem.submenu = NSMenu(title: sortItem.title)
        for item in ExplorerWindowController.sortItems(target: nil) { sortItem.submenu?.addItem(item) }
        let groupItem = viewMenu.addItem(withTitle: L10n.text("view.group_by"), action: nil, keyEquivalent: "")
        groupItem.submenu = NSMenu(title: groupItem.title)
        for item in ExplorerWindowController.groupItems(target: nil) { groupItem.submenu?.addItem(item) }
        viewMenu.addItem(.separator())
        add(viewMenu, L10n.text("view.hidden"), #selector(ExplorerWindowController.toggleHidden(_:)), own: false)
        add(viewMenu, L10n.text("view.extensions"), #selector(toggleFileExtensions))
        add(viewMenu, L10n.text("preview.title"), #selector(togglePreview))
        add(viewMenu, L10n.text("command.quick_look"), #selector(ExplorerWindowController.toggleQuickLook(_:)), "y", own: false)
        viewMenu.addItem(.separator())
        add(viewMenu, L10n.text("font.increase"), #selector(increaseFonts), "+", mask: .control)
        add(viewMenu, L10n.text("font.decrease"), #selector(decreaseFonts), "-", mask: .control)

        let navMenu = menu("menu.navigate")
        add(navMenu, plain("navigation.back"), #selector(ExplorerWindowController.goBack(_:)), "[", own: false)
        add(navMenu, plain("navigation.forward"), #selector(ExplorerWindowController.goForward(_:)), "]", own: false)
        add(navMenu, plain("navigation.up"), #selector(ExplorerWindowController.goUp(_:)), String(UnicodeScalar(NSUpArrowFunctionKey)!), own: false)
        add(navMenu, L10n.text("command.refresh"), #selector(refresh), "r")
        navMenu.addItem(.separator())
        // When the menus are built again (a new language), the two lists leave their old place first:
        // a menu belongs to one menu at a time.
        for menu in [favoriteFoldersMenu, recentFoldersMenu] {
            menu.supermenu?.items.first { $0.submenu === menu }?.submenu = nil
        }
        navMenu.addItem(withTitle: L10n.text("menu.favorite_folders"), action: nil, keyEquivalent: "").submenu = favoriteFoldersMenu
        navMenu.addItem(withTitle: L10n.text("menu.recent_folders"), action: nil, keyEquivalent: "").submenu = recentFoldersMenu
        favoriteFoldersMenu.title = L10n.text("menu.favorite_folders")
        recentFoldersMenu.title = L10n.text("menu.recent_folders")
        rebuildRecentFoldersMenu()
        rebuildShortcutMenus(force: true)
        navMenu.addItem(.separator())
        add(navMenu, L10n.text("command.edit_address"), #selector(focusAddress), "l")
        add(navMenu, L10n.text("search.title"), #selector(showFileSearch), "f", mask: [.command, .shift])
        navMenu.addItem(.separator())
        add(navMenu, L10n.text("server.connect"), #selector(connectToServer), "k")
        add(navMenu, L10n.text("cloud.manage"), #selector(showCloudSettings))

        let windowMenu = menu("menu.window")
        add(windowMenu, L10n.text("window.minimize"), #selector(NSWindow.performMiniaturize(_:)), "m", own: false)
        add(windowMenu, L10n.text("window.zoom"), #selector(NSWindow.performZoom(_:)), own: false)
        windowMenu.addItem(.separator())
        add(windowMenu, L10n.text("window.front"), #selector(NSApplication.arrangeInFront(_:)), own: false)
        NSApp.windowsMenu = windowMenu

        let helpMenu = menu("menu.help")
        add(helpMenu, L10n.text("help.readme"), #selector(openHelp))
        add(helpMenu, L10n.text("about.issues"), #selector(reportIssue))
        helpMenu.addItem(.separator())
        add(helpMenu, L10n.text("app.about"), #selector(showAbout))
        NSApp.helpMenu = helpMenu

        NSApp.mainMenu = main
        ExplorerStyle.configureMenu(main)
        controller?.rebuildMenuStrip()
    }

    #if !APP_STORE
    @objc private func checkForUpdates(_ sender: Any?) {
        guard let window = controller?.window else { return }
        updater?.checkNow(from: window, announcing: true)
    }
    #endif

    /// The README of the public repository, in the language of the interface.
    @objc private func openHelp(_ sender: Any?) {
        let language = L10n.current.language
        let file = language == .english || language == .system ? "README.md" : "README.\(language.rawValue).md"
        if let url = URL(string: "https://github.com/leoars/my-explorer/blob/main/" + file) { NSWorkspace.shared.open(url) }
    }

    @objc private func reportIssue(_ sender: Any?) {
        if let url = URL(string: "https://github.com/leoars/my-explorer/issues") { NSWorkspace.shared.open(url) }
    }

    @objc private func toggleFileExtensions(_ sender: Any?) { controller?.toggleFileExtensions(sender) }
    @objc private func increaseFonts(_ sender: Any?) { ExplorerStyle.preferences.adjustAllFontSizes(by: 1) }
    @objc private func decreaseFonts(_ sender: Any?) { ExplorerStyle.preferences.adjustAllFontSizes(by: -1) }
    @objc private func cut(_ sender: Any?) {
        if let editor = NSApp.keyWindow?.firstResponder as? NSTextView { editor.cut(sender) }
        else if NSApp.keyWindow === controller?.window, controller?.acceptsFileCommands == true { controller?.cutFiles(sender) }
    }
    @objc private func copy(_ sender: Any?) {
        if let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
            if let controller, editor === controller.address.currentEditor(), !editor.hasMarkedText() {
                controller.copyAddressText(editor)
            } else {
                editor.copy(sender)
            }
        }
        else if NSApp.keyWindow === controller?.window, controller?.acceptsFileCommands == true { controller?.copyFiles(sender) }
    }
    @objc private func paste(_ sender: Any?) {
        if let editor = NSApp.keyWindow?.firstResponder as? NSTextView { editor.paste(sender) }
        else if NSApp.keyWindow === controller?.window, controller?.acceptsFileCommands == true { controller?.pasteFiles(sender) }
    }
    @objc private func moveFilesHere(_ sender: Any?) {
        guard !(NSApp.keyWindow?.firstResponder is NSTextView), NSApp.keyWindow === controller?.window, controller?.acceptsFileCommands == true else { return }
        controller?.moveFilesHere(sender)
    }
    @objc private func undoFiles(_ sender: Any?) {
        if let editor = NSApp.keyWindow?.firstResponder as? NSTextView { editor.undoManager?.undo() }
        else if NSApp.keyWindow === controller?.window { FileCommands.shared.claim(controller); FileCommands.shared.undo() }
    }
    private var aboutWindow: AboutWindowController?
    @objc private func showAbout(_ sender: Any?) {
        // Built anew each time: the language may have changed since it was last shown.
        aboutWindow?.close()
        aboutWindow = AboutWindowController()
        aboutWindow?.showWindow(nil)
        aboutWindow?.window?.makeKeyAndOrderFront(nil)
    }

    @objc private func showFontSettings(_ sender: Any?) {
        if fontSettings == nil { fontSettings = FontSettingsController() }
        fontSettings?.showWindow(nil)
        fontSettings?.window?.makeKeyAndOrderFront(nil)
    }
    @objc private func showOptions(_ sender: Any?) {
        if optionsSettings == nil {
            #if APP_STORE
            let settings = OptionsSettingsController(preferences: startupPreferences, sessionPreferences: sessionPreferences)
            settings.onFolderAccess = { [weak self] in self?.showFolderAccess(nil) }
            #else
            let settings = OptionsSettingsController(preferences: startupPreferences, sessionPreferences: sessionPreferences, updater: updater)
            settings.onMasterPassword = { [weak self] in self?.secureFolders.configureMaster(nil) }
            #endif
            settings.onConnectAssistant = { [weak self] in self?.showAutomationSettings(nil) }
            settings.onChange = { [weak self] in self?.saveSession() }
            settings.onExpandTreeChange = { [weak self] in self?.controller?.syncTreeToOpenFolder() }
            settings.onShowFonts = { [weak self] in self?.showFontSettings(nil) }
            settings.onLanguageChange = { [weak self] in self?.changeLanguage($0) }
            optionsSettings = settings
        }
        #if !APP_STORE
        optionsSettings?.refreshFileViewer()
        #endif
        optionsSettings?.showWindow(nil)
        optionsSettings?.window?.makeKeyAndOrderFront(nil)
    }
    #if APP_STORE
    @objc private func showFolderAccess(_ sender: Any?) {
        if folderAccess == nil { folderAccess = FolderAccessWindowController() }
        folderAccess?.reload()
        folderAccess?.showWindow(nil)
        folderAccess?.window?.makeKeyAndOrderFront(nil)
    }
    #endif
    @objc private func showCloudSettings(_ sender: Any?) {
        if cloudSettings?.window?.isVisible != true {
            let settings = CloudSettingsController()
            settings.onConnected = { [weak self] url in
                guard let self else { return }
                if let controller = self.controller, controller.workspace.activeTab != nil {
                    controller.openConnectedBucket(url)
                } else {
                    let controller = ExplorerWindowController(initialURL: url)
                    self.configureCallbacks(controller)
                    self.controller = controller
                    controller.showWindow(nil)
                    controller.window?.makeKeyAndOrderFront(nil)
                }
            }
            cloudSettings = settings
        }
        cloudSettings?.showWindow(nil)
        cloudSettings?.window?.makeKeyAndOrderFront(nil)
    }

    // The graphical test harness (scripts/smoke-test.sh) is left out of the App Store build.
    #if !APP_STORE
    private func testS3CredentialImport(_ settings: CloudSettingsController) async throws {
        guard let window = settings.window, let content = window.contentView else { throw SmokeFailure.failed("Missing settings window") }
        let views = descendants(of: content)
        func view<T: NSView>(_ key: String, as type: T.Type) throws -> T {
            guard let value = views.first(where: { $0.accessibilityIdentifier() == key }) as? T else {
                throw SmokeFailure.failed("Missing settings control " + key)
            }
            return value
        }
        let button = try view("cloud.import_csv", as: NSButton.self)
        let provider = try view("cloud.provider", as: NSPopUpButton.self)
        let id = try view("cloud.access_key", as: NSTextField.self)
        let secret = try view("cloud.secret", as: NSSecureTextField.self)
        let token = try view("cloud.session_token", as: NSSecureTextField.self)
        let bucket = try view("cloud.bucket", as: NSTextField.self)
        bucket.stringValue = "smoke-test-bucket"
        token.stringValue = "obsolete"
        button.performClick(nil)
        try await waitForCondition("CSV picker") { window.attachedSheet is NSOpenPanel }
        (window.attachedSheet as? NSOpenPanel)?.cancel(nil)
        try await waitForCondition("CSV picker closed") { window.attachedSheet == nil }
        guard token.stringValue == "obsolete" else { throw SmokeFailure.failed("Cancel changed the draft") }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("Access key ID,Secret access key\nid-test,secret-test".utf8).write(to: file)
        settings.fillS3Credentials(from: file)
        try await waitForCondition("CSV imported") { button.isEnabled }
        guard id.stringValue == "id-test", secret.stringValue == "secret-test", token.stringValue.isEmpty,
              bucket.stringValue == "smoke-test-bucket" else { throw SmokeFailure.failed("Incorrect CSV draft") }
        bucket.stringValue = "  "
        let connect = try view("cloud.connect", as: NSButton.self)
        connect.performClick(nil)
        guard views.contains(where: { ($0 as? NSTextField)?.stringValue == L10n.text("cloud.bucket_needed") }),
              bucket.currentEditor() != nil, button.isEnabled, secret.stringValue == "secret-test" else {
            throw SmokeFailure.failed("Missing S3 bucket did not focus the field and preserve the draft")
        }
        try Data("invalid".utf8).write(to: file)
        settings.fillS3Credentials(from: file)
        try await waitForCondition("CSV rejected") { button.isEnabled }
        guard id.stringValue == "id-test", secret.stringValue == "secret-test" else { throw SmokeFailure.failed("Invalid import changed the draft") }
        provider.selectItem(at: 1)
        if let action = provider.action { NSApp.sendAction(action, to: provider.target, from: provider) }
        guard button.isHidden, secret.stringValue.isEmpty else { throw SmokeFailure.failed("Credentials survived provider change") }
        provider.selectItem(at: 0)
        if let action = provider.action { NSApp.sendAction(action, to: provider.target, from: provider) }
        bucket.stringValue = ""
    }

    private func testS3BucketSelection() async throws {
        let settings = CloudSettingsController { credentials, _ in
            guard credentials.secretAccessKey == "smoke" else { throw CloudFailure(.permissionDenied) }
            return .init(buckets: [.init(name: "test-one", region: "us-east-1"),
                                   .init(name: "test-two", region: "sa-east-1")], isPartial: false)
        }
        settings.showWindow(nil)
        defer { settings.close() }
        guard let window = settings.window, let content = window.contentView else { throw SmokeFailure.failed("Missing form") }
        let controls = descendants(of: content)
        func field(_ name: String) -> NSTextField? {
            controls.first { $0.accessibilityIdentifier() == "cloud." + name } as? NSTextField
        }
        guard let button = controls.first(where: { $0.accessibilityIdentifier() == "cloud.bucket_lookup" }) as? NSButton,
              let id = field("access_key"), let key = field("secret"), let bucket = field("bucket"),
              let region = field("region") else { throw SmokeFailure.failed("Missing bucket discovery controls") }
        id.stringValue = "example"
        key.stringValue = "smoke"
        bucket.stringValue = "manual-example"
        for response in [NSApplication.ModalResponse.alertSecondButtonReturn, .alertFirstButtonReturn] {
            button.performClick(nil)
            try await waitForCondition("bucket picker") { window.attachedSheet != nil }
            guard let sheet = window.attachedSheet, let container = sheet.contentView,
                  let picker = descendants(of: container).compactMap({ $0 as? NSPopUpButton }).first,
                  picker.numberOfItems == 2 else { throw SmokeFailure.failed("Missing accessible buckets") }
            picker.selectItem(at: 1)
            window.endSheet(sheet, returnCode: response)
            try await waitForCondition("bucket picker finished") { bucket.isEnabled }
            if response == .alertSecondButtonReturn && bucket.stringValue != "manual-example" {
                throw SmokeFailure.failed("Cancelling changed the manual bucket")
            }
        }
        guard bucket.stringValue == "test-two", region.stringValue == "sa-east-1" else {
            throw SmokeFailure.failed("Wrong selected bucket or region")
        }
        key.stringValue = "denied"
        button.performClick(nil)
        try await waitForCondition("manual bucket fallback") {
            bucket.isEnabled && controls.contains { ($0 as? NSTextField)?.stringValue == L10n.text("cloud.bucket_denied") }
        }
        guard bucket.stringValue == "test-two", region.stringValue == "sa-east-1" else {
            throw SmokeFailure.failed("Denied discovery changed the draft")
        }
    }

    #endif

    private static let cloudSettingsKeys = ["cloud.manage", "cloud.new", "cloud.remove", "cloud.provider", "cloud.name",
        "cloud.bucket", "cloud.region", "cloud.account", "cloud.access_key", "cloud.secret", "cloud.session_token",
        "cloud.sas", "cloud.access_token", "cloud.credentials_note", "cloud.connect", "cloud.testing",
        "cloud.import_csv", "cloud.import_csv_ok", "cloud.import_csv_error", "cloud.bucket_needed", "cloud.import_bucket_needed",
        "cloud.bucket_lookup", "cloud.bucket_keys_needed", "cloud.bucket_searching", "cloud.bucket_partial",
        "cloud.bucket_none", "cloud.bucket_choose", "cloud.bucket_denied"] +
        ["invalidConfiguration", "invalidKey", "authenticationRequired", "permissionDenied", "notFound", "conflict",
         "preconditionFailed", "rateLimited", "serviceUnavailable", "malformedResponse", "insecureTransport", "cancelled",
         "localConflict", "limitExceeded", "io"].map { "cloud.error." + $0 }

    /// Update labels in place so a language switch never copies, discards, or persists draft secrets.
    private func relocalizeCloudSettings(previousText: [String: String]) {
        guard let window = cloudSettings?.window, let content = window.contentView else { return }
        window.title = L10n.text("cloud.manage")
        let translated = Dictionary(previousText.map { ($0.value, L10n.text($0.key)) }, uniquingKeysWith: { first, _ in first })
        for view in descendants(of: content) {
            let identifier = view.accessibilityIdentifier()
            if Self.cloudSettingsKeys.contains(identifier) {
                view.setAccessibilityLabel(L10n.text(identifier))
            }
            if let popup = view as? NSPopUpButton {
                if popup.accessibilityIdentifier() == "cloud.connections" { popup.item(at: 0)?.title = L10n.text("cloud.new") }
            } else if let button = view as? NSButton, let title = translated[button.title] {
                button.title = title
            } else if let label = view as? NSTextField, !label.isEditable, let text = translated[label.stringValue] {
                label.stringValue = text
            }
        }
        content.layoutSubtreeIfNeeded()
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(openShortcutFolder(_:)) { return controller != nil && NSApp.modalWindow == nil }
        #if !APP_STORE
        if menuItem.action == #selector(checkForUpdates) { return controller?.window != nil && updater?.canCheckNow == true }
        #endif
        if menuItem.action == #selector(batchOCR) {
            guard NSApp.keyWindow === controller?.window, let controller else { return false }
            return controller.validateMenuItem(NSMenuItem(title: "", action: #selector(ExplorerWindowController.batchOCR), keyEquivalent: ""))
        }
        if menuItem.action == #selector(extractText) {
            guard NSApp.keyWindow === controller?.window, let controller else { return false }
            return controller.validateMenuItem(NSMenuItem(title: "", action: #selector(ExplorerWindowController.extractText), keyEquivalent: ""))
        }
        if menuItem.action == #selector(closeTab) {
            // With no key window (the application in the background) there is no viewer in front:
            // comparing nil with a viewer that does not exist would call the item "Close viewer".
            let key = NSApp.keyWindow
            let viewer = key != nil && (key === mediaViewer?.window || key === ocrViewer?.window || key === ocrBatchViewer?.window)
            menuItem.title = L10n.text(viewer ? "media.close" : "command.close_tab")
            return controller != nil || mediaViewer?.window?.isVisible == true
        }
        if menuItem.action == #selector(undoFiles) {
            if let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
                menuItem.title = L10n.text("command.undo_files")
                return editor.undoManager?.canUndo == true
            }
            menuItem.title = FileCommands.shared.undoTitle
            return NSApp.keyWindow === controller?.window && !FileCommands.shared.isBusy && FileCommands.shared.undoKind != nil
        }
        let fileActions: [Selector: Selector] = [#selector(copy(_:)): #selector(ExplorerWindowController.copyFiles(_:)),
            #selector(cut(_:)): #selector(ExplorerWindowController.cutFiles(_:)), #selector(paste(_:)): #selector(ExplorerWindowController.pasteFiles(_:))]
        if let action = menuItem.action, let forwarded = fileActions[action] {
            if let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
                if action == #selector(copy(_:)), editor === controller?.address.currentEditor(), !editor.hasMarkedText() {
                    return !editor.string.isEmpty
                }
                return action == #selector(copy(_:)) ? editor.selectedRange().length > 0 : editor.isEditable
            }
            guard let controller, NSApp.keyWindow === controller.window, controller.acceptsFileCommands else { return false }
            return controller.validateMenuItem(NSMenuItem(title: menuItem.title, action: forwarded, keyEquivalent: ""))
        }
        if menuItem.action == #selector(moveFilesHere) {
            guard NSApp.keyWindow === controller?.window, controller?.acceptsFileCommands == true, !(NSApp.keyWindow?.firstResponder is NSTextView),
                  let destination = controller?.pasteDestination(nil) else { return false }
            return FileCommands.shared.canPaste(into: destination) && FileCommands.shared.canTransfer(FileCommands.shared.pasteURLs, to: destination, move: true)
        }
        if menuItem.action == #selector(increaseFonts) || menuItem.action == #selector(decreaseFonts) {
            return controller != nil && NSApp.modalWindow == nil && NSApp.keyWindow?.attachedSheet == nil
                && NSApp.keyWindow?.sheetParent == nil
                && (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true
        }
        if menuItem.action == #selector(togglePreview) { menuItem.state = ExplorerStyle.preferences.showPreviewPane ? .on : .off }
        if menuItem.action == #selector(toggleFileExtensions) {
            menuItem.state = ExplorerStyle.preferences.showFileExtensions ? .on : .off
        }
        return true
    }

    @objc private func selectLanguage(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let language = AppLanguage(rawValue: raw) { changeLanguage(language) }
    }
    @objc private func showAutomationSettings(_ sender: Any?) {
        if automationSettings?.window?.isVisible != true { automationSettings = AutomationSettingsController() }
        automationSettings?.showWindow(nil)
    }
    @objc private func togglePreview(_ sender: Any?) { controller?.togglePreviewPane(sender) }

    @objc private func connectToServer(_ sender: Any?) { controller?.systemVolumes.promptForServer() }
    @objc private func showFileSearch(_ sender: Any?) { controller?.showFileSearch(sender) }
    @objc private func focusAddress(_ sender: Any?) { controller?.focusAddress(sender) }
    @objc private func refresh(_ sender: Any?) { controller?.refresh(sender) }
    @objc private func newTab(_ sender: Any?) { controller?.newTab(sender) }
    @objc private func closeTab(_ sender: Any?) {
        if NSApp.keyWindow === mediaViewer?.window { mediaViewer?.close() }
        else if NSApp.keyWindow === ocrViewer?.window { ocrViewer?.close() }
        else if NSApp.keyWindow === ocrBatchViewer?.window { ocrBatchViewer?.close() }
        else { controller?.closeCurrentTab(sender) }
    }

    @objc private func batchOCR(_ sender: Any?) { controller?.batchOCR(sender) }
    private func showBatchOCR(_ urls: [URL]) {
        guard !terminationRequested else { return }
        if ocrBatchViewer == nil { ocrBatchViewer = OCRBatchWindowController() }
        ocrBatchViewer?.window?.appearance = controller?.window?.appearance
        ocrBatchViewer?.open(urls)
    }
    @objc private func extractText(_ sender: Any?) { controller?.extractText(sender) }
    private func showOCR(_ url: URL) {
        guard !terminationRequested else { return }
        if ocrViewer == nil { ocrViewer = OCRWindowController() }
        ocrViewer?.window?.appearance = controller?.window?.appearance
        ocrViewer?.open(url)
    }

    #if !APP_STORE
    private func runSmokeTest(root: URL, arguments: [String]) {
        Task {
            do {
                guard let controller else { throw SmokeFailure.failed("No window") }
                try await waitForListing(controller)
                if let index = arguments.firstIndex(of: "--quit-operation-smoke"), arguments.indices.contains(index + 1) {
                    try await quitOperationSmoke(root: root, kind: arguments[index + 1])
                    return
                }
                if arguments.contains("--save-tabs-smoke") {
                    try await saveTabsSmoke(root: root)
                    return
                }
                if arguments.contains("--restore-tabs-smoke") {
                    guard let index = arguments.firstIndex(of: "--session-fixture-root"), arguments.indices.contains(index + 1) else { throw SmokeFailure.failed("Missing session fixture root") }
                    try await restoreTabsSmoke(root: URL(fileURLWithPath: arguments[index + 1], isDirectory: true))
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--override-tabs-smoke") {
                    guard sessionPreferences.restoreTabs, controller.workspace.tabs.count == 1,
                          controller.session.history.current.url.path == root.path else { throw SmokeFailure.failed("Explicit directory did not override saved tabs") }
                    print("SMOKE PASS: explicit startup directory overrides saved tabs")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--dialogs-smoke") {
                    try await testDialogPlacement(browser: controller)
                    try await testUpdateCheckAnnouncement(browser: controller)
                    print("SMOKE PASS: dialogs centered on the Explorer window; Check for Updates from the menu says when there is nothing to install and when the check fails")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--vault-smoke") {
                    let directory = root.appendingPathComponent("Documents")
                    let tab = controller.addTab(at: directory)
                    try await waitForListing(controller)
                    let menu = NSMenu()
                    controller.rebuildContextMenu(menu, entries: [FileEntry(url: directory, name: "Documents", isDirectory: true)])
                    guard menu.item(withTitle: L10n.text("vault.protect")) != nil else {
                        throw SmokeFailure.failed("Missing folder protection command")
                    }
                    let vault = root.appendingPathComponent("Example.myexplorervault")
                    controller.rebuildContextMenu(menu, entries: [FileEntry(url: vault, name: vault.lastPathComponent, isDirectory: true)])
                    guard menu.item(withTitle: L10n.text("vault.unlock")) != nil,
                          menu.item(withTitle: L10n.text("vault.reset")) != nil else {
                        throw SmokeFailure.failed("Missing secure folder commands")
                    }
                    tab.filterQuery = "Notes"
                    // A tab inside a folder being locked goes to the folder above; it is not closed.
                    controller.concealSecureFolders([directory])
                    guard controller.workspace.tabs.contains(where: { $0.id == tab.id }), controller.previewedURL == nil,
                          tab.session.history.current.url.explorerIdentity == root.explorerIdentity,
                          !tab.session.history.back.contains(where: { $0.url.explorerIdentity == directory.explorerIdentity }) else {
                        throw SmokeFailure.failed("Lock retained a secure listing or preview, or did not leave for the folder above")
                    }
                    try await waitForListing(controller)
                    try await testProtectFolderSetup(root: root, browser: controller)
                    try await testForgottenMaster(root: root)
                    print("SMOKE PASS: master setup from Protect Folder, cancellation and conversion; a protected folder opened in its own place from a password sheet, in the same tab, with one row (the package while locked, the folder while open), entered again and reached by an address inside it without a second question, not copied, cut or deleted whole while open, renamed together with its package with the tab following, locked with the tabs inside sent to the folder above and the folder selected there, refused while another item has its name, an older image moved from Files to the root, a password sheet taken down by a lock, and what an interrupted run left mounted, with its mount points, cleaned up at launch; inside the open folder pictures shown and kept in memory only, tags, grouping and view mode remembered across a lock, quick actions, permissions, Duplicate, deletion to the folder's own Trash with Undo and Restore, a drop and a paste on its row, a favorite and a recent folder kept and the favorite opened while locked, a saved tab reopened in the folder above, and the tree with its one row, opened from it and left alone by a cancelled password; the lock button of the status bar shown only in or inside the open folder and locking it, the Touch ID box only on a Mac with fingerprints, the folder opened by the fingerprint alone, its key removed by unchecking the box and by a password reset, the idle lock set in Options, started again by a click and firing on time, the Trash window not keeping the folder in use, a file open in another process said with Lock Anyway (kept open on Cancel, locked when accepted) and forced without a question when the screen locks; a forgotten master: a new one made, one folder bound with its password and opened by the new master, another skipped and still opening with its own, the old master remembered binding it and then deleted, a new master with no folders asking nothing else, and I Forgot reached from the master settings")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--trash-undo-smoke") {
                    try await testTrashUndo(root: root, browser: controller)
                    print("SMOKE PASS: sidebar Trash, permanent-delete cancellation, Put Back, Ctrl+Z, Command+Z and name conflicts")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--file-search-smoke") {
                    try await FileSearchController.smoke(root: root)
                    try QuickActionCommands.smoke(in: controller, root: root)
                    print("SMOKE PASS: nested file search, Finder tags, live saved results, quick actions, iCloud menus and Services")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--webdav-smoke"), let index = arguments.firstIndex(of: "--webdav-url"), arguments.indices.contains(index + 2) {
                    try await testWebDAV(controller, root: root, server: arguments[index + 1], share: URL(fileURLWithPath: arguments[index + 2]))
                    print("SMOKE PASS: a real WebDAV mount from Connect to Server: opened in a tab, listed, a file copied in and one copied out by the app's commands, ejected")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--sftp-smoke"), let index = arguments.firstIndex(of: "--sftp-server"), arguments.indices.contains(index + 6) {
                    try await testSFTPConnection(host: arguments[index + 1], port: Int(arguments[index + 2]) ?? 0, user: arguments[index + 3],
                                                 key: URL(fileURLWithPath: arguments[index + 4]), script: URL(fileURLWithPath: arguments[index + 5]),
                                                 root: arguments[index + 6], browser: controller)
                    print("SMOKE PASS: writing on the server (paste in, conflict kept as (2), back to this Mac, moved within, New Folder discarded, rename onto a name in use refused, delete asked for good with Cancel and Delete, a big upload stopped without leftovers, local-only commands off); an SFTP connection with a key: Test Connection asks once about the server's key and keeps it, does not ask again, refuses a changed key with the alert and without connecting, asks again after Forget; Connect saves it with the key in the Keychain (a service of the test's own) and nothing secret in the preferences; browsing: listed in the window, a Unicode folder entered and left, hidden items, sorted and grouped, a file's copy opened with its content, Properties with permissions, an SFTP folder as a favorite, the message and Try Again with the server down, two tabs asking once about a new key, the tree never asking, writing and dragging off; removing it removes the credentials")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--network-smoke") {
                    try await testNetwork(controller)
                    try await testNetworkGroup(controller, root: root)
                    print("SMOKE PASS: Connect to Server takes SMB, NFS, WebDAV and FTP to the system with the right address, explains AFP without mounting, opens an sftp:// address in the SFTP connection settings, filled in, asks about FTP once, refuses identities and keeps the recent servers; the Network group shows the servers found and their status, connects with the preferred or a chosen service, never browses in a smoke run; a folder on a network volume still loading shows the permission hint")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--grouping-smoke") {
                    try await testGrouping(root: root, browser: controller)
                    print("SMOKE PASS: grouping in Details by date, size, kind and tag from View > Group By, headers with counts that cannot be selected, arrows and Select All passing over them, a group collapsed and kept through a new reading, a drop on a header going into the folder, the next item after a deletion across groups, the grouping kept per folder; in the icon views headers over the rows, Select All, arrows across groups, a click collapsing, a drop on a header, the groups and the selection kept between the icons and Details, none in List")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--tags-smoke") {
                    try await testTags(root: root, browser: controller)
                    print("SMOKE PASS: Finder tag dots in the list and the grid, named for accessibility, at most three; a tag added through the gate keeps the other colours and takes the system colour of its name; a tag changed outside the app shows after the folder is read again; tags seen kept apart from the system colours; the tree's Tags section with the seven colours in order and the seen tags by name, a seen tag removed, a click searching the Mac for the tag without keeping a search")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--spring-loading-smoke") {
                    try await testSpringLoading(root: root, browser: controller)
                    print("SMOKE PASS: spring-loaded folders in the list and the grid: open after the delay, not on files, not when moving on or turned off; a cancelled drag goes back with selection, scroll and history; a drop stays, with Back retracing; a drag from the list itself is left alone; tabs switch after the delay, a cancel brings back the first tab and the other as it was, a drop stays")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--s3-drag-smoke") {
                    try await testS3Drag(controller)
                    print("SMOKE PASS: S3 drag, Delete and undo, context-menu cut and paste, Ctrl+X and Command+V; a connection's tree menu opens, keeps as a favorite and disconnects; an S3 folder becomes a favorite, shows in Favorites and opens")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--s3-folder-smoke") {
                    try await testS3FolderMenu(controller)
                    print("SMOKE PASS: New Folder in S3 root and subfolder, cloud overview, and on this Mac without a dialog: default names, selection, Escape cancels and Enter renames in the list; New › Text file, PNG and JPEG images and Markdown file only on this Mac, made at once with the name open without the extension, kept by Escape, numbered when taken, renamed by Enter")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--cloud-reconnect-smoke") {
                    try await CloudConnectionIdentitySmoke.run()
                    try await testCloudReconnect(controller)
                    print("SMOKE PASS: cloud identity, migration, reconnect, focus and disconnect")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--s3-csv-smoke") {
                    showCloudSettings(nil)
                    guard let settings = cloudSettings else { throw SmokeFailure.failed("Missing connection editor") }
                    try await testS3CredentialImport(settings)
                    settings.close()
                    try await testS3BucketSelection()
                    print("SMOKE PASS: S3 CSV import, bucket validation, selection, region and manual fallback")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--address-completion-smoke") {
                    try await testAddressCompletion(root: root, browser: controller)
                    print("SMOKE PASS: address text select all/copy/cut/paste with Control and Command, completion, keyboard navigation, cancellation and focus")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--zip-smoke") {
                    try await testZipBrowsing(root: root, browser: controller)
                    print("SMOKE PASS: ZIP as a folder (in the tree, opened from the list, address and trail, paste in, conflict replaced, new folder, rename, move within, copy out, cut to the disk and back with Undo, opened copy with its changes offered, written, taken back, declined and settled on quitting, delete asked with Cancel and Delete, Undo, Up selecting the ZIP, local-only commands off, the ZIP gone)")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--markdown-smoke") {
                    try await testMarkdownPreview(root: root, browser: controller)
                    print("SMOKE PASS: Markdown preview formatted and as source, tables, tasks, code, footnotes, anchors, local image, local link, remote image not fetched, Quick Look for oversize and non-UTF-8")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--text-preview-smoke") {
                    try await testTextPreviews(root: root, browser: controller)
                    print("SMOKE PASS: preview of code in color, JSON laid out again with its source and its levels collapsed and opened, invalid JSON said with its line, JSON Lines, TypeScript told from a video with the same extension, SVG, an HTML page with scripts off and no request to the network (also after it is put away), with its source, Quick Look for oversize and non-UTF-8, CSV and TSV as tables with their source, ZIP and tar.gz listed, a patch in color, subtitles, a binary property list as XML, a notebook as a document")
                    NSApp.terminate(nil)
                    return
                }
                if let index = arguments.firstIndex(of: "--external-launch-prepare"), arguments.indices.contains(index + 1) {
                    // applicationWillTerminate saves two tabs (Documents, Downloads) for the next run,
                    // or none with restoration off, and keeps the suite.
                    print("SMOKE PASS: launch session prepared (restore \(arguments[index + 1]))")
                    NSApp.terminate(nil)
                    return
                }
                if let index = arguments.firstIndex(of: "--external-launch-smoke"), arguments.indices.contains(index + 1) {
                    let names = controller.workspace.tabs.map { $0.session.history.current.url.lastPathComponent }
                    let active = controller.workspace.activeTab?.session.history.current.url.lastPathComponent
                    if arguments[index + 1] == "restored" {
                        // Restored tabs first, then Pictures; Downloads was already open, so it is reused and ends active.
                        guard names == ["Documents", "Downloads", "Pictures"], active == "Downloads" else {
                            throw SmokeFailure.failed("Launch with restored tabs and folders from outside: \(names), active \(active ?? "-")")
                        }
                        print("SMOKE PASS: folders from outside at launch join the restored tabs, an open one is reused and the last asked is active")
                    } else if arguments[index + 1] == "hidden" {
                        let tab = controller.workspace.activeTab
                        guard names == ["Documents"], tab?.session.showHidden == true,
                              tab?.session.history.current.selectedPaths.contains(where: { $0.hasSuffix("/.launch-secret") }) == true else {
                            throw SmokeFailure.failed("A hidden file from outside at launch was not shown and selected: \(names)")
                        }
                        try await Task.sleep(for: .milliseconds(500))
                        let rows = controller.table.selectedRowIndexes
                        guard rows.count == 1, controller.selectedListEntries.map(\.name) == [".launch-secret"] else {
                            throw SmokeFailure.failed("The list does not show the hidden file from outside selected (rows \(Array(rows)), history \(controller.session.history.current.selectedPaths))")
                        }
                        print("SMOKE PASS: a hidden file from outside at launch shows, selected, in a tab with hidden items")
                    } else {
                        guard names == ["Pictures"], active == "Pictures" else {
                            throw SmokeFailure.failed("Launch without restoration did not open just the folder from outside: \(names)")
                        }
                        print("SMOKE PASS: without restoration, the folder from outside takes the place of the startup folder")
                    }
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--file-commands-smoke") {
                    try await testFileCommands(root: root, browser: controller)
                    try await testNewInTreeAndEmptyBand(root: root, browser: controller)
                    print("SMOKE PASS: Duplicate numbers files and folders, selects the copies and undoes; Make Shortcut beside the original; a folder shortcut opens in the list, a broken one says so; menu items with Command+D and Control+Command+A follow the selection; batch rename with preview, a name in use stopping it, order kept, results selected, the hidden-name question; Properties Locked and Comments saved, shown, kept by Cancel and taken off; a locked item to the Trash asked about, kept by Stop, locked again after a stop that follows Continue, moved by Continue, back locked by Undo; Open With filled on opening, default first, this app left out, Change the Default changing only the default and reporting a refusal, the Always box only for one kind")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--quick-look-smoke") {
                    try await testQuickLook(root: root, browser: controller)
                    print("SMOKE PASS: space opens Quick Look on the selection in details and icons (not inside a typed name), arrows move it, space and an emptied selection close it, View menu item")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--external-open-smoke") {
                    try await testExternalOpen(root: root, browser: controller)
                    print("SMOKE PASS: folders and files from outside open in tabs of the front window, an open folder is reused, files are selected, a hidden file shows in its own tab, missing items change nothing, a minimized window comes back, a folder open in another window is shown there, the file viewer option asks and follows the setting")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--multi-window-smoke") {
                    try await testMultipleWindows(root: root, first: controller)
                    print("SMOKE PASS: New window from the Dock menu and File menu on the front window's folder, its own tabs, owner of its commands, two copies at once with one paused, a move of the same file waiting its turn, both windows through a language change, closing one keeps the app and the other")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--synced-folders-smoke") {
                    try await testSyncedFolders(root: root, browser: controller)
                    print("SMOKE PASS: iCloud Drive and Dropbox appear in the tree when the app comes back, open, follow the list, show their names in Recent, are copied and not moved by a drag, are selected when they turn up under the open folder, keep what is open and go away with their folders")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--shortcuts-smoke") {
                    try await testFolderShortcuts(root: root, browser: controller)
                    print("SMOKE PASS: favorite and recent groups as single tree rows, context menus, Navigate menu with Control+1, stable recent order, the two groups opened in the list, column sort and default order, favorites put in order in the list, options and excluded places")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--inline-rename-smoke") {
                    try await testInlineRename(root: root, browser: controller)
                    print("SMOKE PASS: inline rename clicks, Enter, Escape, double-click, F2 and context menu")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--macro-smoke") {
                    try await testMacros(root: root, browser: controller)
                    print("SMOKE PASS: macro recorded from the keyboard (arrow, F2, editing, Return), run from the icon of Run on another item, pauses left out when the option is off, kept apart from the person's macros; Shift and a number run that macro on the selection, numbered in the menu, never with nothing selected, while a name is typed, in a text field, while recording or from a macro playing")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--deletion-smoke") {
                    try await testDeletionPreference(root: root, browser: controller)
                    print("SMOKE PASS: Delete confirmation, cancellation, immediate trash of the selected file and the next item selected after deleting")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--clipboard-smoke") {
                    try await testLocalClipboard(root: root)
                    print("SMOKE PASS: local clipboard copy, quarantine, conflicts and Undo")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--eject-smoke") {
                    try await testMobileDevicePanel(browser: controller)
                    try await testDisposableEjection(root: root, browser: controller)
                    print("SMOKE PASS: device panel, native ejection, affected and unaffected tabs")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--volumes-smoke") {
                    try await testVolumeNavigation(root: root)
                    print("SMOKE PASS: volume navigation and clicked-volume capacity, used and free space in tree properties")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--buttons-smoke") {
                    try await testOutlinedButtons(root: root, arguments: arguments)
                    print("SMOKE PASS: outlined buttons, enabled/disabled actions, hover, focus, preview toggle, fonts and localization")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--git-smoke") {
                    try await testGitIntegration(root: root, arguments: arguments)
                    print("SMOKE PASS: Git roots, tree/list statuses, branch/worktree, refresh and stale/cancelled requests, folder properties, Escape and an in-app stage with preview")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--stability-smoke") {
                    try await BetaStabilitySmoke.run(root: root, browser: controller)
                    print("SMOKE PASS: beta stability batch50, repeat/cancel/close/reopen, integrity, search, navigation and responsiveness")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--ocr-smoke") {
                    try await testOCR(root: root, arguments: arguments)
                    try await testOCRBatch(root: root, arguments: arguments)
                    try await testAutomation(root: root)
                    print("SMOKE PASS: OCR images/PDF, context/preview, eight languages, copy/export/cancel/close and signed CLI/MCP grants")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--save-layout-smoke") {
                    try await saveLayoutSmoke()
                    return
                }
                if arguments.contains("--restore-layout-smoke") {
                    try await restoreLayoutSmoke()
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--restore-startup-smoke") {
                    guard let index = arguments.firstIndex(of: "--expected-directory"), arguments.indices.contains(index + 1),
                          root.path == arguments[index + 1], startupPreferences.restoreLastFolder else {
                        throw SmokeFailure.failed("App did not reopen in the persisted folder")
                    }
                    print("SMOKE PASS: new app process restored the last folder")
                    NSApp.terminate(nil)
                    return
                }
                if arguments.contains("--close-main-window-smoke") {
                    let audio = root.appendingPathComponent("Media/02-Áudio.wav")
                    controller.onOpenMedia?([FileEntry(url: audio, name: audio.lastPathComponent, isDirectory: false)], audio)
                    try await waitForCondition("media ready before app quit") { self.mediaViewer?.playbackReady == true }
                    mediaViewer?.player?.play()
                    controller.navigate(.visit(root.appendingPathComponent("Documents")))
                    try await waitForListing(controller)
                    showOptions(nil)
                    guard let settings = optionsSettings, !startupPreferences.restoreLastFolder else {
                        throw SmokeFailure.failed("Restore-folder option must start disabled")
                    }
                    settings.restoreFolder.performClick(nil)
                    guard startupPreferences.restoreLastFolder, settings.window?.isVisible == true else {
                        throw SmokeFailure.failed("Options checkbox did not persist")
                    }
                    controller.window?.standardWindowButton(.closeButton)?.performClick(nil)
                    guard controller.window?.isVisible == false, settings.window?.isVisible == true,
                          startupPreferences.initialURL(fallback: root, availableConnectionIDs: []).path == root.appendingPathComponent("Documents").path else {
                        throw SmokeFailure.failed("Red close button did not save the active folder")
                    }
                    print("SMOKE PASS: red close button saved folder with Options and media player open")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        fputs("SMOKE FAIL: app stayed alive after red close button\n", stderr)
                        exit(1)
                    }
                    return
                }
                if arguments.contains("--close-last-tab-smoke") {
                    try sendKey("w", code: 13, flags: .command, to: controller)
                    guard controller.workspace.activeTab == nil, controller.window?.isVisible == false else {
                        throw SmokeFailure.failed("Closing last tab did not close the window")
                    }
                    print("SMOKE PASS: closing the last tab closes the window and terminates normally")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        fputs("SMOKE FAIL: process did not exit after closing the last tab\n", stderr)
                        exit(1)
                    }
                    return
                }
                try await testVolumeNavigation(root: root)
                guard controller.table.numberOfRows > 0 else { throw SmokeFailure.failed("Empty fixture") }
                let row = controller.session.entries.firstIndex { $0.name == "Documents" }
                guard let row else { throw SmokeFailure.failed("Missing Documents fixture") }
                controller.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                controller.navigate(.visit(root.appendingPathComponent("Documents")))
                try await waitForListing(controller)
                guard controller.session.history.current.url.lastPathComponent == "Documents" else {
                    throw SmokeFailure.failed("Navigation failed")
                }
                controller.goBack(nil)
                try await waitForListing(controller)
                guard controller.table.selectedRow == row else { throw SmokeFailure.failed("Selection was not restored") }
                controller.goForward(nil)
                try await waitForListing(controller)
                controller.goUp(nil)
                try await waitForListing(controller)
                guard controller.table.selectedRow == row else {
                    throw SmokeFailure.failed("Up did not select child: row=\(controller.table.selectedRow), expected=\(row), selection=\(controller.session.history.current.selectedPaths), entries=\(controller.session.entries.map(\.id))")
                }
                controller.filter.stringValue = "Roadmap"
                controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: controller.filter))
                guard controller.table.numberOfRows == 1 else { throw SmokeFailure.failed("Filter did not narrow the listing") }
                controller.filter.stringValue = ""
                controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: controller.filter))
                let outline = controller.tree.outline
                guard let homeNode = outline.item(atRow: 0) as? FolderNode else { throw SmokeFailure.failed("Missing tree root") }
                outline.expandItem(homeNode)
                for _ in 0..<1000 {
                    if outline.isItemExpanded(homeNode) { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                guard outline.isItemExpanded(homeNode), controller.session.history.current.url.path == root.path else {
                    throw SmokeFailure.failed("Expanding tree must load children without navigating")
                }
                guard let documentRow = (0..<outline.numberOfRows).first(where: {
                    (outline.item(atRow: $0) as? FolderNode)?.url.path == root.appendingPathComponent("Documents").path
                }) else { throw SmokeFailure.failed("Missing child in tree") }
                outline.selectRowIndexes(IndexSet(integer: documentRow), byExtendingSelection: false)
                try await waitForListing(controller)
                guard controller.session.history.current.url.lastPathComponent == "Documents" else {
                    throw SmokeFailure.failed("Tree selection did not navigate")
                }
                controller.goUp(nil)
                try await waitForListing(controller)
                try await testTabs(controller, root: root)
                try await testLanguages(root: root, arguments: arguments)
                try await testOutlinedButtons(root: root, arguments: arguments)
                try await testFileUpdates(root: root)
                try await testDisplaySettings(root: root, arguments: arguments)
                try testFontShortcuts()
                try await testFileCommandFocus()
                try await testFileTypeIcons(root: root, arguments: arguments)
                try await testGitIntegration(root: root, arguments: arguments)
                try await testLargeDirectory(root: root)
                try await testFileSharing(root: root)
                try await testInterruptionNotice(root: root)
                try await testMediaViewer(root: root, arguments: arguments)
                try await testMediaLoadingLifecycle(root: root)
                try await testOCR(root: root, arguments: arguments)
                    try await testOCRBatch(root: root, arguments: arguments)
                try await testLocalClipboard(root: root)
                try await testArchiveCommands(root: root)
                try await testCloudConnections(root: root)
                try await testAutomation(root: root)
                try await testPreviewPane(root: root, arguments: arguments)
                try await testPreviewLoading(root: root)
                guard let controller = self.controller else { throw SmokeFailure.failed("Missing localized window") }
                if let index = arguments.firstIndex(of: "--preview"), arguments.indices.contains(index + 1) {
                    try await Task.sleep(for: .milliseconds(600))
                    try await waitForListing(controller)
                    controller.window?.makeKeyAndOrderFront(nil)
                    controller.window?.makeFirstResponder(controller.table)
                    try await Task.sleep(for: .milliseconds(80))
                    guard controller.fileScroll.contentView.bounds.minY == -controller.fileScroll.contentView.contentInsets.top else {
                        throw SmokeFailure.failed("Top row overlaps the table header")
                    }
                    try controller.savePreview(to: URL(fileURLWithPath: arguments[index + 1]))
                }
                print("SMOKE PASS: navigation, eight languages, fonts, Git status/worktrees, image/audio/video viewer, OCR, clipboard/Undo, ZIP, cloud, signed CLI/broker, MCP and grants")
                NSApp.terminate(nil)
            } catch {
                fputs("SMOKE FAIL: \(error)\n", stderr)
                exit(1)
            }
        }
    }

    #endif

    private func showInterruptionNotices() {
        let store = FileCommands.shared.interruptionStore
        let notices = store.pendingNotices
        guard !notices.isEmpty, let window = controller?.window, window.isVisible else { return }
        let alert = NSAlert()
        alert.messageText = L10n.text("startup.interruption_title")
        let messages = notices.map { notice -> String in
            switch notice.code {
            case .partialOperation: return L10n.text("operation.partial")
            case .recoveryRequired: return L10n.text("operation.recovery")
            case .cloudCancellationUncertain: return L10n.text("cloud.cancel_notice")
            case .deletionPartial: return L10n.text("deletion.partial")
            }
        }
        var details = messages.joined(separator: "\n\n")
        let paths = notices.flatMap(\.recoveryPaths)
        if !paths.isEmpty { details += "\n\n" + paths.joined(separator: "\n") }
        if notices.contains(where: \.additionalRecoveryLocations) { details += "\n\n" + L10n.text("startup.recovery_overflow") }
        alert.informativeText = L10n.text("startup.interruption_help")
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 580, height: CGFloat(min(300, max(120, notices.count * 55 + paths.count * 18)))))
        scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
        let text = NSTextView(frame: scroll.bounds)
        text.isEditable = false; text.isSelectable = true; text.isRichText = false
        text.font = ExplorerStyle.font(.files); text.string = details
        text.textContainer?.widthTracksTextView = true
        text.autoresizingMask = [.width]; text.isVerticallyResizable = true
        text.setAccessibilityIdentifier("startup.interruption.details")
        scroll.documentView = text; alert.accessoryView = scroll
        alert.addButton(withTitle: L10n.text("startup.interruption_ack"))
        alert.addButton(withTitle: L10n.text("dialog.cancel"))
        interruptionAlert = alert
        let ids = Set(notices.map(\.id))
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { store.acknowledge(ids: ids) }
            self?.interruptionAlert = nil
        }
    }

    #if !APP_STORE
    private func testInterruptionNotice(root: URL) async throws {
        guard let browser = controller, let window = browser.window else { throw SmokeFailure.failed("Missing notice browser") }
        let store = FileCommands.shared.interruptionStore
        let recovery = root.appendingPathComponent("Recovery fixture")
        store.append(code: .recoveryRequired, recoveryLocations: [recovery])
        showInterruptionNotices()
        guard let notice = interruptionAlert,
              let scroll = notice.accessoryView as? NSScrollView,
              let text = scroll.documentView as? NSTextView, text.string.contains(recovery.path),
              !store.pendingNotices.isEmpty else { throw SmokeFailure.failed("Recovery notice was not visible/selectable or was consumed on startup") }
        window.endSheet(notice.window, returnCode: .alertSecondButtonReturn)
        try await waitForCondition("notice dismissal") { self.interruptionAlert == nil }
        guard !store.pendingNotices.isEmpty else { throw SmokeFailure.failed("Dismissal lost recovery notice") }
        showInterruptionNotices()
        guard let shown = interruptionAlert else { throw SmokeFailure.failed("Recovery notice did not reopen") }
        window.endSheet(shown.window, returnCode: .alertFirstButtonReturn)
        try await waitForCondition("notice acknowledgement") { self.interruptionAlert == nil && store.pendingNotices.isEmpty }
    }

    private func quitOperationSmoke(root: URL, kind: String) async throws {
        guard let browser = controller else { throw SmokeFailure.failed("Missing shutdown browser") }
        let base = root.appendingPathComponent("Shutdown-" + kind)
        let source = base.appendingPathComponent("source"), destination = base.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let original = Data("existing destination\n".utf8), first = Data("completed first item\n".utf8)
        try original.write(to: destination.appendingPathComponent("Second.txt"))
        try Data("new source\n".utf8).write(to: source.appendingPathComponent("Second.txt"))
        var expected = ["Second.txt": original]
        let commands = FileCommands.shared
        if kind == "cloud" {
            commands.run("cloud.transfer.title") {
                do { try await Task.sleep(for: .seconds(30)) }
                catch { throw StorageTransferFailure(.cancelled, completedCount: 1) }
                return []
            }
            quitSmokeExpectation = (.cloudCancellationUncertain, destination, expected)
        } else {
            var urls = [source.appendingPathComponent("Second.txt")]
            if kind == "paused" {
                try first.write(to: source.appendingPathComponent("First.txt"))
                urls.insert(source.appendingPathComponent("First.txt"), at: 0)
                expected["First.txt"] = first
            }
            commands.transfer(urls, to: destination, move: false)
            try await waitForCondition("shutdown conflict ready") { commands.hasPendingDecision }
            if kind == "paused" {
                guard try Data(contentsOf: destination.appendingPathComponent("First.txt")) == first else { throw SmokeFailure.failed("First transfer item not completed before quit") }
                commands.togglePause(nil)
                guard NSApp.windows.contains(where: { window in
                    window.contentView.map { descendants(of: $0).contains { ($0 as? NSButton)?.title == L10n.text("operation.resume") } } == true
                }) else { throw SmokeFailure.failed("Transfer did not pause before quit") }
            }
            quitSmokeExpectation = (kind == "paused" ? .partialOperation : nil, destination, expected)
        }
        guard commands.isBusy, commands.onIdle == nil else { throw SmokeFailure.failed("Shutdown must exercise a real busy command without alert suppression") }
        if kind == "conflict" {
            guard let quit = NSApp.mainMenu?.items.first?.submenu?.items.first(where: { $0.keyEquivalent == "q" }),
                  let action = quit.action, NSApp.sendAction(action, to: quit.target, from: quit) else { throw SmokeFailure.failed("Quit menu action missing") }
        } else { browser.window?.standardWindowButton(.closeButton)?.performClick(nil) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self, weak browser] in
            let state = "requested=\(self?.terminationRequested ?? false), ready=\(self?.terminationReady ?? false), visible=\(browser?.window?.isVisible ?? false), shuttingDown=\(FileCommands.shared.shuttingDown), busy=\(FileCommands.shared.isBusy), decision=\(FileCommands.shared.hasPendingDecision)"
            fputs("SMOKE FAIL: operation or modal prevented app shutdown: \(state)\n", stderr); exit(1)
        }
    }

    private func verifyQuitOperationSmoke() {
        guard let expected = quitSmokeExpectation else { return }
        let commands = FileCommands.shared
        guard commands.shuttingDown, !commands.isBusy, !commands.hasPendingDecision,
              expected.code.map({ code in commands.interruptionStore.pendingNotices.contains { $0.code == code } }) ?? commands.interruptionStore.pendingNotices.isEmpty else {
            fputs("SMOKE FAIL: shutdown state or durable interruption notice missing\n", stderr); exit(1)
        }
        for (name, bytes) in expected.files {
            guard (try? Data(contentsOf: expected.destination.appendingPathComponent(name))) == bytes else {
                fputs("SMOKE FAIL: shutdown damaged completed/existing fixture data\n", stderr); exit(1)
            }
        }
        print("SMOKE PASS: shutdown cancelled operation, closed decisions, preserved fixture data and recorded required notices")
    }

    private func saveTabsSmoke(root: URL) async throws {
        guard let browser = controller else { throw SmokeFailure.failed("Missing session browser") }
        let missing = root.appendingPathComponent("RestoreGone")
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: false)
        browser.navigate(.visit(root.appendingPathComponent("Documents")))
        try await waitForListing(browser)
        let documents = browser.workspace.activeTab!
        documents.sortKey = .modified; documents.sortAscending = false
        documents.session.toggleHidden(); try await waitForListing(browser)
        let downloads = browser.addTab(at: root.appendingPathComponent("Downloads"))
        try await waitForListing(browser)
        downloads.sortKey = .size; downloads.sortAscending = true
        let pictures = browser.addTab(at: root.appendingPathComponent("Pictures"))
        try await waitForListing(browser)
        pictures.sortKey = .kind; pictures.sortAscending = false
        _ = browser.addTab(at: missing); try await waitForListing(browser)
        browser.selectTab(id: downloads.id); try await waitForListing(browser)
        showOptions(nil)
        guard let options = optionsSettings, !sessionPreferences.restoreTabs else { throw SmokeFailure.failed("Session restoration must start disabled") }
        options.restoreTabs.performClick(nil)
        guard sessionPreferences.restoreTabs, !options.restoreFolder.isEnabled else { throw SmokeFailure.failed("Session checkbox precedence missing") }
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--preview"), arguments.indices.contains(index + 1),
           let content = options.window?.contentView?.superview {
            try await Task.sleep(for: .milliseconds(150))
            content.layoutSubtreeIfNeeded()
            options.window?.displayIfNeeded()
            guard let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { throw SmokeFailure.failed("Missing Options preview bitmap") }
            content.cacheDisplay(in: content.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else { throw SmokeFailure.failed("Missing Options PNG") }
            try png.write(to: URL(fileURLWithPath: arguments[index + 1]))
        }
        options.close()
        let before = sessionPreferences.restorationPlan(fallback: root, availableConnectionIDs: [])
        guard before?.tabs.count == 4, before?.activeIndex == 1 else { throw SmokeFailure.failed("Session snapshot not saved") }
        changeLanguage(.english)
        changeLanguage(.portuguese)
        rebuildInterface()
        try await Task.sleep(for: .milliseconds(350))
        guard let current = controller,
              sessionPreferences.restorationPlan(fallback: root, availableConnectionIDs: []) == before,
              current.workspace.activeID == downloads.id else { throw SmokeFailure.failed("Rebuild altered tab snapshot or active identity") }
        // The next process must handle a tab whose folder disappeared after it was saved.
        try FileManager.default.removeItem(at: missing)
        current.window?.standardWindowButton(.closeButton)?.performClick(nil)
        print("SMOKE PASS: four tabs/order/active/sort/hidden saved across language and window rebuild")
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { fputs("SMOKE FAIL: session-save process did not quit\n", stderr); exit(1) }
    }

    private func restoreTabsSmoke(root: URL) async throws {
        guard let browser = controller else { throw SmokeFailure.failed("Missing restored browser") }
        let tabs = browser.workspace.tabs
        guard tabs.count == 4, tabs.map({ $0.session.history.current.url.lastPathComponent }) == ["Documents", "Downloads", "Pictures", "RestoreGone"],
              browser.workspace.activeID == tabs[1].id,
              tabs[0].pendingInitialLoad, !tabs[1].pendingInitialLoad, tabs[2].pendingInitialLoad, tabs[3].pendingInitialLoad,
              tabs[0].sortKey == .modified, !tabs[0].sortAscending, tabs[0].session.showHidden,
              tabs[1].sortKey == .size, tabs[1].sortAscending,
              tabs[2].sortKey == .kind, !tabs[2].sortAscending else {
            throw SmokeFailure.failed("Session order/active/lazy state or per-tab settings not restored")
        }
        browser.selectTab(id: tabs[0].id); try await waitForListing(browser)
        guard !tabs[0].pendingInitialLoad, browser.table.sortDescriptors.first?.key == "modified",
              browser.table.sortDescriptors.first?.ascending == false, browser.session.showHidden else { throw SmokeFailure.failed("Restored tab view did not apply") }
        browser.selectTab(id: tabs[3].id)
        try await waitForCondition("restored missing folder fallback") {
            !tabs[3].session.isLoading && tabs[3].session.history.current.url.path == root.path && tabs[3].restorationUnavailableURL != nil
        }
        guard browser.errorLabel.stringValue == L10n.text("options.restore_unavailable"), !browser.errorLabel.isHidden,
              tabs[3].session.history.back.isEmpty else { throw SmokeFailure.failed("Restoration fallback lacks warning or kept invalid Back history") }
        browser.navigate(.visit(root.appendingPathComponent("Pictures"))); try await waitForListing(browser)
        guard tabs[3].restorationUnavailableURL == nil, browser.errorLabel.isHidden else { throw SmokeFailure.failed("Fallback warning survived user navigation") }
        showOptions(nil)
        optionsSettings?.restoreTabs.performClick(nil)
        guard !sessionPreferences.restoreTabs,
              sessionPreferences.restorationPlan(fallback: root, availableConnectionIDs: []) == nil else { throw SmokeFailure.failed("Disabling session restore did not clear snapshot") }
        optionsSettings?.restoreTabs.performClick(nil)
        browser.selectTab(id: tabs[1].id)
        print("SMOKE PASS: new process restored tabs/active/lazy settings; missing folder fallback and disabling verified")
    }

    private static let smokeColumnOrder = ["size", "name", "kind", "modified"]
    private static let smokeColumnWidths: [String: CGFloat] = ["name": 415, "modified": 188, "kind": 142, "size": 118]

    private func assertSmokeColumns(_ browser: ExplorerWindowController) throws {
        // The iCloud column is not part of the saved layout: it always sits next to the name.
        let saved = browser.table.tableColumns.filter { $0.identifier != ExplorerWindowController.cloudColumn }
        guard saved.map({ $0.identifier.rawValue }) == Self.smokeColumnOrder,
              saved.allSatisfy({ abs($0.width - Self.smokeColumnWidths[$0.identifier.rawValue]!) < 1 }) else {
            throw SmokeFailure.failed("Column order or widths were not restored by stable IDs")
        }
    }

    private func saveLayoutSmoke() async throws {
        guard let browser = controller, let window = browser.window, let suite = smokeDefaultsName else { throw SmokeFailure.failed("Missing layout fixture") }
        window.setContentSize(NSSize(width: 1100, height: 680))
        if let screen = window.screen { window.setFrameOrigin(NSPoint(x: screen.visibleFrame.minX + 30, y: screen.visibleFrame.minY + 30)) }
        ExplorerStyle.preferences.setShowPreviewPane(true)
        browser.sidebarWidth = 245
        browser.previewPaneWidth = 265
        for (index, id) in Self.smokeColumnOrder.enumerated() {
            browser.table.moveColumn(browser.table.column(withIdentifier: NSUserInterfaceItemIdentifier(id)), toColumn: index)
        }
        for column in browser.table.tableColumns {
            if let width = Self.smokeColumnWidths[column.identifier.rawValue] { column.width = width }
        }
        browser.table.sortDescriptors = [NSSortDescriptor(key: "modified", ascending: false)]
        // Hidden items left the window for the View menu (build 55).
        guard let viewMenu = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: { $0.indexOfItem(withTitle: L10n.text("view.hidden")) >= 0 }) else {
            throw SmokeFailure.failed("Missing hidden-files menu item")
        }
        window.makeKeyAndOrderFront(nil)
        viewMenu.performActionForItem(at: viewMenu.indexOfItem(withTitle: L10n.text("view.hidden")))
        guard browser.session.showHidden else { throw SmokeFailure.failed("The View menu did not show hidden items") }
        try await waitForListing(browser)
        try await Task.sleep(for: .milliseconds(300))
        guard ExplorerStyle.browserPreferences.columnOrder == Self.smokeColumnOrder else { throw SmokeFailure.failed("Column notifications did not save layout") }
        browser.togglePreviewPane(nil)
        browser.savePresentation()
        guard abs(ExplorerStyle.browserPreferences.previewWidth - 265) < 2 else { throw SmokeFailure.failed("Hiding preview lost its width") }
        browser.togglePreviewPane(nil)
        changeLanguage(.german)
        ExplorerStyle.preferences.setFontSize(15, for: .files)
        guard let current = controller else { throw SmokeFailure.failed("Missing rebuilt layout") }
        try await waitForListing(current)
        try assertSmokeColumns(current)
        current.savePresentation()
        guard abs(current.sidebarWidth - 245) < 2, abs(current.previewPaneWidth - 265) < 2 else {
            throw SmokeFailure.failed("Rebuild lost panel widths")
        }
        UserDefaults(suiteName: suite)?.set(NSStringFromRect(current.window!.frame), forKey: "layoutSmoke.expectedFrame")
        print("SMOKE PASS: custom columns, panels, window, sort and hidden files saved through rebuild and close")
        current.window?.performClose(nil)
    }

    private func restoreLayoutSmoke() async throws {
        guard let browser = controller, let suite = smokeDefaultsName,
              let expected = UserDefaults(suiteName: suite)?.string(forKey: "layoutSmoke.expectedFrame"), let window = browser.window else {
            throw SmokeFailure.failed("Missing restarted layout")
        }
        try assertSmokeColumns(browser)
        let frame = NSRectFromString(expected)
        guard browser.previewPaneVisible, abs(browser.previewPaneWidth - 265) < 2, abs(browser.sidebarWidth - 245) < 2,
              browser.workspace.activeTab?.sortKey == .modified, browser.workspace.activeTab?.sortAscending == false,
              browser.session.showHidden, browser.session.entries.contains(where: { $0.name == ".hidden" }),
              abs(window.frame.minX - frame.minX) < 2, abs(window.frame.minY - frame.minY) < 2,
              abs(window.frame.width - frame.width) < 2, abs(window.frame.height - frame.height) < 2 else {
            throw SmokeFailure.failed("New app process lost panels, window, ordering or hidden-files preference")
        }
        print("SMOKE PASS: new app process restored column order/widths, window, panels, sort and hidden files")
    }

    private func testPreviewPane(root: URL, arguments: [String]) async throws {
        guard let original = controller, !original.previewPaneVisible else { throw SmokeFailure.failed("Preview must start hidden") }
        func select(_ name: String, in window: ExplorerWindowController) throws {
            guard let index = (0..<window.table.numberOfRows).first(where: { window.tableView(window.table, typeSelectStringFor: nil, row: $0) == name }) else { throw SmokeFailure.failed("Missing preview fixture") }
            window.table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        }
        try select("Preview.png", in: original)
        let sidebar = original.sidebarWidth
        original.previewButton.performClick(nil)
        guard original.previewPaneVisible, original.previewedURL?.lastPathComponent == "Preview.png", original.previewButton.state == .on else { throw SmokeFailure.failed("Preview toggle did not show selected image") }
        original.previewPaneWidth = 280
        for _ in 0..<200 {
            if original.previewImageLoaded { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard original.previewImageLoaded else { throw SmokeFailure.failed("Selected PNG did not render") }
        try select("Example.pdf", in: original)
        guard original.previewedURL?.lastPathComponent == "Example.pdf" else { throw SmokeFailure.failed("PDF preview did not update") }
        try select("Notes.txt", in: original)
        guard original.previewedURL?.lastPathComponent == "Notes.txt" else { throw SmokeFailure.failed("Text preview did not update") }
        try select("Documents", in: original)
        guard original.previewedURL == nil, original.previewMessage == L10n.text("preview.folder") else { throw SmokeFailure.failed("Folder retained stale file preview") }
        original.table.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
        guard original.previewedURL == nil, original.previewMessage == L10n.text("preview.multiple") else { throw SmokeFailure.failed("Multiple selection retained preview") }
        try select("Preview.png", in: original)
        changeLanguage(.german)
        guard let translated = controller, translated.previewPaneVisible, translated.previewedURL?.lastPathComponent == "Preview.png",
              abs(translated.previewPaneWidth - 280) < 2 else { throw SmokeFailure.failed("Language change lost preview") }
        ExplorerStyle.preferences.setFontSize(15, for: .files)
        guard let enlarged = controller, enlarged.previewPaneVisible, enlarged.previewedURL?.lastPathComponent == "Preview.png" else { throw SmokeFailure.failed("Font change lost preview") }
        ExplorerStyle.preferences.resetFonts(); changeLanguage(.portuguese)
        guard let current = controller else { throw SmokeFailure.failed("Lost preview window") }
        for _ in 0..<200 {
            if current.previewImageLoaded { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard current.previewImageLoaded else { throw SmokeFailure.failed("Rebuilt preview image did not render") }
        if let index = arguments.firstIndex(of: "--preview"), arguments.indices.contains(index + 1) {
            try await Task.sleep(for: .milliseconds(600))
            let path = URL(fileURLWithPath: arguments[index + 1]).deletingPathExtension().path + "-preview.png"
            try current.savePreview(to: URL(fileURLWithPath: path))
        }
        let selection = current.table.selectedRowIndexes
        current.togglePreviewPane(nil)
        guard !current.previewPaneVisible, current.previewedURL == nil, current.table.selectedRowIndexes == selection,
              abs(current.sidebarWidth - sidebar) < 2 else { throw SmokeFailure.failed("Hiding preview lost selection or sidebar") }
        current.togglePreviewPane(nil)
        guard abs(current.previewPaneWidth - 280) < 2 else { throw SmokeFailure.failed("Preview width was not retained") }
        current.togglePreviewPane(nil)
        // Unit-level view test for a remote item: it must never construct a Quick Look preview.
        let preview = PreviewPaneController()
        preview.update(entries: [FileEntry(url: RemoteLocation.url(connectionID: UUID(), key: "photo.png"), name: "photo.png", isDirectory: false)])
        guard preview.previewedURL == nil, preview.message == L10n.text("preview.remote") else { throw SmokeFailure.failed("Remote selection triggered preview") }
        preview.update(entries: [FileEntry(url: root.appendingPathComponent("Preview.png"), name: "Preview.png", isDirectory: false)])
        preview.update(entries: [FileEntry(url: root, name: "Folder", isDirectory: true)])
        try await Task.sleep(for: .milliseconds(100))
        guard !preview.previewImageLoaded, preview.previewedURL == nil else { throw SmokeFailure.failed("Stale image replaced folder placeholder") }
        let invalid = root.appendingPathComponent("Invalid-preview.png")
        try Data("not an image".utf8).write(to: invalid)
        defer { try? FileManager.default.removeItem(at: invalid) }
        preview.update(entries: [FileEntry(url: invalid, name: invalid.lastPathComponent, isDirectory: false)])
        for _ in 0..<200 {
            if preview.message == L10n.text("preview.unavailable") { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard !preview.previewImageLoaded, preview.message == L10n.text("preview.unavailable") else { throw SmokeFailure.failed("Invalid image did not report preview failure") }
    }

    private func testPreviewLoading(root: URL) async throws {
        let folder = root.appendingPathComponent("PreviewCacheFixtures")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = root.appendingPathComponent("Preview.png")
        let imageURL = folder.appendingPathComponent("cached.png")
        try FileManager.default.copyItem(at: source, to: imageURL)
        let entry = FileEntry(url: imageURL, name: "cached.png", isDirectory: false)
        let loader = PreviewImageLoader()
        guard case .image = await loader.prepare(entry, image: true, maximumEdge: 640),
              case .image = await loader.prepare(entry, image: true, maximumEdge: 640),
              await loader.decodeCount == 1 else { throw SmokeFailure.failed("Repeated preview did not use image cache") }
        try Data(contentsOf: root.appendingPathComponent("Media/01-Imagem 日本語.png")).write(to: imageURL)
        guard case .image = await loader.prepare(entry, image: true, maximumEdge: 640),
              await loader.decodeCount == 2 else { throw SmokeFailure.failed("Modified image reused stale cached pixels") }
        for index in 0..<35 {
            let url = folder.appendingPathComponent("image-\(index).png")
            try FileManager.default.copyItem(at: source, to: url)
            _ = await loader.prepare(FileEntry(url: url, name: url.lastPathComponent, isDirectory: false), image: true, maximumEdge: 1600)
        }
        guard await loader.cachedByteCount <= 32 * 1024 * 1024, await loader.cachedItemCount <= 32 else {
            throw SmokeFailure.failed("Preview cache exceeded its memory/count budget")
        }
        let deferredLoader = PreviewImageLoader()
        let deferred = PreviewPaneController(imageLoader: deferredLoader)
        deferred.update(entries: [entry]); deferred.closePreview()
        try await Task.sleep(for: .milliseconds(200))
        guard await deferredLoader.decodeCount == 0, !deferred.previewImageLoaded, deferred.previewedURL == nil else {
            throw SmokeFailure.failed("Closing during preview debounce still decoded or displayed an image")
        }
        let offlineLoader = PreviewImageLoader(fileAccess: { _, _ in .needsDownload })
        let offline = PreviewPaneController(imageLoader: offlineLoader)
        for name in ["offline.png", "offline.mp4"] {
            offline.update(entries: [FileEntry(url: folder.appendingPathComponent(name), name: name, isDirectory: false)])
            try await waitForCondition("offline preview message") { offline.message == L10n.text("preview.needs_download") }
            guard await offlineLoader.decodeCount == 0, !offline.previewImageLoaded,
                  !descendants(of: offline.view).contains(where: { $0.accessibilityIdentifier() == "explorer.preview.content" }) else {
                throw SmokeFailure.failed("Offline file opened a decoder or Quick Look")
            }
        }
        offline.closePreview()
        let slowLoader = PreviewImageLoader(fileAccess: { _, _ in
            Thread.sleep(forTimeInterval: 0.4)
            return .unavailable
        })
        let slow = PreviewPaneController(imageLoader: slowLoader)
        slow.update(entries: [entry])
        try await Task.sleep(for: .milliseconds(180))
        let started = ContinuousClock.now
        slow.closePreview()
        try await Task.sleep(for: .milliseconds(20))
        guard started.duration(to: .now) < .milliseconds(250) else { throw SmokeFailure.failed("Slow metadata blocked preview close/UI heartbeat") }
        try await Task.sleep(for: .milliseconds(450))
        guard slow.previewedURL == nil, !slow.previewImageLoaded else { throw SmokeFailure.failed("Late preview result survived close") }
    }

    private func makeOCRFixture(_ url: URL, text: String, pdf: Bool) throws {
        let previous = NSGraphicsContext.current
        defer { NSGraphicsContext.current = previous }
        let bounds = NSRect(x: 0, y: 0, width: 1000, height: 240)
        if pdf {
            var mediaBox = bounds
            guard let context = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else { throw SmokeFailure.failed("OCR PDF fixture") }
            context.beginPDFPage(nil)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            NSColor.white.setFill(); bounds.fill()
            (text as NSString).draw(at: NSPoint(x: 30, y: 90), withAttributes: [.font: NSFont.systemFont(ofSize: 44), .foregroundColor: NSColor.black])
            context.endPDFPage(); context.closePDF()
        } else {
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1000, pixelsHigh: 240, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw SmokeFailure.failed("OCR image fixture") }
            NSGraphicsContext.current = context
            NSColor.white.setFill(); bounds.fill()
            (text as NSString).draw(at: NSPoint(x: 30, y: 90), withAttributes: [.font: NSFont.systemFont(ofSize: 44), .foregroundColor: NSColor.black])
            guard let data = bitmap.representation(using: .png, properties: [:]) else { throw SmokeFailure.failed("OCR PNG fixture") }
            try data.write(to: url)
        }
    }

    // The first accurate multilingual request may compile Vision models on this Mac.
    // Allow language discovery (15 seconds), recognition, and delivery to the UI.
    private var ocrSmokeTimeout: Duration { .seconds(OCRLimits().timeoutSeconds + 20) }

    private func testOCRToolbar(_ browser: ExplorerWindowController, image: URL, pdf: URL) async throws {
        let originalDirectory = browser.session.history.current.url
        browser.navigate(.visit(image.deletingLastPathComponent()))
        try await waitForListing(browser)
        // The OCR commands live in the "More" menu of the command bar: always listed, enabled
        // only for a selection they apply to.
        func command(_ id: String) throws -> NSMenuItem {
            guard let item = browser.moreMenu.items.first(where: { $0.identifier?.rawValue == id }) else {
                throw SmokeFailure.failed("Missing command in the More menu: " + id)
            }
            return item
        }
        func run(_ item: NSMenuItem) {
            if let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
        }
        let extract = try command("explorer.toolbar.extractText"), searchablePDF = try command("explorer.toolbar.searchablePDF")
        browser.table.deselectAll(nil)
        guard !browser.validateMenuItem(extract), !browser.validateMenuItem(searchablePDF) else {
            throw SmokeFailure.failed("Document actions enabled without a selection")
        }
        func row(for source: URL) throws -> Int {
            let stem = source.deletingPathExtension().lastPathComponent
            guard let row = (0..<browser.table.numberOfRows).first(where: {
                let title = browser.tableView(browser.table, typeSelectStringFor: nil, row: $0)
                return title == source.lastPathComponent || title == stem
            }) else { throw SmokeFailure.failed("Missing toolbar fixture: \(source.lastPathComponent)") }
            return row
        }
        let imageRow = try row(for: image), pdfRow = try row(for: pdf)
        let originalExtract = browser.onExtractText, originalBatch = browser.onBatchOCR
        defer { browser.onExtractText = originalExtract; browser.onBatchOCR = originalBatch }
        var extracted: URL?, pdfSources: [URL] = []
        browser.onExtractText = { extracted = $0 }
        browser.onBatchOCR = { pdfSources = $0 }
        browser.table.selectRowIndexes(IndexSet(integer: imageRow), byExtendingSelection: false)
        guard browser.validateMenuItem(extract), browser.validateMenuItem(searchablePDF) else {
            throw SmokeFailure.failed("Missing OCR toolbar actions for an image")
        }
        run(extract)
        run(searchablePDF)
        guard extracted?.standardizedFileURL == image.standardizedFileURL,
              pdfSources.map(\.standardizedFileURL) == [image.standardizedFileURL] else {
            throw SmokeFailure.failed("Single-file OCR toolbar action used the wrong selection")
        }
        browser.table.selectRowIndexes(IndexSet([imageRow, pdfRow]), byExtendingSelection: false)
        guard !browser.validateMenuItem(extract), browser.validateMenuItem(searchablePDF) else {
            throw SmokeFailure.failed("Incorrect OCR toolbar for a multiple selection")
        }
        run(searchablePDF)
        guard Set(pdfSources.map(\.standardizedFileURL)) == Set([image.standardizedFileURL, pdf.standardizedFileURL]) else {
            throw SmokeFailure.failed("PDF toolbar action did not receive both selected documents")
        }
        browser.navigate(.visit(originalDirectory))
        try await waitForListing(browser)
    }

    private func testOCR(root: URL, arguments: [String]) async throws {
        let folder = root.appendingPathComponent("OCRSmoke", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { ocrViewer?.close(); try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("Texto 日本語.png"), pdf = folder.appendingPathComponent("Document.pdf")
        try makeOCRFixture(image, text: "MY EXPLORER OCR 2026", pdf: false)
        try makeOCRFixture(pdf, text: "PDF ORIGINAL TEXT 2026", pdf: true)
        let imageBefore = try Data(contentsOf: image), pdfBefore = try Data(contentsOf: pdf)
        let unavailableLanguages = OCRWindowController(discoverLanguages: { [] })
        unavailableLanguages.open(image)
        try await waitForCondition("OCR has no supported languages") { !unavailableLanguages.isRunning }
        guard unavailableLanguages.statusText == L10n.text("ocr.error.options") else { throw SmokeFailure.failed("Empty OCR language list was not handled") }
        unavailableLanguages.startRecognition(nil)
        try await waitForCondition("OCR language retry remains explicit") { !unavailableLanguages.isRunning }
        unavailableLanguages.close()
        guard let browser = controller else { throw SmokeFailure.failed("Missing OCR browser") }
        try await testOCRToolbar(browser, image: image, pdf: pdf)
        let entry = FileEntry(url: image, name: image.lastPathComponent, isDirectory: false)
        let menu = browser.table.menu!
        browser.rebuildContextMenu(menu, entries: [entry])
        guard let action = menu.items.first(where: { $0.action == #selector(ExplorerWindowController.extractText) }),
              browser.validateMenuItem(action) else { throw SmokeFailure.failed("Missing OCR context action") }
        browser.extractText(action)
        guard let viewer = ocrViewer else { throw SmokeFailure.failed("OCR context did not open viewer") }
        try await waitForCondition("OCR PNG result", timeout: ocrSmokeTimeout) { !viewer.isRunning }
        guard viewer.resultText.contains("EXPLORER"), viewer.resultText.contains("2026") else {
            throw SmokeFailure.failed("Image OCR did not find fixture anchors: \(viewer.statusText)")
        }
        viewer.copyText(nil)
        guard NSPasteboard.general.string(forType: .string) == viewer.resultText else { throw SmokeFailure.failed("OCR copy changed text") }
        let output = folder.appendingPathComponent("result.txt")
        try await OCRWindowController.exportText(viewer.resultText, to: output)
        guard try String(contentsOf: output, encoding: .utf8) == viewer.resultText else { throw SmokeFailure.failed("OCR TXT export mismatch") }
        do { try await OCRWindowController.exportText("overwrite", to: output); throw SmokeFailure.failed("OCR overwrote existing TXT") }
        catch is CocoaError { }
        viewer.window?.makeFirstResponder(viewer.textView)
        viewer.textView.insertText("Reviewed: ", replacementRange: NSRange(location: 0, length: 0))
        let text = viewer.resultText
        let searchable = folder.appendingPathComponent("image-searchable.pdf")
        viewer.startPDFExport(to: searchable)
        try await waitForCondition("GUI searchable image PDF", timeout: ocrSmokeTimeout) { !viewer.isRunning }
        guard viewer.exportedPDFURL == searchable, viewer.statusText == L10n.text("ocr.pdf_saved"),
              viewer.resultText == text, let searchableDocument = PDFDocument(url: searchable),
              searchableDocument.pageCount == 1, !searchableDocument.findString("EXPLORER", withOptions: []).isEmpty,
              searchableDocument.string?.contains("Reviewed:") == false else {
            throw SmokeFailure.failed("Searchable PDF did not use original image geometry/text: \(viewer.statusText)")
        }
        let searchableBefore = try Data(contentsOf: searchable)
        viewer.startPDFExport(to: searchable)
        try await waitForCondition("GUI searchable PDF refuses overwrite") { !viewer.isRunning }
        guard viewer.statusText == L10n.text("ocr.pdf_exists"), viewer.exportedPDFURL == nil,
              try Data(contentsOf: searchable) == searchableBefore else { throw SmokeFailure.failed("Searchable PDF overwrote destination") }
        let cancelledPDF = folder.appendingPathComponent("cancelled.pdf")
        viewer.startPDFExport(to: cancelledPDF); viewer.cancelRecognition(nil)
        try await waitForCondition("GUI searchable PDF cancellation") { !viewer.isRunning }
        guard !FileManager.default.fileExists(atPath: cancelledPDF.path), viewer.resultText == text,
              viewer.statusText == L10n.text("cloud.error.cancelled") else { throw SmokeFailure.failed("Cancelled PDF published output or lost edited text") }
        for language in AppLanguage.allCases where language != .system {
            changeLanguage(language)
            guard viewer.resultText == text, viewer.window?.title.contains(L10n.text("ocr.title")) == true,
                  !viewer.languagePicker.itemTitles.contains("ocr.automatic") else { throw SmokeFailure.failed("OCR localization lost result") }
        }
        changeLanguage(.portuguese)
        viewer.open(image); viewer.cancelRecognition(nil)
        try await Task.sleep(for: .milliseconds(150))
        guard !viewer.isRunning, viewer.resultText.isEmpty, viewer.textView.undoManager?.canUndo != true else { throw SmokeFailure.failed("Cancelled OCR published a result or retained prior Undo") }
        viewer.open(image); viewer.open(pdf)
        try await waitForCondition("OCR PDF supersedes image") { !viewer.isRunning }
        guard viewer.resultText.contains("PDF ORIGINAL TEXT"), !viewer.resultText.contains("EXPLORER") else { throw SmokeFailure.failed("OCR stale image replaced PDF") }
        let textPDF = folder.appendingPathComponent("text-searchable.pdf")
        viewer.startPDFExport(to: textPDF)
        try await waitForCondition("GUI PDF with existing text") { !viewer.isRunning }
        guard viewer.exportedPDFURL == textPDF, let textDocument = PDFDocument(url: textPDF),
              textDocument.findString("PDF ORIGINAL TEXT", withOptions: []).count == 1 else { throw SmokeFailure.failed("PDF text was lost or duplicated") }
        if let index = arguments.firstIndex(of: "--preview"), arguments.indices.contains(index + 1), let content = viewer.window?.contentView {
            content.layoutSubtreeIfNeeded(); content.displayIfNeeded()
            if let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                content.cacheDisplay(in: content.bounds, to: bitmap)
                let path = URL(fileURLWithPath: arguments[index + 1]).deletingPathExtension().path + "-ocr.png"
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
        }
        let preview = PreviewPaneController(); var previewRequested = false
        preview.onExtractText = { previewRequested = $0 == pdf }
        preview.update(entries: [FileEntry(url: pdf, name: pdf.lastPathComponent, isDirectory: false)])
        guard let button = descendants(of: preview.view).first(where: { $0.accessibilityIdentifier() == "explorer.preview.ocr" }) as? NSButton,
              button.isEnabled else { throw SmokeFailure.failed("Missing OCR preview action") }
        button.performClick(nil); preview.closePreview()
        guard previewRequested else { throw SmokeFailure.failed("Preview OCR did not use selected PDF") }
        let media = MediaViewerWindowController(); var mediaRequested = false
        media.onExtractText = { mediaRequested = $0 == image }
        media.open(entries: [entry], selectedURL: image)
        try await waitForCondition("OCR image viewer action") { media.imageLoaded }
        guard let mediaContent = media.window?.contentView,
              let mediaOCR = descendants(of: mediaContent).first(where: { $0.accessibilityIdentifier() == "explorer.media.ocr" }) as? NSButton,
              mediaOCR.isEnabled else { throw SmokeFailure.failed("Missing OCR image viewer action") }
        mediaOCR.performClick(nil); media.close()
        guard mediaRequested else { throw SmokeFailure.failed("Image viewer OCR used wrong file") }
        viewer.window?.makeKeyAndOrderFront(nil)
        guard let content = viewer.window?.contentView,
              let save = descendants(of: content).first(where: { $0.accessibilityIdentifier() == "explorer.ocr.save" }) as? NSButton else { throw SmokeFailure.failed("Missing OCR save button") }
        save.performClick(nil)
        try await waitForCondition("OCR save panel") { viewer.window?.attachedSheet != nil }
        viewer.open(image)
        try await waitForCondition("OCR save panel cancelled by new document") { viewer.window?.attachedSheet == nil }
        try await waitForCondition("OCR ready for searchable PDF save panel", timeout: ocrSmokeTimeout) { !viewer.isRunning }
        guard let pdfSave = descendants(of: content).first(where: { $0.accessibilityIdentifier() == "explorer.ocr.pdf" }) as? NSButton,
              pdfSave.isEnabled, pdfSave.title == L10n.text("ocr.pdf_save") else { throw SmokeFailure.failed("Missing searchable PDF button") }
        pdfSave.performClick(nil)
        try await waitForCondition("Searchable PDF save panel") { viewer.window?.attachedSheet != nil }
        viewer.open(pdf)
        try await waitForCondition("Searchable PDF panel invalidated by new source") { viewer.window?.attachedSheet == nil }
        try await waitForCondition("OCR ready for close during PDF export", timeout: ocrSmokeTimeout) { !viewer.isRunning }
        let closedPDF = folder.appendingPathComponent("closed.pdf")
        viewer.startPDFExport(to: closedPDF)
        let started = ContinuousClock.now
        viewer.close()
        guard started.duration(to: .now) < .milliseconds(250) else { throw SmokeFailure.failed("Closing OCR blocked interface") }
        try await Task.sleep(for: .milliseconds(150))
        guard viewer.window?.isVisible == false, !viewer.isRunning, controller?.window?.isVisible == true,
              !FileManager.default.fileExists(atPath: closedPDF.path),
              try Data(contentsOf: image) == imageBefore, try Data(contentsOf: pdf) == pdfBefore else {
            throw SmokeFailure.failed("OCR close/original preservation failed")
        }
        for denied in [FileEntry(url: root, name: "folder", isDirectory: true),
                       FileEntry(url: RemoteLocation.url(connectionID: UUID(), key: "image.png"), name: "remote.png", isDirectory: false),
                       FileEntry(url: image, name: "alias.png", isDirectory: false, isAlias: true)] {
            guard !ExplorerWindowController.canExtractText([denied]) else { throw SmokeFailure.failed("OCR allowed unsupported entry") }
        }
    }

    private func testOCRBatch(root: URL, arguments: [String]) async throws {
        let folder = root.appendingPathComponent("BatchOCRSmoke", isDirectory: true)
        let destination = folder.appendingPathComponent("Results", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { ocrBatchViewer?.close(); try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("Photo.png"), pdf = folder.appendingPathComponent("Photo.pdf"), broken = folder.appendingPathComponent("Broken.pdf")
        try makeOCRFixture(image, text: "BATCH IMAGE 2048", pdf: false)
        try makeOCRFixture(pdf, text: "BATCH PDF 2048", pdf: true)
        try Data("invalid PDF fixture".utf8).write(to: broken)
        let urls = [image, pdf, broken], before = try [image, pdf, broken].map { try Data(contentsOf: $0) }
        let existing = destination.appendingPathComponent("Photo-OCR.pdf")
        try Data("existing output must survive".utf8).write(to: existing)
        guard let browser = controller else { throw SmokeFailure.failed("Missing batch browser") }
        let entries = urls.map { FileEntry(url: $0, name: $0.lastPathComponent, isDirectory: false) }
        let menu = browser.table.menu!
        browser.rebuildContextMenu(menu, entries: entries)
        guard let action = menu.items.first(where: { $0.action == #selector(ExplorerWindowController.batchOCR) }), browser.validateMenuItem(action),
              !ExplorerWindowController.canExtractText(entries), !ExplorerWindowController.canBatchOCR(Array(repeating: entries[0], count: 51)) else {
            throw SmokeFailure.failed("Batch selection eligibility/menu incorrect")
        }
        browser.batchOCR(action)
        guard let batch = ocrBatchViewer else { throw SmokeFailure.failed("Batch context action did not open window") }
        try await waitForCondition("Batch language discovery") { batch.languagePicker.numberOfItems > 1 }
        batch.setDestination(destination); batch.startBatch(nil)
        try await waitForCondition("Batch mixed results") { !batch.isRunning }
        guard let report = batch.report, report.items.count == 3,
              report.items.map(\.state) == [.succeeded, .succeeded, .failed],
              report.items[0].destinationURL?.lastPathComponent == "Photo-OCR (2).pdf",
              report.items[1].destinationURL?.lastPathComponent == "Photo-OCR (3).pdf" else {
            throw SmokeFailure.failed("Batch did not retain partial results or unique names: \(batch.statusText)")
        }
        for (index, text) in [(0, "BATCH IMAGE"), (1, "BATCH PDF")] {
            guard let url = report.items[index].destinationURL, let document = PDFDocument(url: url),
                  !document.findString(text, withOptions: []).isEmpty else { throw SmokeFailure.failed("Batch output is not searchable") }
        }
        guard try Data(contentsOf: existing) == Data("existing output must survive".utf8), try urls.map({ try Data(contentsOf: $0) }) == before else {
            throw SmokeFailure.failed("Batch changed originals/existing destination")
        }
        for language in AppLanguage.allCases where language != .system {
            changeLanguage(language)
            guard batch.report == report, batch.window?.title == L10n.text("ocr.batch.title"), batch.table.numberOfRows == 3 else {
                throw SmokeFailure.failed("Batch language rebuild lost report")
            }
        }
        changeLanguage(.german); ExplorerStyle.preferences.setFontSize(24, for: .bars)
        if let content = batch.window?.contentView {
            content.layoutSubtreeIfNeeded()
            for view in descendants(of: content) where view.accessibilityIdentifier().hasPrefix("explorer.ocr.batch.") == true && view is NSButton {
                let rect = view.convert(view.bounds, to: content)
                guard content.bounds.insetBy(dx: -1, dy: -1).contains(rect) else { throw SmokeFailure.failed("Large-font German batch controls clipped") }
            }
        }
        ExplorerStyle.preferences.resetFonts(); changeLanguage(.portuguese)
        if let index = arguments.firstIndex(of: "--preview"), arguments.indices.contains(index + 1), let content = batch.window?.contentView {
            content.layoutSubtreeIfNeeded(); content.displayIfNeeded()
            if let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                content.cacheDisplay(in: content.bounds, to: bitmap)
                let file = URL(fileURLWithPath: arguments[index + 1]).deletingPathExtension().path + "-ocr-batch.png"
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))
            }
        }
        let cancelled = folder.appendingPathComponent("Cancelled", isDirectory: true)
        try FileManager.default.createDirectory(at: cancelled, withIntermediateDirectories: false)
        batch.setDestination(cancelled); batch.startBatch(nil); batch.cancelBatch(nil)
        try await waitForCondition("Batch immediate cancellation") { !batch.isRunning }
        guard batch.report?.items.allSatisfy({ $0.state == .notStarted || $0.state == .cancelled }) == true,
              try FileManager.default.contentsOfDirectory(atPath: cancelled.path).isEmpty else { throw SmokeFailure.failed("Cancelled batch wrote output") }
        batch.startBatch(nil); batch.open([pdf]) // Running selection must remain stable.
        guard batch.table.numberOfRows == 3 else { throw SmokeFailure.failed("New selection replaced active batch") }
        let start = ContinuousClock.now; batch.close()
        guard start.duration(to: .now) < .milliseconds(250) else { throw SmokeFailure.failed("Batch close blocked UI") }
        try await Task.sleep(for: .milliseconds(150))
        guard try FileManager.default.contentsOfDirectory(atPath: cancelled.path).isEmpty else { throw SmokeFailure.failed("Closed pre-start batch published output") }
        batch.open(urls)
        try await waitForCondition("Batch rediscovery") { batch.languagePicker.numberOfItems > 1 }
        guard let content = batch.window?.contentView,
              let choose = descendants(of: content).first(where: { $0.accessibilityIdentifier() == "explorer.ocr.batch.choose" }) as? NSButton else {
            throw SmokeFailure.failed("Missing batch destination chooser")
        }
        choose.performClick(nil)
        try await waitForCondition("Batch output folder chooser") { batch.window?.attachedSheet != nil }
        batch.close()
        try await waitForCondition("Batch chooser closes with window") { batch.window?.attachedSheet == nil }
        for denied in [FileEntry(url: folder, name: "folder", isDirectory: true), FileEntry(url: image, name: "alias", isDirectory: false, isAlias: true)] {
            guard !ExplorerWindowController.canBatchOCR([entries[0], denied]) else { throw SmokeFailure.failed("Batch allowed invalid mixed selection") }
        }
    }

    private func testAutomation(root: URL) async throws {
        let area = root.appendingPathComponent("AutomationSmoke", isDirectory: true)
        try FileManager.default.createDirectory(at: area, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: area) }
        let socket = area.appendingPathComponent("broker.sock")
        try await AppAutomation.shared.start(directory: area, socketURL: socket)
        guard let service = AppAutomation.shared.service else { throw SmokeFailure.failed("Missing automation service") }
        let token = "fixture-only-automation-token"
        let canonical = area.resolvingSymlinksInPath()
        let grant = AutomationGrant(name: "Fixture client", token: token, expires: Date().addingTimeInterval(60), operations: ["read", "copy", "preferences"], localRoots: [canonical.path], cloudScopes: [], recursive: true)
        try await service.grant(grant); try await service.setEnabled(true)
        for language: AppLanguage in [.english, .german, .japanese, .portuguese] {
            changeLanguage(language)
            // Options lives in the application's own menu, the first of the bar.
            guard let menu = NSApp.mainMenu?.items.first?.submenu,
                  menu.item(withTitle: L10n.text("automation.title")) == nil,
                  let options = menu.item(withTitle: L10n.text("options.title")), let action = options.action,
                  NSApp.sendAction(action, to: options.target, from: options),
                  let optionsContent = optionsSettings?.window?.contentView,
                  let tabs = descendants(of: optionsContent).compactMap({ $0 as? NSTabView }).first,
                  let integrations = tabs.tabViewItems.first(where: { $0.label == L10n.text("options.integrations") }) else {
                throw SmokeFailure.failed("Missing Options → Integrations path")
            }
            tabs.selectTabViewItem(integrations)
            guard let page = integrations.view,
                  let connect = descendants(of: page).first(where: { $0.accessibilityIdentifier() == "options.connectAssistant" }) as? NSButton,
                  connect.isEnabled, !connect.isHiddenOrHasHiddenAncestor, connect.title == L10n.text("automation.title") else {
                throw SmokeFailure.failed("Missing connect assistant action in the selected tab")
            }
            connect.performClick(nil)
            guard let window = automationSettings?.window, let content = window.contentView,
                  window.title == L10n.text("automation.title"),
                  let create = descendants(of: content).first(where: { $0.accessibilityIdentifier() == "automation.create" }) as? NSButton,
                  create.title == L10n.text("automation.create"),
                  let ocrPermission = descendants(of: content).first(where: { $0.accessibilityIdentifier() == "automation.permission.files.ocr" }) as? NSButton,
                  ocrPermission.state == .off, ocrPermission.title == L10n.text("automation.ocr"),
                  let pdfPermission = descendants(of: content).first(where: { $0.accessibilityIdentifier() == "automation.permission.files.ocr.pdf" }) as? NSButton,
                  pdfPermission.state == .off, pdfPermission.title == L10n.text("automation.ocr_pdf") else { throw SmokeFailure.failed("Missing translated automation controls or OCR granted by default") }
            content.layoutSubtreeIfNeeded()
            if language == .portuguese {
                guard let name = descendants(of: content).first(where: { $0.accessibilityIdentifier() == "automation.client" }) as? NSTextField else { throw SmokeFailure.failed("Missing client field") }
                name.stringValue = "GUI fixture"
                create.performClick(nil)
                for _ in 0..<100 {
                    if await service.grants().count == 2 { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                guard await service.grants().count == 2,
                      FileManager.default.fileExists(atPath: area.appendingPathComponent("clients").path) else { throw SmokeFailure.failed("GUI grant was not created in isolated storage") }
                if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--preview"), ProcessInfo.processInfo.arguments.indices.contains(index + 1) {
                    let file = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[index + 1]).deletingPathExtension().path + "-automation.png"
                    content.layoutSubtreeIfNeeded(); content.displayIfNeeded()
                    if let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                        content.cacheDisplay(in: content.bounds, to: bitmap)
                        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))
                    }
                }
            }
        }
        automationSettings?.close(); automationSettings = nil
        optionsSettings?.close()
        let config = area.appendingPathComponent("client.json"), tokenFile = area.appendingPathComponent("token")
        try Data(token.utf8).write(to: tokenFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenFile.path)
        let data = try JSONSerialization.data(withJSONObject: ["socketPath": socket.path, "clientID": grant.id.uuidString, "tokenFile": tokenFile.path])
        try data.write(to: config)
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/myexplorer-cli")
        func call(_ method: String, _ arguments: JSONValue) async throws -> AutomationResponse {
            let input = try JSONEncoder().encode(arguments)
            let output = try await Self.helper(helper, arguments: ["--config", config.path, "call", method], input: input)
            return try JSONDecoder().decode(AutomationResponse.self, from: output)
        }
        let listed = try await call("locations.list", .object(["url": .string(canonical.absoluteString)]))
        guard listed.ok else { throw SmokeFailure.failed("Signed CLI did not reach broker: \(listed.error ?? "unknown")") }
        let outside = try await call("locations.list", .object(["url": .string(root.deletingLastPathComponent().absoluteString)]))
        guard !outside.ok, outside.error == "forbidden" else { throw SmokeFailure.failed("Automation escaped authorized root") }
        let source = canonical.appendingPathComponent("source.txt"), destination = canonical.appendingPathComponent("Output")
        try Data("automation bytes".utf8).write(to: source)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let plan = try await call("transfers.plan", .object(["sources": .array([.string(source.absoluteString)]), "destination": .string(destination.absoluteString)]))
        guard plan.ok, let planID = plan.result?["planID"]?.stringValue else { throw SmokeFailure.failed("CLI plan failed") }
        let started = try await call("transfers.start", .object(["planID": .string(planID), "idempotencyKey": .string("smoke-copy")]))
        guard started.ok, let jobID = started.result?["id"]?.stringValue else { throw SmokeFailure.failed("CLI copy did not start") }
        var succeeded = false
        for _ in 0..<100 {
            let response = try await call("transfers.status", .object(["jobID": .string(jobID)]))
            if response.result?["state"]?.stringValue == "succeeded" { succeeded = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard succeeded, try Data(contentsOf: destination.appendingPathComponent("source.txt")) == Data("automation bytes".utf8) else { throw SmokeFailure.failed("Broker copy failed") }
        let ocrPDF = canonical.appendingPathComponent("OCR.pdf")
        try makeOCRFixture(ocrPDF, text: "AUTOMATION OCR FIXTURE", pdf: true)
        let oldGrantOCR = try await call("files.ocr", .object(["url": .string(ocrPDF.absoluteString)]))
        guard !oldGrantOCR.ok else { throw SmokeFailure.failed("Legacy read grant allowed OCR payload access") }
        let ocrGrant = AutomationGrant(id: grant.id, name: grant.name, token: token, expires: Date().addingTimeInterval(60),
            operations: ["read", "copy", "preferences", "files.ocr"], localRoots: [canonical.path], cloudScopes: [], recursive: true)
        try await service.grant(ocrGrant)
        let searchablePDF = canonical.appendingPathComponent("CLI-searchable.pdf")
        let pdfArguments: JSONValue = .object(["url": .string(ocrPDF.absoluteString), "destination": .string(searchablePDF.absoluteString)])
        let legacyPDF = try await call("files.ocr.pdf", pdfArguments)
        guard !legacyPDF.ok, !FileManager.default.fileExists(atPath: searchablePDF.path) else { throw SmokeFailure.failed("Text-only OCR grant allowed PDF write") }
        let pdfGrant = AutomationGrant(id: grant.id, name: grant.name, token: token, expires: Date().addingTimeInterval(60),
            operations: ["read", "copy", "preferences", "files.ocr", "files.ocr.pdf"], localRoots: [canonical.path], cloudScopes: [], recursive: true)
        try await service.grant(pdfGrant)
        let languageResponse = try await call("ocr.languages", .object([:]))
        guard languageResponse.ok else { throw SmokeFailure.failed("CLI OCR language discovery failed") }
        let cliOCR = try await Self.helper(helper, arguments: ["--config", config.path, "ocr", ocrPDF.path, "--language", "en", "--pages", "1:1"], input: Data())
        let ocrStarted = try JSONDecoder().decode(AutomationResponse.self, from: cliOCR)
        guard ocrStarted.ok, let ocrJob = ocrStarted.result?["id"]?.stringValue else { throw SmokeFailure.failed("CLI OCR did not start") }
        var ocrSucceeded = false
        for _ in 0..<150 {
            let response = try await call("ocr.status", .object(["jobID": .string(ocrJob)]))
            if response.result?["state"]?.stringValue == "succeeded" {
                let result = response.result?["result"]
                let encoded = try JSONEncoder().encode(result)
                guard String(data: encoded, encoding: .utf8)?.contains("AUTOMATION OCR FIXTURE") == true else { throw SmokeFailure.failed("CLI OCR text mismatch") }
                ocrSucceeded = true; break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard ocrSucceeded else { throw SmokeFailure.failed("CLI OCR job did not finish") }
        let outsideOCR = try await call("files.ocr", .object(["url": .string(root.appendingPathComponent("Example.pdf").absoluteString)]))
        guard !outsideOCR.ok else { throw SmokeFailure.failed("OCR escaped authorized root") }
        let cliPDF = try await Self.helper(helper, arguments: ["--config", config.path, "ocr", "pdf", ocrPDF.path, "--output", searchablePDF.path, "--language", "en"], input: Data())
        let pdfStarted = try JSONDecoder().decode(AutomationResponse.self, from: cliPDF)
        guard pdfStarted.ok, let pdfJob = pdfStarted.result?["id"]?.stringValue else { throw SmokeFailure.failed("CLI searchable PDF did not start") }
        var pdfSucceeded = false
        for _ in 0..<150 {
            let response = try await call("ocr.status", .object(["jobID": .string(pdfJob)]))
            if response.result?["state"]?.stringValue == "succeeded" { pdfSucceeded = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard pdfSucceeded, let cliDocument = PDFDocument(url: searchablePDF),
              cliDocument.findString("AUTOMATION OCR FIXTURE", withOptions: []).count == 1 else { throw SmokeFailure.failed("CLI searchable PDF failed") }
        let outsidePDF = try await call("files.ocr.pdf", .object(["url": .string(ocrPDF.absoluteString), "destination": .string(root.appendingPathComponent("outside-ocr.pdf").absoluteString)]))
        guard !outsidePDF.ok else { throw SmokeFailure.failed("PDF export escaped destination scope") }
        let batchImage = canonical.appendingPathComponent("Batch.png")
        try makeOCRFixture(batchImage, text: "BATCH AUTOMATION 2048", pdf: false)
        let batchDirectory = canonical.appendingPathComponent("CLIBatch", isDirectory: true)
        try FileManager.default.createDirectory(at: batchDirectory, withIntermediateDirectories: false)
        let cliBatch = try await Self.helper(helper, arguments: ["--config", config.path, "ocr", "batch", ocrPDF.path, batchImage.path,
            "--output-directory", batchDirectory.path, "--language", "en"], input: Data())
        let batchStarted = try JSONDecoder().decode(AutomationResponse.self, from: cliBatch)
        guard batchStarted.ok, let batchJob = batchStarted.result?["id"]?.stringValue else { throw SmokeFailure.failed("CLI OCR batch did not start") }
        var batchFinished = false
        for _ in 0..<150 {
            let response = try await call("ocr.status", .object(["jobID": .string(batchJob)]))
            if response.result?["state"]?.stringValue == "succeeded" {
                guard response.result?["result"]?["items"]?.arrayValue?.count == 2 else { throw SmokeFailure.failed("CLI batch missing per-file results") }
                batchFinished = true; break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard batchFinished, let batchDocument = PDFDocument(url: batchDirectory.appendingPathComponent("Batch-OCR.pdf")),
              !batchDocument.findString("BATCH AUTOMATION", withOptions: []).isEmpty else { throw SmokeFailure.failed("CLI batch PDF is not searchable") }
        let mcpPDF = canonical.appendingPathComponent("MCP-searchable.pdf")
        let messages: [[String: Any]] = [
            ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "Smoke", "version": "1"]]],
            ["jsonrpc": "2.0", "method": "notifications/initialized"],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list"],
            ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "capabilities_get", "arguments": [:]]],
            ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "ocr_status", "arguments": ["jobID": ocrJob]]],
            ["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "files_ocr_pdf", "arguments": ["url": ocrPDF.absoluteString, "destination": mcpPDF.absoluteString]]]
        ]
        var input = Data()
        for message in messages { input.append(try JSONSerialization.data(withJSONObject: message)); input.append(10) }
        let output = try await Self.helper(helper, arguments: ["mcp", "--config", config.path], input: input)
        let responses = try output.split(separator: 10).map { try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
        guard responses.count == 5, responses.allSatisfy({ $0?["error"] == nil }), String(data: output, encoding: .utf8)?.contains(token) == false,
              String(data: output, encoding: .utf8)?.contains("files_ocr_pdf") == true,
              String(data: output, encoding: .utf8)?.contains("AUTOMATION OCR FIXTURE") == true else {
            throw SmokeFailure.failed("MCP handshake/tools call failed or leaked credentials")
        }
        try await waitForCondition("MCP searchable PDF publication") { FileManager.default.fileExists(atPath: mcpPDF.path) }
        guard let mcpDocument = PDFDocument(url: mcpPDF), mcpDocument.findString("AUTOMATION OCR FIXTURE", withOptions: []).count == 1 else {
            throw SmokeFailure.failed("MCP searchable PDF text mismatch")
        }
        let mcpBatchDirectory = canonical.appendingPathComponent("MCPBatch", isDirectory: true)
        try FileManager.default.createDirectory(at: mcpBatchDirectory, withIntermediateDirectories: false)
        let batchMessages: [[String: Any]] = [
            ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "BatchSmoke", "version": "1"]]],
            ["jsonrpc": "2.0", "method": "notifications/initialized"],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "files_ocr_pdf_batch", "arguments": ["urls": [ocrPDF.absoluteString, batchImage.absoluteString], "destination": mcpBatchDirectory.absoluteString]]]
        ]
        var batchInput = Data()
        for message in batchMessages { batchInput.append(try JSONSerialization.data(withJSONObject: message)); batchInput.append(10) }
        let batchOutput = try await Self.helper(helper, arguments: ["mcp", "--config", config.path], input: batchInput)
        let batchResponses = try batchOutput.split(separator: 10).map { try JSONDecoder().decode(JSONValue.self, from: Data($0)) }
        guard batchResponses.count == 2, let mcpBatchJob = batchResponses.last?["result"]?["structuredContent"]?["result"]?["id"]?.stringValue else {
            throw SmokeFailure.failed("MCP batch did not return job metadata")
        }
        var mcpBatchFinished = false
        for _ in 0..<150 {
            let response = try await call("ocr.status", .object(["jobID": .string(mcpBatchJob)]))
            if response.result?["state"]?.stringValue == "succeeded" { mcpBatchFinished = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard mcpBatchFinished, let mcpBatchDocument = PDFDocument(url: mcpBatchDirectory.appendingPathComponent("Batch-OCR.pdf")),
              !mcpBatchDocument.findString("BATCH AUTOMATION", withOptions: []).isEmpty else { throw SmokeFailure.failed("MCP batch output missing") }
        try await service.revoke(grant.id)
        let denied = try await call("locations.list", .object(["url": .string(canonical.absoluteString)]))
        guard !denied.ok else { throw SmokeFailure.failed("Revoked client retained access") }
        let deniedOCR = try await call("ocr.status", .object(["jobID": .string(ocrJob)]))
        guard !deniedOCR.ok else { throw SmokeFailure.failed("Revoked client retained OCR output") }
        await AppAutomation.shared.shutdown()
    }
    nonisolated private static func helper(_ executable: URL, arguments: [String], input: Data) async throws -> Data {
        try await Task.detached {
            let process = Process(), incoming = Pipe(), outgoing = Pipe(), errors = Pipe()
            process.executableURL = executable; process.arguments = arguments
            process.standardInput = incoming; process.standardOutput = outgoing; process.standardError = errors
            try process.run()
            try incoming.fileHandleForWriting.write(contentsOf: input); try incoming.fileHandleForWriting.close()
            let result = outgoing.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return result
        }.value
    }

    private func testS3Drag(_ browser: ExplorerWindowController) async throws {
        let transport = SmokeS3DragTransport()
        let accounts = CloudAccounts.shared
        accounts.clientFactory = { try CloudStorageClient(connection: $0, credentials: $1, transport: transport) }
        let settings = CloudConnection(name: "S3 drag", provider: .s3, bucket: "smoke-bucket", region: "us-east-1")
        let id = try await accounts.save(settings, credentials: .init(accessKeyID: "TEST", secretAccessKey: "fixture"))
        let root = RemoteLocation.url(connectionID: id)
        browser.navigate(.visit(root))
        try await waitForListing(browser)
        let folder = RemoteLocation.url(connectionID: id, key: "Sub Pasta/")
        let file = RemoteLocation.url(connectionID: id, key: "clip.mov")
        let rows = 0..<browser.numberOfRows(in: browser.table)
        func displayName(_ row: Int) -> String? {
            browser.tableView(browser.table, typeSelectStringFor: nil, row: row)
        }
        guard let source = rows.first(where: { displayName($0)?.hasPrefix("clip") == true }),
              let target = rows.first(where: { displayName($0) == "Sub Pasta" }),
              let writer = browser.tableView(browser.table, pasteboardWriterForRow: source) else {
            throw SmokeFailure.failed("Missing S3 drag source or folder")
        }
        let board = NSPasteboard(name: .init("MyExplorer.S3DragSmoke.\(UUID())"))
        defer { board.releaseGlobally() }
        guard board.writeObjects([writer]) else { throw SmokeFailure.failed("Missing S3 pasteboard payload") }
        // Dragged to another app (the Finder): the row is also a file promise, and the file is
        // written whole where the other app says, under the name it chose.
        guard let promise = writer as? RemoteFilePromise, promise.fileType == UTType.quickTimeMovie.identifier,
              RemoteDragPromises.shared.filePromiseProvider(promise, fileNameForType: promise.fileType) == "clip.mov",
              board.pasteboardItems?.first?.types.contains(where: { $0.rawValue.contains("promise") || $0.rawValue.contains("Promise") }) == true,
              FileClipboard.readURLs(from: board) == [file] else {
            throw SmokeFailure.failed("S3 row is not a file promise that keeps its reference: \(board.pasteboardItems?.first?.types ?? [])")
        }
        let dropped = FileManager.default.temporaryDirectory.appendingPathComponent("MyExplorer-PromiseSmoke-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dropped, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dropped) }
        let answered = PromiseSmokeAnswer()
        RemoteDragPromises.shared.filePromiseProvider(promise, writePromiseTo: dropped.appendingPathComponent("clip 2.mov")) { answered.set($0) }
        try await waitForCondition("promised S3 file written") { answered.done && !FileCommands.shared.isBusy }
        guard answered.error == nil, try FileManager.default.contentsOfDirectory(atPath: dropped.path) == ["clip 2.mov"],
              try Data(contentsOf: dropped.appendingPathComponent("clip 2.mov")) == Data("example".utf8) else {
            throw SmokeFailure.failed("Promised S3 file missing or wrong: \(String(describing: answered.error))")
        }
        let info = SmokeDraggingInfo(pasteboard: board, window: browser.window, source: browser.table)
        let external = SmokeDraggingInfo(pasteboard: board, window: browser.window)
        guard browser.tableView(browser.table, validateDrop: external, proposedRow: target, proposedDropOperation: .on).isEmpty else {
            throw SmokeFailure.failed("External S3 move accepted")
        }
        guard browser.tableView(browser.table, validateDrop: info, proposedRow: source, proposedDropOperation: .on).isEmpty else {
            throw SmokeFailure.failed("Same-directory S3 move accepted")
        }
        guard browser.tableView(browser.table, validateDrop: info, proposedRow: target, proposedDropOperation: .on) == .move else {
            throw SmokeFailure.failed("Folder did not accept an internal S3 move")
        }
        guard browser.tableView(browser.table, acceptDrop: info, row: target, dropOperation: .on) else {
            throw SmokeFailure.failed("S3 folder did not start move")
        }
        try await waitForCondition("source removed from bucket root") {
            !FileCommands.shared.isBusy && browser.session.entries.contains { $0.url == folder } &&
                !browser.session.entries.contains { $0.url == file }
        }
        browser.navigate(.visit(folder))
        try await waitForListing(browser)
        let destination = RemoteLocation.url(connectionID: id, key: "Sub Pasta/clip.mov")
        guard browser.session.entries.contains(where: { $0.url == destination }), await transport.didMoveFile else {
            throw SmokeFailure.failed("S3 destination missing or incorrect contents")
        }
        ExplorerStyle.browserPreferences.confirmDeletion = false
        browser.window?.makeKeyAndOrderFront(nil)
        browser.window?.makeFirstResponder(browser.table)
        browser.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        try sendKey("", code: 117, flags: [], to: browser)
        try await waitForCondition("Delete removed S3 file and recorded undo") {
            !FileCommands.shared.isBusy && FileCommands.shared.undoKind == .trash && browser.session.entries.isEmpty
        }
        browser.window?.makeKeyAndOrderFront(nil)
        browser.window?.makeFirstResponder(browser.table)
        try sendKey("z", code: 6, flags: .control, to: browser)
        try await waitForCondition("Ctrl+Z restored S3 file") {
            !FileCommands.shared.isBusy && browser.session.entries.contains { $0.url == destination }
        }
        guard await transport.didMoveFile, FileCommands.shared.undoKind == nil else {
            throw SmokeFailure.failed("Ctrl+Z did not restore original contents")
        }

        let commands = FileCommands.shared
        let previousBoard = commands.pasteboard
        let clipboard = NSPasteboard(name: .init("MyExplorer.S3CutSmoke.\(UUID())"))
        commands.pasteboard = clipboard
        defer { commands.pasteboard = previousBoard; clipboard.releaseGlobally() }
        guard let menu = browser.table.menu,
              let selected = browser.session.entries.first(where: { $0.url == destination }) else {
            throw SmokeFailure.failed("Missing S3 context menu or source")
        }
        func performMenu(_ key: String, for entries: [FileEntry]) throws {
            browser.rebuildContextMenu(menu, entries: entries)
            guard let item = menu.item(withTitle: L10n.text(key)), let action = item.action,
                  browser.validateMenuItem(item), NSApp.sendAction(action, to: item.target, from: item) else {
                throw SmokeFailure.failed("Disabled or unhandled S3 context action: \(key)")
            }
        }
        try performMenu("command.cut_files", for: [selected])
        try await waitForCondition("cut S3 file available to paste in bucket root") { commands.canPaste(into: root) }
        guard !commands.canPaste(into: folder), !commands.canPaste(into: RemoteLocation.url(connectionID: UUID())),
              await transport.didMoveFile else { throw SmokeFailure.failed("Invalid S3 cut destination or premature mutation") }
        browser.navigate(.visit(root))
        try await waitForListing(browser)
        browser.window?.makeKeyAndOrderFront(nil)
        browser.window?.makeFirstResponder(browser.table)
        try sendKey("v", code: 9, flags: .command, to: browser)
        try await waitForCondition("Command+V moved S3 file to bucket root") {
            !commands.isBusy && commands.pasteURLs.isEmpty && browser.session.entries.contains { $0.url == file }
        }
        guard let fileRow = (0..<browser.table.numberOfRows).first(where: { displayName($0)?.hasPrefix("clip") == true }),
              let folderEntry = browser.session.entries.first(where: { $0.url == folder }) else {
            throw SmokeFailure.failed("Missing S3 file or destination folder")
        }
        browser.window?.makeKeyAndOrderFront(nil)
        browser.window?.makeFirstResponder(browser.table)
        browser.table.selectRowIndexes(IndexSet(integer: fileRow), byExtendingSelection: false)
        try sendKey("x", code: 7, flags: .control, to: browser)
        try await waitForCondition("Ctrl+X prepared S3 file") { commands.canPaste(into: folder) }
        try performMenu("command.paste_files", for: [folderEntry])
        try await waitForCondition("context paste moved S3 file into selected folder") {
            !commands.isBusy && commands.pasteURLs.isEmpty && !browser.session.entries.contains { $0.url == file }
        }
        guard await transport.didMoveFile else { throw SmokeFailure.failed("Unexpected S3 contents after cut and paste") }
        try await testCloudFavorites(browser, id: id, folder: folder)
    }

    /// Cloud folders in the tree's menu and as favorites: the connection's menu opens, keeps as a
    /// favorite and disconnects; a cloud folder of the list can be a favorite; the favorite shows
    /// in the group under the connection's name and opens.
    private func testCloudFavorites(_ browser: ExplorerWindowController, id: UUID, folder: URL) async throws {
        let shortcuts = ExplorerStyle.folderShortcuts
        let root = RemoteLocation.url(connectionID: id)
        defer { shortcuts.removeFavorite(root); shortcuts.removeFavorite(folder) }
        browser.tree.refresh()
        try await waitForCondition("connection in the tree") { browser.tree.cloudConnectionsForSmoke.contains { $0.url.explorerIdentity == root.explorerIdentity } }
        guard let node = browser.tree.cloudConnectionsForSmoke.first(where: { $0.url.explorerIdentity == root.explorerIdentity }),
              let menu = browser.tree.contextMenuForSmoke(node) else { throw SmokeFailure.failed("No menu for the connection") }
        let titles = menu.items.filter { !$0.isSeparatorItem }.map(\.title)
        guard titles == [L10n.text("command.new"), L10n.text("command.open"), L10n.text("favorites.add"), L10n.text("command.copy_path"), L10n.text("volume.disconnect")] else {
            throw SmokeFailure.failed("Connection menu: \(titles)")
        }
        // Copy Path gives the connection's address, as for a folder.
        guard let copy = menu.item(withTitle: L10n.text("command.copy_path")) else { throw SmokeFailure.failed("Missing Copy Path") }
        _ = (copy.target as? NSObject)?.perform(copy.action, with: copy)
        guard NSPasteboard.general.string(forType: .string) == CloudAccounts.shared.address(for: root) else {
            throw SmokeFailure.failed("Copy Path gave \(NSPasteboard.general.string(forType: .string) ?? "nothing")")
        }
        guard let add = menu.item(withTitle: L10n.text("favorites.add")) else { throw SmokeFailure.failed("Missing Add to favorites") }
        _ = (add.target as? NSObject)?.perform(add.action, with: add)
        guard shortcuts.isFavorite(root) else { throw SmokeFailure.failed("The connection did not become a favorite") }
        // A folder inside the bucket, from the list's menu.
        browser.navigate(.visit(root)); try await waitForListing(browser)
        guard let entry = browser.visibleEntries.first(where: { $0.url == folder }) else { throw SmokeFailure.failed("No S3 folder listed") }
        // The list's own menu, as a right click gives it.
        guard let listMenu = browser.table.menu else { throw SmokeFailure.failed("No list menu") }
        browser.rebuildContextMenu(listMenu, entries: [entry])
        guard let favorite = listMenu.items.first(where: { $0.title == L10n.text("favorites.add") }) else {
            throw SmokeFailure.failed("No Add to favorites for an S3 folder: \(listMenu.items.map(\.title))")
        }
        _ = (favorite.target as? NSObject)?.perform(favorite.action, with: favorite)
        guard shortcuts.isFavorite(folder) else { throw SmokeFailure.failed("The S3 folder did not become a favorite") }
        // In the Favorites group, under their names, and opened from there.
        browser.navigate(.visit(FolderShortcutGroup.favorites.url)); try await waitForListing(browser)
        let names = browser.visibleEntries.filter { RemoteLocation.parse($0.url)?.connectionID == id }.map(\.name)
        guard names.contains("S3 drag"), names.contains("Sub Pasta"),
              let row = browser.visibleEntries.firstIndex(where: { $0.url.explorerIdentity == folder.explorerIdentity }) else {
            throw SmokeFailure.failed("Favorites group: \(browser.visibleEntries.map(\.name))")
        }
        browser.selectEntries(IndexSet(integer: row))
        browser.openSelected(nil)
        try await waitForCondition("cloud favorite opened") { browser.session.history.current.url.explorerIdentity == folder.explorerIdentity && !browser.session.isLoading }
        // A favorite kept under an id the connection no longer has (recreated, with an alias):
        // it follows the connection, stays present and opens.
        let old = UUID()
        shortcuts.removeFavorite(folder)
        shortcuts.addFavorite(RemoteLocation.url(connectionID: old, key: "Sub Pasta/"))
        guard !FolderPresence.shared.exists(RemoteLocation.url(connectionID: old, key: "Sub Pasta/")) else { throw SmokeFailure.failed("An unknown connection counted as present") }
        shortcuts.resolveAliases([old: id])
        guard shortcuts.isFavorite(folder), FolderPresence.shared.exists(folder),
              !shortcuts.favorites.contains(where: { RemoteLocation.parse($0)?.connectionID == old }) else {
            throw SmokeFailure.failed("The favorite did not follow the connection's alias")
        }
        browser.navigate(.visit(FolderShortcutGroup.favorites.url)); try await waitForListing(browser)
        guard let aliased = browser.visibleEntries.firstIndex(where: { $0.url.explorerIdentity == folder.explorerIdentity }) else {
            throw SmokeFailure.failed("The aliased favorite is not in the group")
        }
        browser.selectEntries(IndexSet(integer: aliased))
        browser.openSelected(nil)
        try await waitForCondition("aliased favorite opened") { browser.session.history.current.url.explorerIdentity == folder.explorerIdentity && !browser.session.isLoading }
    }

    private func testS3FolderMenu(_ browser: ExplorerWindowController) async throws {
        let accounts = CloudAccounts.shared
        let transport = SmokeCloudListingTransport()
        accounts.clientFactory = { try CloudStorageClient(connection: $0, credentials: $1, transport: transport) }
        let connection = CloudConnection(name: "S3 fixture", provider: .s3, bucket: "smoke-bucket", region: "us-east-1")
        let id = try await accounts.save(connection, credentials: .init(accessKeyID: "TEST", secretAccessKey: "fixture"))
        let local = browser.session.history.current.url
        let cases = [(RemoteLocation.url(connectionID: id), true), (RemoteLocation.url(connectionID: id, key: "folder/"), true),
                     (URL(string: "myexplorer-cloud:///")!, false), (local, true)]
        guard let menu = browser.table.menu, let window = browser.window else { throw SmokeFailure.failed("Missing table menu") }
        for (url, enabled) in cases {
            browser.navigate(.visit(url))
            try await waitForListing(browser)
            browser.rebuildContextMenu(menu, entries: [])
            // New ›: the folder first, as in Windows 11; then the kinds of file, only in a folder of this Mac.
            guard menu.item(withTitle: L10n.text("command.new_folder")) == nil,
                  let newFiles = menu.items.first(where: { $0.identifier?.rawValue == "explorer.context.new" }),
                  let item = newFiles.submenu?.items.first, item.identifier?.rawValue == "explorer.new.folder", let action = item.action,
                  browser.validateMenuItem(item) == enabled else { throw SmokeFailure.failed("Incorrect New Folder availability") }
            let fileItems = Array(newFiles.submenu!.items.dropFirst())
            guard fileItems.count == (url.isFileURL ? NewFileTemplate.allCases.count : 0),
                  fileItems.allSatisfy({ browser.validateMenuItem($0) }) else {
                throw SmokeFailure.failed("Incorrect New file submenu for \(url)")
            }
            if enabled && url.isFileURL {
                try await testLocalNewFolder(in: url, browser: browser, action: action, item: item)
                try await testLocalNewFiles(in: url, browser: browser, submenu: newFiles.submenu!)
            } else if enabled {
                NSApp.sendAction(action, to: item.target, from: item)
                try await waitForCondition("folder name prompt") { window.attachedSheet != nil }
                if let location = RemoteLocation.parse(url) {
                    guard let sheet = window.attachedSheet, let content = sheet.contentView,
                          let name = descendants(of: content).compactMap({ $0 as? NSTextField }).first(where: { $0.isEditable })
                    else { throw SmokeFailure.failed("Missing folder name field") }
                    name.stringValue = "NewFolderSmoke"
                    window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
                    let expected = RemoteLocation.url(connectionID: id, key: location.key + "NewFolderSmoke/")
                    try await waitForCondition("new S3 folder in listing") {
                        browser.session.entries.contains { $0.isDirectory && $0.url == expected }
                    }
                } else {
                    window.endSheet(window.attachedSheet!, returnCode: .alertSecondButtonReturn)
                    try await waitForCondition("cancel folder creation") { window.attachedSheet == nil }
                }
            }
        }
    }

    /// New Folder on this Mac, as in Windows: no dialog; the folder is made with the first free
    /// default name, selected, and its name opens for editing. Escape cancels the creation (the
    /// empty folder goes away); Enter renames.
    private func testLocalNewFolder(in directory: URL, browser: ExplorerWindowController, action: Selector, item: NSMenuItem) async throws {
        guard let window = browser.window else { throw SmokeFailure.failed("Missing browser") }
        let fm = FileManager.default, base = L10n.text("folder.default")
        func freeName() -> String {
            var suffix = 1
            while true {
                let name = suffix == 1 ? base : "\(base) (\(suffix))"
                if !fm.fileExists(atPath: directory.appendingPathComponent(name).path) { return name }
                suffix += 1
            }
        }
        func editor() -> NSTextView? { window.firstResponder as? NSTextView }
        func create() async throws -> String {
            let name = freeName()
            NSApp.sendAction(action, to: item.target, from: item)
            try await waitForCondition("new folder \(name) selected and named in the list") {
                guard window.attachedSheet == nil, !FileCommands.shared.isBusy, !browser.session.isLoading,
                      fm.fileExists(atPath: directory.appendingPathComponent(name).path),
                      browser.table.numberOfSelectedRows == 1, browser.entry(atRow: browser.table.selectedRow)?.name == name,
                      let field = editor() else { return false }
                return field.string == name && field.selectedRange().length == (name as NSString).length
            }
            return name
        }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(browser.fileListView)
        let first = try await create()
        try sendKey("\u{1b}", code: 53, flags: [], to: browser)
        guard editor() == nil else { throw SmokeFailure.failed("Escape left the new folder's name open") }
        try await waitForCondition("Escape cancelled the new folder") {
            !fm.fileExists(atPath: directory.appendingPathComponent(first).path) && !FileCommands.shared.isBusy
                && !browser.visibleEntries.contains { $0.name == first }
        }
        let second = try await create()
        guard second == first else { throw SmokeFailure.failed("The cancelled folder's name \(first) was not free again") }
        guard let field = editor() else { throw SmokeFailure.failed("Missing new folder editor") }
        field.insertText("NewLocalFolderSmoke", replacementRange: field.selectedRange())
        try sendKey("\r", code: 36, flags: [], to: browser)
        let renamed = directory.appendingPathComponent("NewLocalFolderSmoke")
        try await waitForCondition("new folder renamed in the list") {
            fm.fileExists(atPath: renamed.path) && !fm.fileExists(atPath: directory.appendingPathComponent(second).path) && !FileCommands.shared.isBusy
        }
        try fm.removeItem(at: renamed)
        try await waitForListing(browser)
    }

    /// New › Text file, PNG image, JPEG image, Markdown file, as New Folder: made at once with the
    /// first free default name, selected, and the name without the extension open for editing.
    /// Escape keeps the file (as in Windows); a second one is numbered; Enter renames.
    private func testLocalNewFiles(in directory: URL, browser: ExplorerWindowController, submenu: NSMenu) async throws {
        guard let window = browser.window else { throw SmokeFailure.failed("Missing browser") }
        let fm = FileManager.default
        func editor() -> NSTextView? { window.firstResponder as? NSTextView }
        func create(_ template: NewFileTemplate, expect name: String) async throws {
            guard let item = submenu.items.first(where: { $0.identifier?.rawValue == "explorer.new." + template.rawValue }),
                  let action = item.action else { throw SmokeFailure.failed("Missing New \(template.rawValue)") }
            window.makeFirstResponder(browser.fileListView)
            NSApp.sendAction(action, to: item.target, from: item)
            let stem = (name as NSString).deletingPathExtension
            try await waitForCondition("new file \(name) selected and named in the list") {
                guard window.attachedSheet == nil, !FileCommands.shared.isBusy, !browser.session.isLoading,
                      fm.fileExists(atPath: directory.appendingPathComponent(name).path),
                      browser.table.numberOfSelectedRows == 1, browser.entry(atRow: browser.table.selectedRow)?.name == name,
                      let field = editor() else { return false }
                return field.string == name && field.selectedRange() == NSRange(location: 0, length: (stem as NSString).length)
            }
        }
        window.makeKeyAndOrderFront(nil)
        var made: [URL] = []
        for template in NewFileTemplate.allCases {
            let name = L10n.text(template.localizationKey + ".name") + "." + template.pathExtension
            try await create(template, expect: name)
            try sendKey("\u{1b}", code: 53, flags: [], to: browser)
            guard editor() == nil else { throw SmokeFailure.failed("Escape left the new file's name open") }
            let url = directory.appendingPathComponent(name)
            made.append(url)
            try await Task.sleep(for: .milliseconds(300))
            guard fm.fileExists(atPath: url.path) else { throw SmokeFailure.failed("Escape removed the new file \(name)") }
            if template == .png || template == .jpeg {
                guard let image = NSImage(contentsOf: url), image.isValid else { throw SmokeFailure.failed("\(name) is not an image") }
            } else if (try? Data(contentsOf: url))?.isEmpty != true { throw SmokeFailure.failed("\(name) is not empty") }
        }
        // The name is taken: the next text file is numbered, and Enter renames it, extension kept.
        let base = L10n.text(NewFileTemplate.text.localizationKey + ".name")
        try await create(.text, expect: "\(base) (2).txt")
        guard let field = editor() else { throw SmokeFailure.failed("Missing new file editor") }
        field.insertText("NewFileSmoke", replacementRange: field.selectedRange())
        try sendKey("\r", code: 36, flags: [], to: browser)
        let renamed = directory.appendingPathComponent("NewFileSmoke.txt")
        try await waitForCondition("new file renamed in the list") { fm.fileExists(atPath: renamed.path) && !FileCommands.shared.isBusy }
        for url in made + [renamed] { try fm.removeItem(at: url) }
        try await waitForListing(browser)
    }

    private func testCloudReconnect(_ browser: ExplorerWindowController) async throws {
        let accounts = CloudAccounts.shared
        let backend = SmokeCloudListingTransport()
        accounts.clientFactory = { try CloudStorageClient(connection: $0, credentials: $1, transport: backend) }
        let settings = CloudConnection(name: "S3 smoke", provider: .s3, bucket: "smoke-bucket", region: "us-east-1")
        let creds = CloudCredentials(accessKeyID: "SMOKE", secretAccessKey: "MOCK")
        let id = try await accounts.save(settings, credentials: creds, reuseExistingS3: true)
        let root = RemoteLocation.url(connectionID: id)
        let localTab = browser.workspace.activeID!
        let cloudTab = browser.addTab(at: RemoteLocation.url(connectionID: id, key: "folder/"))
        browser.selectTab(id: localTab)
        browser.openConnectedBucket(root)
        guard browser.workspace.activeID == cloudTab.id, browser.workspace.tabs.count == 2,
              browser.session.history.current.url == RemoteLocation.url(connectionID: id, key: "folder/") else {
            throw SmokeFailure.failed("Reconnecting lost the open folder or created another tab")
        }
        let outline = browser.tree.outline
        guard let row = (0..<outline.numberOfRows).first(where: { (outline.item(atRow: $0) as? FolderNode)?.url == root }),
              let menu = outline.contextMenuForRow?(row), let item = menu.item(withTitle: L10n.text("volume.disconnect")),
              let action = item.action, let window = browser.window else { throw SmokeFailure.failed("Missing disconnect action") }
        for response in [NSApplication.ModalResponse.alertFirstButtonReturn, .alertSecondButtonReturn] {
            NSApp.sendAction(action, to: item.target, from: item)
            try await waitForCondition("disconnect sheet") { window.attachedSheet != nil }
            window.endSheet(window.attachedSheet!, returnCode: response)
            try await waitForCondition("disconnect sheet dismissed") { window.attachedSheet == nil }
            if response == .alertFirstButtonReturn && accounts.connections.isEmpty { throw SmokeFailure.failed("Cancel removed connection") }
        }
        try await waitForCondition("disconnect finished") { accounts.connections.isEmpty && browser.workspace.tabs.count == 1 }
        guard browser.workspace.activeID == localTab else { throw SmokeFailure.failed("Disconnect affected local tab") }
    }

    private func testCloudConnections(root: URL) async throws {
        guard let defaultsName = smokeDefaultsName, let defaults = UserDefaults(suiteName: defaultsName),
              let original = controller, let localID = original.workspace.activeID,
              CloudAccounts.shared.connections.isEmpty else { throw SmokeFailure.failed("Cloud smoke was not isolated") }
        let accounts = CloudAccounts.shared
        let overview = URL(string: "myexplorer-cloud:///")!
        original.navigate(.visit(overview)); try await waitForListing(original)
        guard original.table.numberOfRows == 0, original.session.history.current.url == overview else { throw SmokeFailure.failed("Empty cloud group retained previous directory rows") }
        original.navigate(.visit(root)); try await waitForListing(original)
        let transport = SmokeCloudListingTransport()
        accounts.clientFactory = { connection, credentials in
            try CloudStorageClient(connection: connection, credentials: credentials, transport: transport)
        }
        let connections = [
            CloudConnection(name: "Smoke S3", provider: .s3, bucket: "smoke-s3", region: "us-east-1"),
            CloudConnection(name: "Smoke Azure", provider: .azure, bucket: "smoke-container", account: "smokeaccount"),
            CloudConnection(name: "Smoke GCS", provider: .gcs, bucket: "smoke-gcs")
        ]
        let credentials = CloudCredentials(accessKeyID: "SMOKEACCESSKEY", secretAccessKey: "SMOKESECRET",
                                          sasToken: "sv=2023-11-03&sp=rl&sig=SMOKESAS", accessToken: "SMOKETOKEN")
        defer {
            cloudSettings?.close(); cloudSettings = nil
            for connection in connections { try? accounts.remove(connection.id) }
            accounts.clientFactory = nil
        }
        for connection in connections { try await accounts.save(connection, credentials: credentials) }
        let restored = CloudAccounts(defaults: defaults, useKeychain: false)
        guard Set(restored.connections.map(\.id)) == Set(connections.map(\.id)),
              let metadata = defaults.data(forKey: "cloudConnections"),
              let encoded = String(data: metadata, encoding: .utf8),
              !["SMOKESECRET", "SMOKESAS", "SMOKETOKEN"].contains(where: encoded.contains) else {
            throw SmokeFailure.failed("Cloud metadata did not preserve IDs or contained credentials")
        }
        let outline = original.tree.outline
        guard let cloudGroup = (0..<outline.numberOfRows).compactMap({ outline.item(atRow: $0) as? FolderNode }).first(where: { $0.isGroup && $0.url.scheme == "myexplorer-cloud" }) else {
            throw SmokeFailure.failed("Missing cloud tree group")
        }
        outline.expandItem(cloudGroup)
        guard Set(cloudGroup.children?.compactMap { RemoteLocation.parse($0.url)?.connectionID } ?? []) == Set(connections.map(\.id)) else {
            throw SmokeFailure.failed("Cloud tree did not show all connection IDs")
        }
        var objectIDs = Set<String>()
        for connection in connections {
            let location = RemoteLocation.url(connectionID: connection.id)
            let tab = original.addTab(at: location)
            try await waitForListing(original)
            guard original.session.history.current.url == location, original.table.numberOfRows == 2,
                  let entry = original.session.entries.first(where: { !$0.isDirectory }),
                  entry.name == "same.txt", RemoteLocation.parse(entry.url)?.connectionID == connection.id else {
                throw SmokeFailure.failed("Fake cloud listing failed for \(connection.provider.rawValue)")
            }
            objectIDs.insert(entry.id)
            original.closeTab(id: tab.id)
        }
        guard objectIDs.count == 3 else { throw SmokeFailure.failed("Objects from different connections share an identity") }
        original.selectTab(id: localID)
        try await testCloudClipboard(root: root, connection: connections[0], transport: transport)
        guard original.onManageCloud != nil else { throw SmokeFailure.failed("Missing cloud toolbar callback") }
        original.onManageCloud?()
        guard let settings = cloudSettings, let window = settings.window, let content = window.contentView,
              window.isVisible,
              let secret = descendants(of: content).first(where: { $0.accessibilityIdentifier() == "cloud.secret" }) as? NSSecureTextField,
              let name = descendants(of: content).first(where: { $0.accessibilityIdentifier() == "cloud.name" }) as? NSTextField else {
            throw SmokeFailure.failed("Cloud connection form did not open")
        }
        try await testS3CredentialImport(settings)
        secret.stringValue = "draft-smoke-secret"
        name.stringValue = "Draft connection"
        changeLanguage(.german)
        guard cloudSettings === settings, settings.window === window, window.title == L10n.text("cloud.manage"),
              secret.stringValue == "draft-smoke-secret", name.stringValue == "Draft connection",
              let saved = descendants(of: content).first(where: { $0.accessibilityIdentifier() == "cloud.connections" }) as? NSPopUpButton,
              saved.item(at: 0)?.title == L10n.text("cloud.new") else {
            throw SmokeFailure.failed("Language switch lost cloud form draft or labels")
        }
        settings.close()
        changeLanguage(.portuguese)
        guard let rebuilt = controller, rebuilt.onManageCloud != nil else { throw SmokeFailure.failed("Cloud callback lost after rebuild") }
        rebuilt.onManageCloud?()
        guard cloudSettings?.window?.isVisible == true, cloudSettings !== settings,
              NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).contains(where: { $0.action == #selector(showCloudSettings) }) == true else {
            throw SmokeFailure.failed("Cloud menu or reopened form is missing")
        }
        cloudSettings?.close()
        rebuilt.window?.makeKeyAndOrderFront(nil)
        guard rebuilt.session.history.current.url.path == root.path else { throw SmokeFailure.failed("Cloud smoke changed local navigation") }
    }

    private func preserveClipboard(_ pasteboard: NSPasteboard) throws -> () -> Void {
        // Materialize every type from every item before replacing anything, including custom formats.
        let previous: [[(NSPasteboard.PasteboardType, Data)]] = try (pasteboard.pasteboardItems ?? []).map { item in
            try item.types.map { type in
                guard let data = item.data(forType: type) else { throw SmokeFailure.failed("Could not preserve complete clipboard") }
                return (type, data)
            }
        }
        return {
            pasteboard.clearContents()
            let restored = previous.map { values in
                let item = NSPasteboardItem()
                for (type, data) in values { item.setData(data, forType: type) }
                return item
            }
            if !restored.isEmpty { pasteboard.writeObjects(restored) }
        }
    }

    private func testCloudClipboard(root: URL, connection: CloudConnection, transport: SmokeCloudListingTransport) async throws {
        let pasteboard = NSPasteboard.general
        let restore = try preserveClipboard(pasteboard)
        defer { restore() }
        let source = root.appendingPathComponent("Cloud-smoke-upload.txt")
        let destination = root.appendingPathComponent("Cloud-smoke-download")
        let payload = Data("Cloud smoke Unicode 日本語".utf8)
        try payload.write(to: source)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: destination) }
        let commands = FileCommands.shared
        let remoteRoot = RemoteLocation.url(connectionID: connection.id)
        await commands.copy([FileEntry(url: source, name: source.lastPathComponent, isDirectory: false)], cut: false)?.value
        commands.paste(into: remoteRoot)
        guard let upload = commands.task else { throw SmokeFailure.failed("Cloud paste did not start upload") }
        await upload.value
        guard await transport.contents(key: source.lastPathComponent) == payload else { throw SmokeFailure.failed("Cloud paste upload did not preserve bytes") }
        // A second paste must present a conflict; choosing Skip must leave the remote object unchanged.
        try Data("changed source".utf8).write(to: source)
        await commands.copy([FileEntry(url: source, name: source.lastPathComponent, isDirectory: false)], cut: false)?.value
        commands.paste(into: remoteRoot)
        guard let conflictingUpload = commands.task else { throw SmokeFailure.failed("Conflict paste did not start") }
        var skipped = false
        for _ in 0..<500 {
            if let sheet = NSApp.windows.first(where: { $0.sheetParent is NSPanel && $0.contentView.map { content in
                descendants(of: content).contains { ($0 as? NSButton)?.title == L10n.text("cloud.conflict.skip") }
            } == true }), let content = sheet.contentView,
               let button = descendants(of: content).first(where: { ($0 as? NSButton)?.title == L10n.text("cloud.conflict.skip") }) as? NSButton {
                button.performClick(nil); skipped = true; break
            }
            if !commands.isBusy { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard skipped else { commands.cancel(nil); throw SmokeFailure.failed("Cloud conflict confirmation did not appear") }
        await conflictingUpload.value
        guard await transport.contents(key: source.lastPathComponent) == payload,
              await transport.uploadCount == 1 else { throw SmokeFailure.failed("Skipped cloud conflict overwrote content") }
        let remote = RemoteLocation.url(connectionID: connection.id, key: source.lastPathComponent)
        await commands.copy([FileEntry(url: remote, name: source.lastPathComponent, isDirectory: false, size: Int64(payload.count))], cut: false)?.value
        commands.paste(into: destination)
        guard let download = commands.task else { throw SmokeFailure.failed("Cloud paste did not start download") }
        await download.value
        guard try Data(contentsOf: destination.appendingPathComponent(source.lastPathComponent)) == payload,
              try !FileManager.default.contentsOfDirectory(atPath: destination.path).contains(where: { $0.hasPrefix(".my-explorer-") }) else {
            throw SmokeFailure.failed("Cloud download did not preserve bytes or left staging behind")
        }
        commands.trash([FileEntry(url: remote, name: source.lastPathComponent, isDirectory: false)])
        guard let deletion = commands.task else { throw SmokeFailure.failed("Cloud deletion did not start") }
        var confirmed = false
        for _ in 0..<500 {
            if let sheet = NSApp.windows.first(where: { $0.sheetParent is NSPanel && $0.contentView.map { content in
                descendants(of: content).contains { ($0 as? NSButton)?.title == L10n.text("command.delete") }
            } == true }), let content = sheet.contentView,
               let button = descendants(of: content).first(where: { ($0 as? NSButton)?.title == L10n.text("command.delete") }) as? NSButton {
                button.performClick(nil); confirmed = true; break
            }
            if !commands.isBusy { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard confirmed else { commands.cancel(nil); throw SmokeFailure.failed("Deletion confirmation did not appear") }
        await deletion.value
        guard await transport.contents(key: source.lastPathComponent) == nil,
              try Data(contentsOf: destination.appendingPathComponent(source.lastPathComponent)) == payload else {
            throw SmokeFailure.failed("Cloud deletion failed or changed downloaded local copy")
        }
    }

    private func testMobileDevicePanel(browser: ExplorerWindowController) async throws {
        let tree = browser.tree.outline
        guard let row = (0..<tree.numberOfRows).first(where: {
            (tree.item(atRow: $0) as? FolderNode)?.url.scheme == "myexplorer-devices"
        }) else { throw SmokeFailure.failed("Missing mobile devices in navigation") }
        for _ in 0..<2 {
            tree.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            try await waitForCondition("mobile device panel") {
                NSApp.windows.contains { $0.title == L10n.text("devices.title") && $0.isVisible }
            }
            NSApp.windows.first { $0.title == L10n.text("devices.title") && $0.isVisible }?.close()
        }
    }

    private func testDisposableEjection(root: URL, browser: ExplorerWindowController) async throws {
        let token = try String(contentsOf: root.appendingPathComponent("eject-fixture"), encoding: .utf8)
        guard UUID(uuidString: token) != nil else { throw SmokeFailure.failed("Invalid ejection fixture") }
        let volume = URL(fileURLWithPath: "/Volumes/MyExplorer-" + token, isDirectory: true)
        guard try String(contentsOf: volume.appendingPathComponent("eject-fixture"), encoding: .utf8) == token,
              let original = browser.workspace.activeTab else { throw SmokeFailure.failed("Invalid disposable volume") }
        let tab = browser.addTab(at: volume)
        try await waitForListing(browser)
        let tree = browser.tree
        let node = (0..<tree.outline.numberOfRows).compactMap { tree.outline.item(atRow: $0) as? FolderNode }.first { $0.url.path == "/Volumes" }
        guard let node else { throw SmokeFailure.failed("Missing Volumes") }
        tree.outline.expandItem(node)
        try await waitForCondition("disposable disk in tree") { node.children?.contains { $0.url.path == volume.path } == true }
        guard let disk = node.children?.first(where: { $0.url.path == volume.path }), disk.volume?.removal == .eject,
              let menu = tree.outline.contextMenuForRow?(tree.outline.row(forItem: disk)),
              let eject = menu.item(withTitle: L10n.text("volume.eject")), let action = eject.action else {
            throw SmokeFailure.failed("No Eject command")
        }
        NSApp.sendAction(action, to: eject.target, from: eject)
        try await waitForCondition("volume removed", timeout: .seconds(30)) {
            !FileManager.default.fileExists(atPath: volume.path) && tab.session.history.current.url.path == "/Volumes"
        }
        guard original.session.history.current.url.explorerIdentity == root.explorerIdentity,
              browser.systemVolumes.notice(for: tab.id) != nil else { throw SmokeFailure.failed("Ejection did not isolate volume tabs") }
        if let sheet = browser.window?.attachedSheet { browser.window?.endSheet(sheet) }
    }

    private func testVolumeNavigation(root: URL) async throws {
        guard let browser = controller else { throw SmokeFailure.failed("Missing window") }
        let manager = FileManager.default
        let fixture = root.appendingPathComponent("VolumeNavigation")
        try manager.createDirectory(at: fixture, withIntermediateDirectories: true)
        let folder = fixture.appendingPathComponent("Folder link")
        let volume = fixture.appendingPathComponent("Macintosh HD")
        try manager.createSymbolicLink(at: folder, withDestinationURL: root.appendingPathComponent("Documents"))
        try manager.createSymbolicLink(at: volume, withDestinationURL: URL(fileURLWithPath: "/"))
        defer { try? manager.removeItem(at: fixture) }
        for link in [folder, volume] {
            browser.navigate(.visit(fixture))
            try await waitForListing(browser)
            guard let row = browser.session.entries.firstIndex(where: { $0.url.path == link.path }),
                  browser.session.entries[row].canNavigate, let action = browser.table.doubleAction else {
                throw SmokeFailure.failed("Directory link is not navigable")
            }
            browser.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            NSApp.sendAction(action, to: browser.table.target, from: browser.table)
            try await waitForListing(browser)
            guard browser.session.history.current.url.path == link.path,
                  !browser.session.entries.isEmpty,
                  browser.session.entries.allSatisfy({ $0.url.deletingLastPathComponent().path == link.path }) else {
                throw SmokeFailure.failed("Double-click link lost listing or path identity")
            }
            browser.goBack(nil)
            try await waitForListing(browser)
            guard browser.table.selectedRow == row else { throw SmokeFailure.failed("Back lost link selection") }
            browser.openSelectedInNewTab(nil)
            try await waitForListing(browser)
            let tabID = browser.workspace.activeID!
            guard browser.session.history.current.url.path == link.path else { throw SmokeFailure.failed("Link in new tab failed") }
            browser.goUp(nil)
            try await waitForListing(browser)
            guard browser.session.history.current.url.path == fixture.path,
                  browser.table.selectedRow == row else { throw SmokeFailure.failed("Up lost link parent/selection") }
            browser.closeTab(id: tabID)
            try await waitForListing(browser)
        }
        let outline = browser.tree.outline
        guard let volumes = (0..<outline.numberOfRows).compactMap({ outline.item(atRow: $0) as? FolderNode })
            .first(where: { $0.url.path == "/Volumes" }) else { throw SmokeFailure.failed("Missing volumes node") }
        outline.expandItem(volumes)
        try await waitForCondition("mounted disks in sidebar") { volumes.children?.contains { $0.volume != nil } == true }
        guard let window = browser.window else { throw SmokeFailure.failed("No browser window") }
        let disks = volumes.children?.filter { $0.volume != nil } ?? []
        for disk in [disks.first(where: { $0.volumeLink }), disks.first(where: { !$0.volumeLink })].compactMap({ $0 }) {
            guard let mount = disk.volume else { throw SmokeFailure.failed("Missing mount identity") }
            let total = try await Task.detached { try mount.capacity().total }.value
            let diskRow = outline.row(forItem: disk)
            let selected = outline.selectedRow, location = browser.session.history.current.url
            let rect = outline.rect(ofRow: diskRow)
            let point = outline.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            guard let event = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
                  let item = outline.menu(for: event)?.item(withTitle: L10n.text("command.properties")), let action = item.action else {
                throw SmokeFailure.failed("Missing properties menu for clicked volume")
            }
            NSApp.sendAction(action, to: item.target, from: item)
            func labels(in view: NSView) -> [String] {
                ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap { labels(in: $0) }
            }
            try await waitForCondition("capacity, used and free in volume sheet") {
                guard let content = window.attachedSheet?.contentView else { return false }
                let text = labels(in: content).joined(separator: " ")
                return text.contains(L10n.current.bytes(total)) && ["volume.total", "volume.used", "volume.free"].allSatisfy { text.contains(L10n.text($0)) }
            }
            guard let sheet = window.attachedSheet, outline.selectedRow == selected,
                  browser.session.history.current.url == location else { throw SmokeFailure.failed("Volume context changed navigation") }
            window.endSheet(sheet)
        }
        browser.navigate(.visit(root))
        try await waitForListing(browser)
    }

    private func testLanguages(root: URL, arguments: [String]) async throws {
        guard let original = controller else { throw SmokeFailure.failed("Missing window") }
        let workspace = original.workspace
        let activeID = workspace.activeID
        let tabIDs = workspace.tabs.map(\.id)
        guard let treeRoot = original.tree.outline.item(atRow: 0) as? FolderNode else { throw SmokeFailure.failed("Missing tree") }
        original.tree.outline.expandItem(treeRoot)
        for _ in 0..<1000 {
            if original.tree.outline.isItemExpanded(treeRoot) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard original.tree.outline.isItemExpanded(treeRoot) else { throw SmokeFailure.failed("Could not expand language fixture") }
        original.sidebarWidth = 270
        original.table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("kind"))?.width = 180
        original.filter.stringValue = "Roadmap"
        original.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: original.filter))
        original.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        original.table.sortDescriptors = [NSSortDescriptor(key: "size", ascending: false)]
        for language in AppLanguage.allCases where language != .system {
            guard let previous = controller else { throw SmokeFailure.failed("Lost window") }
            previous.onLanguageChange?(language)
            guard let current = controller, current.workspace === workspace,
                  workspace.activeID == activeID, workspace.tabs.map(\.id) == tabIDs,
                  current.address.stringValue == root.path,
                  current.filter.stringValue == "Roadmap", current.table.selectedRow == 0,
                  current.table.sortDescriptors.first?.key == "size",
                  current.table.sortDescriptors.first?.ascending == false,
                  current.tree === original.tree, current.tree.outline.isItemExpanded(treeRoot),
                  abs(current.sidebarWidth - 270) < 1,
                  current.table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("kind"))?.width == 180,
                  current.table.tableColumns.first?.title == L10n.text("column.name"),
                  current.table.tableColumns.first?.title != "column.name",
                  L10n.preferences.selection == language else { throw SmokeFailure.failed("Language switch lost state: \(language)") }
            if let index = arguments.firstIndex(of: "--preview"), arguments.indices.contains(index + 1) {
                let destination = URL(fileURLWithPath: arguments[index + 1]).deletingPathExtension().path + "-\(language.rawValue).png"
                try await Task.sleep(for: .milliseconds(80))
                try current.savePreview(to: URL(fileURLWithPath: destination))
            }
        }
        changeLanguage(.portuguese)
        guard let current = controller else { throw SmokeFailure.failed("Missing restored window") }
        current.filter.stringValue = ""
        current.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: current.filter))
        current.table.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        let long = current.addTab(at: root.appendingPathComponent("LongList"))
        try await waitForListing(current)
        current.table.selectRowIndexes(IndexSet(integer: 80), byExtendingSelection: false)
        current.table.scrollRowToVisible(80)
        let offset = current.fileScroll.contentView.bounds.minY
        guard offset > 500 else { throw SmokeFailure.failed("Language scroll fixture did not scroll") }
        changeLanguage(.japanese)
        guard let japanese = controller, japanese.table.selectedRow == 80,
              abs(japanese.fileScroll.contentView.bounds.minY - offset) < 1 else {
            throw SmokeFailure.failed("Language switch lost scroll position")
        }
        japanese.closeTab(id: long.id)
        changeLanguage(.portuguese)
        if let activeID { controller?.selectTab(id: activeID) }
        guard let beforePending = controller else { throw SmokeFailure.failed("Missing pending window") }
        beforePending.navigate(.visit(root.appendingPathComponent("Documents")))
        guard beforePending.session.isLoading else { throw SmokeFailure.failed("Expected pending read") }
        changeLanguage(.english)
        guard let afterPending = controller else { throw SmokeFailure.failed("Missing pending translation") }
        try await waitForListing(afterPending)
        guard afterPending.session.history.current.url.lastPathComponent == "Documents" else {
            throw SmokeFailure.failed("Language switch interrupted navigation")
        }
        afterPending.goBack(nil)
        try await waitForListing(afterPending)
        await afterPending.session.navigate(.visit(root.appendingPathComponent("Missing-Language-Fixture"))).value
        guard afterPending.session.failure != nil, !afterPending.errorLabel.isHidden else { throw SmokeFailure.failed("Expected inline error") }
        let englishError = afterPending.errorLabel.stringValue
        changeLanguage(.german)
        guard let afterError = controller, afterError.errorLabel.stringValue != englishError,
              afterError.errorLabel.stringValue == L10n.current.directoryError(afterError.session.failure) else {
            throw SmokeFailure.failed("Existing error was not relocalized")
        }
        afterError.refresh(nil)
        try await waitForListing(afterError)
        changeLanguage(.portuguese)
        controller?.sidebarWidth = 230
    }

    private func testTabs(_ controller: ExplorerWindowController, root: URL) async throws {
        let workspace = controller.workspace
        guard let original = workspace.activeTab else { throw SmokeFailure.failed("Missing original tab") }
        // Up selected Documents. Opening it in a new tab must not navigate the source tab.
        controller.openSelectedInNewTab(nil)
        guard controller.table.numberOfRows == 0,
              controller.address.stringValue == root.appendingPathComponent("Documents").path else {
            throw SmokeFailure.failed("New loading tab displayed the previous tab's content")
        }
        try await waitForListing(controller)
        guard let documents = workspace.activeTab, documents.id != original.id,
              documents.session.history.current.url.lastPathComponent == "Documents",
              original.session.history.current.url.path == root.path else {
            throw SmokeFailure.failed("Open folder in new tab altered the original")
        }
        controller.filter.stringValue = "Notes"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: controller.filter))
        controller.selectTab(id: original.id)
        controller.session.toggleHidden()
        try await waitForListing(controller)
        controller.filter.stringValue = "Roadmap"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: controller.filter))
        controller.table.sortDescriptors = [NSSortDescriptor(key: "size", ascending: false)]
        controller.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.selectTab(id: documents.id)
        guard controller.filter.stringValue == "Notes", !controller.session.showHidden else {
            throw SmokeFailure.failed("Destination tab did not retain its filter/hidden state")
        }
        controller.selectTab(id: original.id)
        guard controller.filter.stringValue == "Roadmap", controller.table.selectedRow == 0,
              controller.table.sortDescriptors.first?.key == "size",
              controller.table.sortDescriptors.first?.ascending == false, controller.session.showHidden else {
            throw SmokeFailure.failed("Switching tabs lost original view state")
        }
        await documents.session.navigate(.reload).value
        guard controller.filter.stringValue == "Roadmap", controller.address.stringValue == root.path,
              controller.table.numberOfRows == 1, controller.table.selectedRow == 0 else {
            throw SmokeFailure.failed("Background tab completion altered the active interface")
        }
        // Commands are exercised through NSApplication's actual event routing.
        controller.focusAddress(nil)
        try sendKey("t", code: 17, flags: .command, to: controller)
        try await waitForListing(controller)
        guard workspace.tabs.count == 3, let third = workspace.activeID else {
            throw SmokeFailure.failed("Command+T failed from the address field")
        }
        try sendKey("\t", code: 48, flags: .control, to: controller)
        guard workspace.activeID == original.id else { throw SmokeFailure.failed("Control+Tab did not wrap") }
        try sendKey("\t", code: 48, flags: [.control, .shift], to: controller)
        guard workspace.activeID == third else { throw SmokeFailure.failed("Control+Shift+Tab failed") }
        try sendKey("w", code: 13, flags: .control, to: controller)
        guard workspace.tabs.count == 2, workspace.activeID == documents.id else {
            throw SmokeFailure.failed("Control+W did not close the active tab")
        }
        controller.selectTab(id: original.id)
        controller.closeTab(id: documents.id)
        guard workspace.activeID == original.id else { throw SmokeFailure.failed("Closing background tab changed active tab") }
        let long = controller.addTab(at: root.appendingPathComponent("LongList"))
        try await waitForListing(controller)
        guard controller.table.numberOfRows == 120 else { throw SmokeFailure.failed("Missing long-list fixture") }
        controller.table.selectRowIndexes(IndexSet(integer: 80), byExtendingSelection: false)
        controller.table.scrollRowToVisible(80)
        let offset = controller.fileScroll.contentView.bounds.minY
        guard offset > 500 else { throw SmokeFailure.failed("Scroll fixture did not scroll") }
        var extras: [UUID] = []
        for _ in 0..<7 { extras.append(controller.addTab(at: root.appendingPathComponent("Documents")).id) }
        try await waitForListing(controller)
        guard controller.activeTabIsVisible else { throw SmokeFailure.failed("New tab was hidden beyond overflow") }
        controller.selectTab(id: long.id)
        guard controller.table.selectedRow == 80,
              abs(controller.fileScroll.contentView.bounds.minY - offset) < 1,
              controller.activeTabIsVisible else { throw SmokeFailure.failed("Tab switch lost scroll/selection or did not reveal tab") }
        for id in extras { controller.closeTab(id: id) }
        controller.closeTab(id: long.id)
        controller.selectTab(id: original.id)
        controller.filter.stringValue = ""
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: controller.filter))
        controller.table.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        controller.session.toggleHidden()
        try await waitForListing(controller)
        // Keep a second real tab visible in the preview.
        controller.addTab(at: root.appendingPathComponent("Documents"))
        try await waitForListing(controller)
        controller.selectTab(id: original.id)
    }

    private func testOutlinedButtons(root: URL, arguments: [String]) async throws {
        func select(_ name: String, in browser: ExplorerWindowController) throws {
            guard let row = (0..<browser.table.numberOfRows).first(where: {
                browser.tableView(browser.table, typeSelectStringFor: nil, row: $0) == name
            }) else { throw SmokeFailure.failed("Missing toolbar fixture") }
            browser.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        let oldSize = ExplorerStyle.preferences.fontSize(for: .bars)
        let oldLanguage = L10n.preferences.selection
        for (size, language) in [(14.0, AppLanguage.portuguese), (24.0, AppLanguage.german)] {
            ExplorerStyle.preferences.setFontSize(size, for: .bars)
            changeLanguage(language)
            guard let browser = controller, let window = browser.window, let content = window.contentView else {
                throw SmokeFailure.failed("Missing button window")
            }
            browser.navigate(.visit(root)); try await waitForListing(browser)
            browser.filter.stringValue = ""
            browser.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: browser.filter))
            window.makeKeyAndOrderFront(nil)
            content.layoutSubtreeIfNeeded()
            let buttons = descendants(of: content).compactMap { $0 as? OutlinedButton }
            // The command bar: Copy stands for the commands that need a selection.
            guard let copy = buttons.first(where: { $0.accessibilityIdentifier() == "explorer.command.copy" }),
                  let delete = buttons.first(where: { $0.accessibilityIdentifier() == "explorer.command.delete" }),
                  buttons.contains(where: { $0.accessibilityIdentifier() == "explorer.command.new" }),
                  buttons.count >= 10 else { throw SmokeFailure.failed("Toolbar style or actions missing") }
            func openSelection() {
                if let action = browser.table.doubleAction { NSApp.sendAction(action, to: browser.table.target, from: browser.table) }
            }
            let previewWasVisible = browser.previewPaneVisible
            if !previewWasVisible { browser.togglePreviewPane(nil) }
            content.layoutSubtreeIfNeeded()
            let controls = descendants(of: content).compactMap { $0 as? NSButton }
            for id in ["explorer.viewMenu", "explorer.preview.ocr"] {
                guard let control = controls.first(where: { $0.accessibilityIdentifier() == id }),
                      let font = control.font, control.frame.height >= font.ascender - font.descender + 8,
                      control.frame.height <= ceil(font.ascender - font.descender) + 20 else {
                    throw SmokeFailure.failed("Insufficient vertical padding: " + id)
                }
            }
            if !previewWasVisible { browser.togglePreviewPane(nil) }
            // The folders of the address trail and the titles of the menu strip are quiet buttons,
            // lower than the rest by design.
            for button in buttons {
                guard button.frame.height >= (button.quiet ? 20 : 28), button.target != nil, button.action != nil,
                      button.frame.height >= (button.font?.ascender ?? 0) - (button.font?.descender ?? 0) else {
                    throw SmokeFailure.failed("Button content clipped or action/focus missing")
                }
            }
            browser.table.deselectAll(nil)
            let clipboard = NSPasteboard.general.changeCount
            copy.performClick(nil); delete.performClick(nil)
            guard !delete.isEnabled, !copy.isEnabled, clipboard == NSPasteboard.general.changeCount,
                  browser.session.history.current.url.path == root.path else {
                throw SmokeFailure.failed("Disabled toolbar action executed")
            }
            try select("Documents", in: browser)
            guard delete.isEnabled, copy.isEnabled else { throw SmokeFailure.failed("Selected file commands stayed disabled") }
            copy.performClick(nil)
            // Copying files is asynchronous, and goes to the pasteboard the commands use.
            func copied() -> Bool {
                FileClipboard.readURLs(from: FileCommands.shared.pasteboard, allowPrivateLocalReferences: true).map(\.lastPathComponent) == ["Documents"]
            }
            try await waitForCondition("Outlined Copy lost native action") { copied() }
            let shown = ExplorerStyle.preferences.showPreviewPane
            browser.previewButton.performClick(nil)
            guard ExplorerStyle.preferences.showPreviewPane != shown,
                  browser.previewButton.state == (shown ? .off : .on) else { throw SmokeFailure.failed("Preview toggle lost state") }
            if let index = arguments.firstIndex(of: "--preview"), arguments.indices.contains(index + 1) {
                let base = URL(fileURLWithPath: arguments[index + 1]).deletingPathExtension().path
                try browser.savePreview(to: URL(fileURLWithPath: base + "-buttons-\(Int(size))-toggle.png"))
            }
            browser.previewButton.performClick(nil)
            guard window.makeFirstResponder(copy), window.firstResponder === copy else {
                throw SmokeFailure.failed("Toolbar button cannot receive keyboard focus")
            }
            let beforeSpace = FileCommands.shared.pasteboard.changeCount
            try sendKey(" ", code: 49, flags: [], to: browser)
            try await waitForCondition("Focused button did not activate with Space") {
                FileCommands.shared.pasteboard.changeCount > beforeSpace && copied()
            }
            if let index = arguments.firstIndex(of: "--preview"), arguments.indices.contains(index + 1) {
                let base = URL(fileURLWithPath: arguments[index + 1]).deletingPathExtension().path
                try browser.savePreview(to: URL(fileURLWithPath: base + "-buttons-\(Int(size))-focus.png"))
                try sendKey("\t", code: 48, flags: [], to: browser)
                guard window.firstResponder !== copy else { throw SmokeFailure.failed("Tab did not leave focused button") }
                window.makeFirstResponder(browser.table)
                guard let event = NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) else {
                    throw SmokeFailure.failed("Missing hover event")
                }
                let frame = copy.frame
                copy.mouseEntered(with: event)
                guard copy.isHovered, copy.frame == frame else { throw SmokeFailure.failed("Hover changed layout") }
                try browser.savePreview(to: URL(fileURLWithPath: base + "-buttons-\(Int(size))-hover.png"))
                copy.mouseExited(with: event)
                guard !copy.isHovered else { throw SmokeFailure.failed("Hover did not end") }
                browser.table.deselectAll(nil)
                try browser.savePreview(to: URL(fileURLWithPath: base + "-buttons-\(Int(size))-disabled.png"))
            }
            try select("Documents", in: browser)
            openSelection(); try await waitForListing(browser)
            guard browser.session.history.current.url.lastPathComponent == "Documents" else {
                throw SmokeFailure.failed("Opening the selection lost its navigation action")
            }
            guard let parent = browser.breadcrumbs.arrangedSubviews.compactMap({ $0 as? BreadcrumbButton })
                .first(where: { $0.destination?.path == root.path }) else { throw SmokeFailure.failed("Parent breadcrumb missing") }
            parent.performClick(nil); try await waitForListing(browser)
            guard browser.session.history.current.url.path == root.path else { throw SmokeFailure.failed("Breadcrumb action failed") }
        }
        ExplorerStyle.preferences.setFontSize(oldSize, for: .bars)
        changeLanguage(oldLanguage)
        if let browser = controller { try await waitForListing(browser) }
    }

    private func testDisplaySettings(root: URL, arguments: [String]) async throws {
        guard let initial = controller else { throw SmokeFailure.failed("Missing display window") }
        guard ExplorerStyle.preferences.showFileExtensions else { throw SmokeFailure.failed("Extensions must be visible by default") }
        initial.filter.stringValue = "Roadmap.csv"
        initial.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: initial.filter))
        initial.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        initial.toggleFileExtensions(nil)
        guard initial.tableView(initial.table, typeSelectStringFor: nil, row: 0) == "Roadmap",
              initial.table.selectedRow == 0, initial.session.entries.contains(where: { $0.name == "Roadmap.csv" }) else {
            throw SmokeFailure.failed("Hiding extensions changed identity, selection or filtering")
        }
        showFontSettings(nil)
        func pickers(in view: NSView) -> [NSPopUpButton] {
            (view as? NSPopUpButton).map { [$0] } ?? view.subviews.flatMap { pickers(in: $0) }
        }
        guard let content = fontSettings?.window?.contentView else { throw SmokeFailure.failed("Missing font settings") }
        let sizes = [18, 16, 17, 18]
        for picker in pickers(in: content) {
            picker.selectItem(at: sizes[picker.tag] - 10)
            if let action = picker.action { NSApp.sendAction(action, to: picker.target, from: picker) }
        }
        changeLanguage(.german)
        guard let enlarged = controller, !ExplorerStyle.preferences.showFileExtensions,
              enlarged.tableView(enlarged.table, typeSelectStringFor: nil, row: 0) == "Roadmap",
              enlarged.table.rowHeight == 30, enlarged.tree.outline.rowHeight == 30,
              enlarged.table.tableColumns.last?.headerCell.alignment == .left,
              enlarged.table.tableColumns.allSatisfy({ $0.headerCell.lineBreakMode == .byTruncatingTail }),
              enlarged.table.menu?.font?.pointSize == 17,
              enlarged.address.font?.pointSize == 18 else { throw SmokeFailure.failed("Independent typography or language persistence failed") }
        if let index = arguments.firstIndex(of: "--preview"), arguments.indices.contains(index + 1) {
            let path = URL(fileURLWithPath: arguments[index + 1]).deletingPathExtension().path + "-fonts.png"
            enlarged.window?.makeKeyAndOrderFront(nil)
            enlarged.window?.makeFirstResponder(enlarged.table)
            // Unselected content makes typography visible in AppKit's offscreen cache,
            // which does not reliably capture the layer-backed selection background.
            enlarged.table.deselectAll(nil)
            try await Task.sleep(for: .milliseconds(100))
            guard let nameCell = enlarged.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? FileNameCell,
                  nameCell.label.stringValue == "Roadmap", nameCell.label.font?.pointSize == 16 else {
                throw SmokeFailure.failed("Visible filename did not adopt its font preference")
            }
            try enlarged.savePreview(to: URL(fileURLWithPath: path))
            // Exercise ellipsis with a long localized title, a narrow column, and its sort indicator.
            if let column = enlarged.table.tableColumns.first(where: { $0.identifier.rawValue == "modified" }) {
                let width = column.width, order = enlarged.table.sortDescriptors
                column.width = 75
                enlarged.table.sortDescriptors = [NSSortDescriptor(key: "modified", ascending: true)]
                enlarged.table.headerView?.needsDisplay = true
                let narrowPath = URL(fileURLWithPath: arguments[index + 1]).deletingPathExtension().path + "-columns.png"
                try enlarged.savePreview(to: URL(fileURLWithPath: narrowPath))
                column.width = width
                enlarged.table.sortDescriptors = order
            }
        }
        fontSettings?.close(); fontSettings = nil
        ExplorerStyle.preferences.resetFonts()
        ExplorerStyle.preferences.setShowFileExtensions(true)
        changeLanguage(.portuguese)
        guard let restored = controller else { throw SmokeFailure.failed("Missing restored display window") }
        restored.filter.stringValue = ""
        restored.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: restored.filter))
    }

    private func testFontShortcuts() throws {
        func sizes() -> [Double] { FontArea.allCases.map { ExplorerStyle.preferences.fontSize(for: $0) } }
        func key(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags) throws {
            guard let controller else { throw SmokeFailure.failed("Missing shortcut window") }
            controller.window?.makeKeyAndOrderFront(nil)
            try sendKey(characters, code: code, flags: flags, to: controller)
        }
        guard let original = controller else { throw SmokeFailure.failed("Missing font shortcut window") }
        let tab = original.workspace.activeTab?.id
        original.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let selection = original.table.selectedRowIndexes
        original.togglePreviewPane(nil)
        original.previewPaneWidth = 280
        original.focusAddress(nil)
        original.address.stringValue = "/draft/unfinished"
        (original.window?.firstResponder as? NSTextView)?.setSelectedRange(NSRange(location: 7, length: 3))
        try key("+", code: 24, flags: [.control, .shift])
        guard sizes() == [15, 15, 17, 15], let enlarged = controller,
              enlarged.workspace.activeTab?.id == tab, enlarged.table.selectedRowIndexes == selection,
              enlarged.previewPaneVisible, abs(enlarged.previewPaneWidth - 280) < 2,
              enlarged.address.stringValue == "/draft/unfinished",
              let editor = enlarged.window?.firstResponder as? NSTextView,
              editor.delegate as? NSTextField === enlarged.address,
              editor.selectedRange() == NSRange(location: 7, length: 3),
              enlarged.address.font?.pointSize == 15,
              enlarged.table.menu?.font?.pointSize == 17 else {
            throw SmokeFailure.failed("Control plus lost font step or presentation state")
        }
        try key("-", code: 27, flags: .control)
        guard sizes() == [14, 14, 16, 14] else { throw SmokeFailure.failed("Control minus did not restore sizes") }
        try key("=", code: 24, flags: .control)
        try key("+", code: 69, flags: [.control, .numericPad])
        guard sizes() == [16, 16, 18, 16] else { throw SmokeFailure.failed("Equals/keypad plus did not adjust fonts") }
        try key("-", code: 78, flags: [.control, .numericPad])
        guard sizes() == [15, 15, 17, 15] else { throw SmokeFailure.failed("Keypad minus did not adjust fonts") }
        controller?.window?.makeFirstResponder(controller?.table)
        try key("+", code: 24, flags: .command)
        try key("+", code: 24, flags: [.control, .option])
        guard sizes() == [15, 15, 17, 15] else { throw SmokeFailure.failed("Unrelated modifiers changed fonts") }
        ExplorerStyle.preferences.resetFonts()
        controller?.togglePreviewPane(nil)
        controller?.table.deselectAll(nil)
    }

    private func testFileCommandFocus() async throws {
        guard let browser = controller, let window = browser.window else { throw SmokeFailure.failed("Missing focus fixture") }
        try await waitForListing(browser)
        browser.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(browser.tree.outline)
        // With the tree focused, the file commands act on the tree's folder, never on the list's
        // retained selection (only Copy is sent here, so nothing in the fixture moves or is deleted).
        guard !browser.acceptsFileListCommands, browser.acceptsFileCommands,
              let treeFolder = browser.tree.selectedFolder?.entry.url,
              browser.pasteDestination(nil) == treeFolder,
              validateMenuItem(NSMenuItem(title: "Copy", action: #selector(copy(_:)), keyEquivalent: "c")) else {
            throw SmokeFailure.failed("Tree focus did not aim the file commands at the tree's folder")
        }
        try sendKey("c", code: 8, flags: .control, to: browser)
        try await waitForCondition("Control+C in the tree copies the tree's folder only") {
            !FileCommands.shared.isBusy && FileCommands.shared.pasteURLs == [treeFolder]
        }
        guard window.attachedSheet == nil else {
            throw SmokeFailure.failed("Tree keyboard command affected the file list")
        }
        browser.filter.stringValue = "focus fixture"
        for (text, code, flags) in [("f", UInt16(3), NSEvent.ModifierFlags.command), ("f", 3, .control), ("", 99, [])] {
            window.makeFirstResponder(browser.tree.outline)
            try sendKey(text, code: code, flags: flags, to: browser)
            guard let editor = window.firstResponder as? NSTextView, editor.delegate as? NSTextField === browser.filter,
                  editor.selectedRange().length == browser.filter.stringValue.utf16.count else {
                throw SmokeFailure.failed("Find shortcut failed to focus and select filter")
            }
        }
        browser.filter.stringValue = ""
        window.makeFirstResponder(browser.table)
        browser.table.deselectAll(nil)
        guard browser.acceptsFileListCommands else { throw SmokeFailure.failed("Returning focus did not enable file commands") }
    }

    private func testFileSharing(root: URL) async throws {
        guard let controller, let menu = controller.table.menu else { throw SmokeFailure.failed("Missing sharing menu") }
        let apk = root.appendingPathComponent("Compartilhar 日本語.apk")
        let payload = Data([0x50, 0x4b, 0x03, 0x04, 0, 1, 2, 255])
        try payload.write(to: apk)
        let entry = FileEntry(url: apk, name: apk.lastPathComponent, isDirectory: false)
        let folder = FileEntry(url: root.appendingPathComponent("Documents"), name: "Documents", isDirectory: true)
        let remote = FileEntry(url: RemoteLocation.url(connectionID: UUID(), key: "example.apk"), name: "example.apk", isDirectory: false)
        let originalSharing = controller.fileSharing
        var received: [[URL]] = []
        controller.fileSharing = FileSharingController { urls, _, view in
            precondition(view === controller.table)
            received.append(urls)
        }
        let clipboardChangeCount = NSPasteboard.general.changeCount
        defer {
            controller.fileSharing.closePicker()
            controller.fileSharing = originalSharing
            try? FileManager.default.removeItem(at: apk)
        }
        func share(_ entries: [FileEntry], enabled: Bool = true) async throws {
            controller.rebuildContextMenu(menu, entries: entries)
            guard let item = menu.items.first(where: { $0.action == #selector(ExplorerWindowController.shareFiles) }),
                  item.title == L10n.text("command.share"), controller.validateMenuItem(item) == enabled,
                  NSApp.sendAction(item.action!, to: item.target, from: item) else {
                throw SmokeFailure.failed("Contextual Share action or validation failed")
            }
            await controller.sharingTask?.value
        }
        try await share([entry])
        try await share([entry, folder])
        guard received == [[apk], [apk, folder.url]], try Data(contentsOf: apk) == payload else {
            throw SmokeFailure.failed("Share did not receive the original local files in order")
        }
        try await share([remote], enabled: false)
        try await share([entry, remote], enabled: false)
        guard received.count == 2 else { throw SmokeFailure.failed("Sharing a remote URL was allowed") }
        try FileManager.default.removeItem(at: apk)
        try await share([entry])
        guard received.count == 2, !controller.errorLabel.isHidden,
              controller.errorLabel.stringValue == L10n.text("share.unavailable"),
              NSPasteboard.general.changeCount == clipboardChangeCount else {
            throw SmokeFailure.failed("Sharing an unavailable file did not fail cleanly or changed the clipboard")
        }
        controller.errorLabel.isHidden = true
        // Open and cancel the actual native picker with a disposable fixture, without choosing a service.
        try payload.write(to: apk)
        controller.fileSharing = originalSharing
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { originalSharing.closePicker() }
        try await originalSharing.share([apk], relativeTo: controller.table.visibleRect, of: controller.table)
        try await Task.sleep(for: .milliseconds(1100))
        guard try Data(contentsOf: apk) == payload, NSPasteboard.general.changeCount == clipboardChangeCount else {
            throw SmokeFailure.failed("Opening/cancelling native sharing changed the file or clipboard")
        }
    }

    private func testLargeDirectory(root: URL) async throws {
        guard let browser = controller else { throw SmokeFailure.failed("Missing large-directory browser") }
        let folder = root.appendingPathComponent("LargeListing")
        var largestGap: Duration = .zero
        let heartbeat = Task { @MainActor in
            var last = ContinuousClock.now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                let now = ContinuousClock.now
                largestGap = max(largestGap, last.duration(to: now))
                last = now
            }
        }
        defer { heartbeat.cancel() }
        let started = ContinuousClock.now
        browser.navigate(.visit(folder)); try await waitForListing(browser)
        try await Task.sleep(for: .milliseconds(50))
        guard browser.table.numberOfRows == 10_000 else { throw SmokeFailure.failed("Large listing incomplete") }
        let elapsed = started.duration(to: .now)
        browser.filter.stringValue = "09999"
        browser.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: browser.filter))
        guard browser.table.numberOfRows == 1 else { throw SmokeFailure.failed("Large-folder filter failed") }
        browser.filter.stringValue = ""
        browser.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: browser.filter))
        try await Task.sleep(for: .milliseconds(40))
        heartbeat.cancel(); await heartbeat.value
        print("SMOKE METRIC: 10000 entries, load=\(elapsed), max main-thread interval=\(largestGap)")
        guard elapsed < .seconds(8), largestGap < .seconds(1) else { throw SmokeFailure.failed("Large-directory responsiveness budget exceeded") }
        browser.navigate(.visit(root)); try await waitForListing(browser)
        browser.navigate(.visit(folder))
        browser.navigate(.visit(root)); try await waitForListing(browser)
        try await Task.sleep(for: .milliseconds(250))
        guard browser.session.history.current.url.path == root.path,
              browser.session.entries.count < 100 else { throw SmokeFailure.failed("Cancelled large listing replaced current folder") }
    }

    private func testGitIntegration(root: URL, arguments: [String]) async throws {
        guard let browser = controller else { throw SmokeFailure.failed("Missing Git browser") }
        let parent = root.appendingPathComponent("GitFixtures")
        let repository = parent.appendingPathComponent("Git project")
        let worktree = parent.appendingPathComponent("Linked worktree")
        defer { try? Data("initial\n".utf8).write(to: repository.appendingPathComponent("clean.txt")) }
        func cell(_ name: String) throws -> FileNameCell {
            guard let row = (0..<browser.table.numberOfRows).first(where: {
                browser.tableView(browser.table, typeSelectStringFor: nil, row: $0) == name
            }), let cell = browser.table.view(atColumn: browser.table.column(withIdentifier: NSUserInterfaceItemIdentifier("name")), row: row, makeIfNecessary: true) as? FileNameCell else {
                throw SmokeFailure.failed("Missing Git fixture cell \(name)")
            }
            return cell
        }
        browser.navigate(.visit(parent)); try await waitForListing(browser)
        try await waitForCondition("Git root badges") {
            (try? cell("Git project").gitBadge.isHidden) == false && (try? cell("Linked worktree").gitBadge.isHidden) == false
        }
        let childMenu = NSMenu()
        let repoEntries = browser.session.entries.filter { $0.url.path == repository.path }
        browser.rebuildContextMenu(childMenu, entries: repoEntries)
        guard let action = childMenu.item(withTitle: "Git")?.submenu?.items.first,
              (action.representedObject as? GitSelection)?.root.path == repository.path else { throw SmokeFailure.failed("Missing child Git menu") }
        NSApp.sendAction(action.action!, to: action.target, from: action)
        try await waitForCondition("Git changes panel loaded") {
            NSApp.windows.contains { window in
                guard window.isVisible, window.windowController is GitReviewController,
                      let stack = window.contentView as? NSStackView else { return false }
                return stack.arrangedSubviews.compactMap { $0 as? NSPopUpButton }.first?.numberOfItems ?? 0 > 0
            }
        }
        browser.concealSecureFolders([repository])
        guard !NSApp.windows.contains(where: { $0.isVisible && $0.windowController is GitReviewController }) else {
            throw SmokeFailure.failed("Lock retained a Git review of the concealed repository")
        }
        browser.navigate(.visit(repository)); try await waitForListing(browser)
        try await waitForCondition("Git main branch snapshot") { browser.gitSnapshot?.branch == "main" }
        guard let snapshot = browser.gitSnapshot else { throw SmokeFailure.failed("Missing Git snapshot") }
        guard let tableMenu = browser.table.menu, let window = browser.window,
              let file = browser.session.entries.first(where: { $0.name == "modified.txt" }) else {
            throw SmokeFailure.failed("Missing file properties fixture")
        }
        browser.rebuildContextMenu(tableMenu, entries: [file])
        guard let properties = tableMenu.item(withTitle: L10n.text("command.properties")),
              let selector = properties.action else { throw SmokeFailure.failed("Missing file properties command") }
        NSApp.sendAction(selector, to: properties.target, from: properties)
        // Properties is a window of its own, not a sheet over the list.
        guard let fileProperties = FileCommands.shared.propertiesWindow, fileProperties.window?.isVisible == true,
              window.attachedSheet == nil else {
            throw SmokeFailure.failed("File properties window did not open")
        }
        let details = fileProperties.details.string
        guard details.contains(file.url.path), details.contains(L10n.text("column.modified")),
              details.contains(L10n.text("column.size")) else { throw SmokeFailure.failed("Incomplete file properties") }
        fileProperties.finish(PropertiesWindow.cancel)
        try await waitForCondition("file properties closed") { FileCommands.shared.propertiesWindow == nil }
        // A folder's size is added up while the window is open, and Escape closes the window.
        guard let folder = browser.session.entries.first(where: { $0.name == "Nested" }) else {
            throw SmokeFailure.failed("Missing folder properties fixture")
        }
        guard let folderTotal = DirectorySize.total(of: folder.url) else { throw SmokeFailure.failed("Folder size") }
        let folderBytes = folderTotal.bytes
        let folderContents = L10n.current.text("properties.contents_format",
            L10n.current.text("properties.files.\(L10n.current.pluralCategory(folderTotal.files))", L10n.current.number(folderTotal.files)),
            L10n.current.text("properties.folders.\(L10n.current.pluralCategory(folderTotal.folders))", L10n.current.number(folderTotal.folders)))
        browser.rebuildContextMenu(tableMenu, entries: [folder])
        guard let folderProperties = tableMenu.item(withTitle: L10n.text("command.properties")),
              let folderSelector = folderProperties.action else { throw SmokeFailure.failed("Missing folder properties command") }
        NSApp.sendAction(folderSelector, to: folderProperties.target, from: folderProperties)
        guard let folderWindow = FileCommands.shared.propertiesWindow, let folderPanel = folderWindow.window, folderPanel.isVisible else {
            throw SmokeFailure.failed("Folder properties window did not open")
        }
        try await waitForCondition("Folder size in properties") {
            let shown = folderWindow.details.string
            guard shown.contains(folder.url.path) else { return false }
            return shown.contains(L10n.text("column.size") + "\n" + L10n.current.bytes(folderBytes))
                && shown.contains(L10n.text("properties.contents") + "\n" + folderContents)
        }
        guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: folderPanel.windowNumber, context: nil, characters: "\u{1b}",
                                            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) else {
            throw SmokeFailure.failed("Escape event")
        }
        folderPanel.makeKeyAndOrderFront(nil)
        NSApp.postEvent(escape, atStart: false)
        try await waitForCondition("Escape closes properties") { FileCommands.shared.propertiesWindow == nil && !folderPanel.isVisible }
        let expected: [(String, GitStatusKind, Bool)] = [("clean.txt", .clean, false), ("modified.txt", .modified, false),
            ("staged.txt", .modified, false), ("new file.txt", .untracked, false), ("ignored.log", .ignored, false),
            ("conflict.txt", .conflicted, false), ("Nested", .modified, true), ("cache", .ignored, true), ("renamed 日本語.txt", .renamed, false)]
        for (name, kind, directory) in expected {
            guard snapshot.status(for: repository.appendingPathComponent(name), isDirectory: directory)?.kind == kind else {
                throw SmokeFailure.failed("Wrong Git state for \(name)")
            }
            let item = try cell(name)
            guard !item.gitBadge.isHidden, item.gitBadge.image != nil,
                  item.toolTip?.contains(L10n.text("git.status.\(kind.rawValue)")) == true else {
                throw SmokeFailure.failed("Missing localized Git decoration for \(name)")
            }
        }
        let outline = browser.tree.outline
        func expand(_ node: FolderNode) async throws {
            outline.expandItem(node)
            try await waitForCondition("Git tree expansion") { !node.loading && outline.isItemExpanded(node) }
        }
        guard let home = outline.item(atRow: 0) as? FolderNode else { throw SmokeFailure.failed("Missing Git tree home") }
        try await expand(home)
        guard let group = home.children?.first(where: { $0.url.path == parent.path }) else { throw SmokeFailure.failed("Missing Git tree fixtures") }
        try await expand(group)
        guard let repoNode = group.children?.first(where: { $0.url.path == repository.path }) else { throw SmokeFailure.failed("Missing repository tree node") }
        try await expand(repoNode)
        guard let nested = repoNode.children?.first(where: { $0.title == "Nested" }),
              let treeCell = outline.view(atColumn: 0, row: outline.row(forItem: nested), makeIfNecessary: true) as? FileNameCell,
              !treeCell.gitBadge.isHidden, treeCell.toolTip?.contains(L10n.text("git.status.modified")) == true else {
            throw SmokeFailure.failed("Missing aggregate Git state in tree")
        }
        guard browser.gitSummaryText.contains("main"), browser.gitSummaryText.contains(L10n.text("git.status.conflicted")) else {
            throw SmokeFailure.failed("Git branch or aggregate conflict missing from status bar")
        }
        if let index = arguments.firstIndex(of: "--preview"), arguments.indices.contains(index + 1) {
            let path = URL(fileURLWithPath: arguments[index + 1]).deletingPathExtension().path + "-git.png"
            try browser.savePreview(to: URL(fileURLWithPath: path))
        }
        try Data("fresh local modification\n".utf8).write(to: repository.appendingPathComponent("clean.txt"))
        browser.refresh(nil)
        try await waitForListing(browser)
        try await waitForCondition("Git F5 bypassed cache") { browser.gitSnapshot?.status(for: repository.appendingPathComponent("clean.txt"), isDirectory: false)?.kind == .modified }
        browser.navigate(.visit(worktree))
        guard browser.gitSnapshot == nil, browser.gitSummaryText.isEmpty else { throw SmokeFailure.failed("Git state survived pending navigation") }
        try await waitForListing(browser)
        try await waitForCondition("linked worktree branch") { browser.gitSnapshot?.branch == "feature/ui" }
        browser.navigate(.visit(root)); try await waitForListing(browser)
        guard browser.gitSnapshot == nil, browser.gitSummaryText.isEmpty else { throw SmokeFailure.failed("Git status leaked to unrelated folder") }
        // A deliberately late provider cannot decorate the next directory or a closed browser.
        let slow = GitBrowserState(inspect: { url, _ in
            if url == repository {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.35) { continuation.resume() }
                }
                return .repository(snapshot)
            }
            return .notRepository
        }, roots: { _ in [] })
        slow.update(directory: repository, entries: [])
        try await Task.sleep(for: .milliseconds(220))
        let heartbeat = ContinuousClock.now
        slow.update(directory: root, entries: [])
        try await Task.sleep(for: .milliseconds(20))
        guard heartbeat.duration(to: .now) < .milliseconds(250) else { throw SmokeFailure.failed("Git query blocked UI heartbeat") }
        try await Task.sleep(for: .milliseconds(400))
        guard slow.snapshot == nil else { throw SmokeFailure.failed("Late Git result replaced new folder") }
        slow.update(directory: repository, entries: [])
        try await Task.sleep(for: .milliseconds(220))
        slow.stop()
        try await Task.sleep(for: .milliseconds(400))
        guard slow.snapshot == nil, slow.result == nil else { throw SmokeFailure.failed("Git result survived stop") }
        try await testGitInApp(browser: browser, repository: repository)
    }

    /// The in-app path of the Git actions (the App Store version's, and the direct one's when chosen):
    /// request, preview with confirmation and result, all in sheets of the window, then the index.
    private func testGitInApp(browser: ExplorerWindowController, repository: URL) async throws {
        guard let window = browser.window, let git = GitStatusService.discoverExecutable() else { throw SmokeFailure.failed("Missing Git window or executable") }
        GitExecution.defaults.set(true, forKey: GitExecution.inAppKey)
        defer { GitExecution.defaults.removeObject(forKey: GitExecution.inAppKey) }
        let file = repository.appendingPathComponent("clean.txt")
        try Data("changed inside the app\n".utf8).write(to: file)
        func status() throws -> String {
            let process = Process(), out = Pipe()
            process.executableURL = git; process.arguments = ["status", "--porcelain", "--", "clean.txt"]
            process.currentDirectoryURL = repository; process.environment = GitScriptRunner.environment()
            process.standardOutput = out; process.standardError = FileHandle.nullDevice
            try process.run(); process.waitUntilExit()
            return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        defer {
            let reset = Process(); reset.executableURL = git; reset.arguments = ["reset", "-q", "--", "clean.txt"]
            reset.currentDirectoryURL = repository; reset.environment = GitScriptRunner.environment()
            try? reset.run(); reset.waitUntilExit()
        }
        guard try status().hasPrefix(" M"), let selection = GitSelection(root: repository, urls: [file]) else { throw SmokeFailure.failed("Git in-app fixture not modified") }
        func press(_ title: String, _ label: String, where condition: @escaping (NSWindow) -> Bool = { _ in true }) async throws {
            try await waitForCondition(label) {
                guard let sheet = window.attachedSheet, condition(sheet), let content = sheet.contentView else { return false }
                return self.descendants(of: content).contains { ($0 as? NSButton)?.title == title }
            }
            guard let content = window.attachedSheet?.contentView,
                  let button = descendants(of: content).compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) else { throw SmokeFailure.failed("Missing \(label) button") }
            button.performClick(nil)
            try await waitForCondition("\(label) closes") { window.attachedSheet?.contentView.map { !self.descendants(of: $0).contains { $0 === button } } ?? true }
        }
        browser.prepareGitOperation(.stage, selection: selection)
        try await press(L10n.text("git.continue"), "Git in-app request")
        try await press(L10n.text("git.confirm"), "Git in-app preview") { sheet in
            guard let content = sheet.contentView else { return false }
            return self.descendants(of: content).contains { ($0 as? NSTextView)?.string.contains("clean.txt") == true }
        }
        try await press(L10n.text("access.done"), "Git in-app result") { sheet in
            guard let content = sheet.contentView else { return false }
            return self.descendants(of: content).contains { ($0 as? NSTextField)?.stringValue == L10n.text("git.done") }
        }
        guard try status().hasPrefix("M ") else { throw SmokeFailure.failed("Git in-app stage did not reach the index") }
    }

    private func testFileTypeIcons(root: URL, arguments: [String]) async throws {
        guard let browser = controller else { throw SmokeFailure.failed("Missing icon browser") }
        let folder = root.appendingPathComponent("IconFixtures")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let names = ["01-PDF.pdf", "02-Video.mp4", "03-Audio.mp3", "04-Image.png", "05-Presentation.pptx", "06-Spreadsheet.xlsx", "07-Archive.rar", "08-Text.log", "09-Code.swift"]
        for name in names { try Data("icon fixture".utf8).write(to: folder.appendingPathComponent(name)) }
        let original = folder.appendingPathComponent(names[0])
        let alias = folder.appendingPathComponent("10-Alias.pdf")
        try URL.writeBookmarkData(original.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil), to: alias)
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("11-Link.pdf").path, withDestinationPath: original.path)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("12-Application.app"), withIntermediateDirectories: false)
        browser.navigate(.visit(folder)); try await waitForListing(browser)
        browser.window?.makeKeyAndOrderFront(nil)
        browser.table.deselectAll(nil)
        for entry in browser.session.entries {
            guard let row = (0..<browser.table.numberOfRows).first(where: {
                browser.tableView(browser.table, typeSelectStringFor: nil, row: $0)?.hasPrefix(String(entry.name.prefix(3))) == true
            }), let cell = browser.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? FileNameCell else {
                throw SmokeFailure.failed("Missing icon fixture cell")
            }
            cell.layoutSubtreeIfNeeded()
            guard cell.icon.image != nil, cell.icon.frame.width >= 22, cell.icon.frame.height >= 22,
                  cell.icon.frame.height <= browser.table.rowHeight,
                  cell.shortcutBadge.frame.width == 10, cell.shortcutBadge.frame.height == 10,
                  cell.shortcutBadge.isHidden == !(entry.isAlias || entry.isSymbolicLink) else {
                throw SmokeFailure.failed("File icon size or shortcut badge incorrect: \(entry.name), frame=\(cell.icon.frame), row=\(browser.table.rowHeight), badgeHidden=\(cell.shortcutBadge.isHidden), alias=\(entry.isAlias), link=\(entry.isSymbolicLink)")
            }
            if entry.isPackage { guard cell.icon.contentTintColor == nil else { throw SmokeFailure.failed("Application icon lost native colors") } }
            else {
                // Drawn icons carry their own colours: a tint would flatten them.
                let descriptor = FileTypeIcon.appearance(for: entry)
                guard NSImage(systemSymbolName: descriptor.symbol, accessibilityDescription: nil) != nil,
                      cell.icon.contentTintColor == nil else { throw SmokeFailure.failed("Missing file type icon") }
            }
        }
        guard browser.session.entries.first(where: { $0.url.lastPathComponent == "10-Alias.pdf" })?.isAlias == true else {
            throw SmokeFailure.failed("Finder alias badge was not based on file metadata")
        }
        if let index = arguments.firstIndex(of: "--preview"), arguments.indices.contains(index + 1) {
            try browser.savePreview(to: URL(fileURLWithPath: URL(fileURLWithPath: arguments[index + 1]).deletingPathExtension().path + "-icons.png"))
        }
        try FileManager.default.removeItem(at: folder)
        browser.navigate(.visit(root)); try await waitForListing(browser)
    }

    private func testMediaLoadingLifecycle(root: URL) async throws {
        try await waitForCondition("previous AV sessions retired") { MediaPlaybackSession.activeSessionCount == 0 }
        let url = root.appendingPathComponent("Media/03-Vídeo.mov")
        let entry = FileEntry(url: url, name: url.lastPathComponent, isDirectory: false)
        let offline = MediaViewerWindowController(availability: { _ in .needsDownload })
        offline.open(entries: [entry], selectedURL: url)
        try await waitForCondition("offline viewer message") { offline.message == L10n.text("media.needs_download") }
        guard offline.player == nil, MediaPlaybackSession.activeSessionCount == 0 else {
            throw SmokeFailure.failed("Offline media started an AV session")
        }
        offline.close()
        let delayedViewer = MediaViewerWindowController(availability: { url in
            Thread.sleep(forTimeInterval: 0.35)
            return .available(url)
        }, preparationTimeout: 0.05)
        delayedViewer.open(entries: [entry], selectedURL: url)
        try await waitForCondition("metadata deadline without waiting for IO") { delayedViewer.message == L10n.text("media.loading_timeout") }
        let closePending = ContinuousClock.now
        delayedViewer.close()
        try await Task.sleep(for: .milliseconds(20))
        guard closePending.duration(to: .now) < .milliseconds(250) else { throw SmokeFailure.failed("Closing metadata load blocked UI") }
        try await Task.sleep(for: .milliseconds(400))
        guard delayedViewer.player == nil, delayedViewer.window?.isVisible == false,
              MediaPlaybackSession.activeSessionCount == 0 else { throw SmokeFailure.failed("Late metadata load reopened a player") }
        let probes = (0..<3).map { _ in SmokePlaybackProbe() }
        var sessions: [MediaPlaybackSession] = []
        for (index, probe) in probes.enumerated() {
            guard let session = MediaPlaybackSession.start(url: url, timeout: index == 0 ? 0.05 : 5,
                loader: { _ in
                    await withCheckedContinuation { continuation in
                        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { continuation.resume(returning: false) }
                    }
                }, beforeRelease: {
                    probe.beginRelease()
                    Thread.sleep(forTimeInterval: 0.3)
                }, completion: { _, outcome in probe.record(outcome) }) else {
                throw SmokeFailure.failed("Could not allocate bounded AV fixture session")
            }
            sessions.append(session)
        }
        defer { for session in sessions { session.retireAfterDetachingUI() } }
        guard MediaPlaybackSession.start(url: url, completion: { _, _ in }) == nil else {
            throw SmokeFailure.failed("AV session limit admitted excess work")
        }
        // Give all three injected readers time to enter their asynchronous load.
        try await Task.sleep(for: .milliseconds(30))
        let closeStarted = ContinuousClock.now
        sessions[1].retireAfterDetachingUI(); sessions[2].retireAfterDetachingUI()
        try await Task.sleep(for: .milliseconds(20))
        guard closeStarted.duration(to: .now) < .milliseconds(250) else {
            throw SmokeFailure.failed("Cancelling slow AV blocked the UI")
        }
        try await waitForCondition("AV timeout delivered without waiting for reader") { probes[0].outcome == .timedOut }
        guard probes[1].outcome == .cancelled, probes[2].outcome == .cancelled,
              MediaPlaybackSession.activeSessionCount == 3 else { throw SmokeFailure.failed("AV cancellation released a still-loading slot early") }
        try await waitForCondition("AV background release barriers") { probes.allSatisfy { $0.releaseStarted } }
        let heartbeat = ContinuousClock.now
        // Repeated retirement also must not acquire a lock held during AV final release.
        for session in sessions { session.retireAfterDetachingUI() }
        try await Task.sleep(for: .milliseconds(20))
        guard heartbeat.duration(to: .now) < .milliseconds(250), probes.allSatisfy({ $0.releasedOffMain }) else {
            throw SmokeFailure.failed("AV teardown or ownership lock blocked main thread")
        }
        try await waitForCondition("bounded AV fixtures released") { MediaPlaybackSession.activeSessionCount == 0 }
        guard sessions.allSatisfy({ $0.hasFinishedRetirement }), probes.allSatisfy({ $0.callbackCount == 1 }) else {
            throw SmokeFailure.failed("AV session retained resources or completed twice")
        }
        controller?.window?.makeKeyAndOrderFront(nil)
    }

    private func testImageZoom(viewer: MediaViewerWindowController, folder: URL, entries: [FileEntry], image: URL) async throws {
        guard let window = viewer.window, let content = window.contentView,
              let viewport = descendants(of: content).first(where: { $0.accessibilityIdentifier() == "explorer.media.imageViewport" }) as? NSScrollView,
              let picture = descendants(of: viewport).first(where: { $0.accessibilityIdentifier() == "explorer.media.image" }) as? NSImageView,
              let actual = descendants(of: content).first(where: { $0.accessibilityIdentifier() == "explorer.media.zoom.actual" }) as? NSButton,
              let fit = descendants(of: content).first(where: { $0.accessibilityIdentifier() == "explorer.media.zoom.fit" }) as? NSButton else {
            throw SmokeFailure.failed("Missing zoom controls")
        }
        guard viewer.nativeResolutionAvailable, viewer.imageIsFit else { throw SmokeFailure.failed("Image did not open in native-capable Fit mode") }
        actual.performClick(nil)
        guard viewer.imageZoomFactor == 1, !viewer.imageIsFit,
              abs(viewer.renderedImageSize.width * viewer.imageBackingScale - viewer.sourcePixelSize.width) < 0.01,
              abs(viewer.renderedImageSize.height * viewer.imageBackingScale - viewer.sourcePixelSize.height) < 0.01 else {
            throw SmokeFailure.failed("Actual size is not one image pixel per screen pixel")
        }
        viewer.zoomIn()
        guard abs(viewer.imageZoomFactor - 1.25) < 0.001 else { throw SmokeFailure.failed("Zoom In failed") }
        viewer.zoomOut()
        guard viewer.imageZoomFactor == 1 else { throw SmokeFailure.failed("Zoom Out failed") }
        for _ in 0..<10 { viewer.zoomIn() }
        guard viewer.imageZoomFactor == 8, viewport.documentView!.frame.width > viewport.contentSize.width else {
            throw SmokeFailure.failed("Zoom limit or scrollable document failed")
        }
        viewport.contentView.scroll(to: NSPoint(x: 150, y: 100)); viewport.reflectScrolledClipView(viewport.contentView)
        func center() -> NSPoint {
            NSPoint(x: (viewport.contentView.bounds.midX - picture.frame.minX) / picture.frame.width,
                    y: (viewport.contentView.bounds.midY - picture.frame.minY) / picture.frame.height)
        }
        let anchor = center()
        viewer.zoomOut()
        guard abs(center().x - anchor.x) < 0.01, abs(center().y - anchor.y) < 0.01 else {
            throw SmokeFailure.failed("Zoom did not preserve viewed center")
        }
        // A mouse-down in an inactive macOS window only activates it. Establish focus
        // before testing drag delivery, even if another app became active during the smoke.
        NSApp.activate(ignoringOtherApps: true)
        try await waitForCondition("application active for image drag") { NSApp.isActive }
        // Activation can restore the browser's previous key window asynchronously.
        // Choose the media window after activation has completed.
        window.makeKeyAndOrderFront(nil)
        try await waitForCondition("image window active for drag") { window.isKeyWindow }
        // Dragging the image pans the scrollable document without consuming file-navigation keys.
        let start = viewport.convert(NSPoint(x: viewport.bounds.midX, y: viewport.bounds.midY), to: nil)
        let beforePan = viewport.contentView.bounds.origin
        for (type, point) in [(NSEvent.EventType.leftMouseDown, start), (.leftMouseDragged, NSPoint(x: start.x + 20, y: start.y)), (.leftMouseUp, NSPoint(x: start.x + 20, y: start.y))] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { throw SmokeFailure.failed("Cannot create image pan event") }
            NSApp.sendEvent(event)
        }
        guard viewport.contentView.bounds.origin.x < beforePan.x else { throw SmokeFailure.failed("Dragging did not pan image: before=\(beforePan), after=\(viewport.contentView.bounds.origin), windowKey=\(window.isKeyWindow), image=\(picture.frame), viewport=\(viewport.frame)") }
        let originalFrame = window.frame
        fit.performClick(nil)
        window.setContentSize(NSSize(width: 640, height: 440)); window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        guard viewer.imageIsFit, viewer.renderedImageSize.width <= viewport.contentSize.width + 1,
              viewer.renderedImageSize.height <= viewport.contentSize.height + 1 else { throw SmokeFailure.failed("Fit did not follow window resize") }
        actual.performClick(nil)
        window.setFrame(originalFrame, display: true); window.contentView?.layoutSubtreeIfNeeded()
        guard viewer.imageZoomFactor == 1 else { throw SmokeFailure.failed("Resize changed manual zoom") }
        let zoomFolder = folder.appendingPathComponent("Zoom")
        for (name, width, height, native) in [("full-resolution.png", 4101.0, 2.0, true), ("oriented.jpg", 20.0, 30.0, true), ("limited-preview.png", 17000.0, 2.0, false)] {
            let file = zoomFolder.appendingPathComponent(name)
            viewer.open(entries: [FileEntry(url: file, name: name, isDirectory: false)], selectedURL: file)
            try await waitForCondition("zoom fixture \(name)") { viewer.imageLoaded }
            guard viewer.sourcePixelSize == NSSize(width: width, height: height), viewer.nativeResolutionAvailable == native,
                  actual.isEnabled == native else { throw SmokeFailure.failed("Image dimensions, orientation, or native-resolution limit failed: \(name)") }
            if native {
                actual.performClick(nil)
                guard abs(viewer.renderedImageSize.width * viewer.imageBackingScale - width) < 0.01 else { throw SmokeFailure.failed("Full resolution was silently reduced") }
                let physicalOrigin = picture.convert(NSPoint.zero, to: nil)
                for coordinate in [physicalOrigin.x, physicalOrigin.y] {
                    let pixel = coordinate * viewer.imageBackingScale
                    guard abs(pixel - pixel.rounded()) < 0.01 else { throw SmokeFailure.failed("Actual-size image is not aligned to physical pixels") }
                }
            } else {
                let before = viewer.imageZoomFactor
                viewer.actualSize()
                guard viewer.imageZoomFactor == before, !viewer.imageResolutionMessage.isEmpty else {
                    throw SmokeFailure.failed("Reduced preview offered fake actual size")
                }
            }
        }
        viewer.open(entries: entries, selectedURL: image)
        try await waitForCondition("image restored after zoom") { viewer.imageLoaded }
        guard viewer.imageIsFit else { throw SmokeFailure.failed("New file did not reset image fit") }
    }

    private func testMediaViewer(root: URL, arguments: [String]) async throws {
        guard let browser = controller else { throw SmokeFailure.failed("Missing media browser") }
        let folder = root.appendingPathComponent("Media")
        let image = folder.appendingPathComponent("01-Imagem 日本語.png")
        let audio = folder.appendingPathComponent("02-Áudio.wav")
        let video = folder.appendingPathComponent("03-Vídeo.mov")
        browser.navigate(.visit(folder)); try await waitForListing(browser)
        browser.table.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        guard let row = (0..<browser.table.numberOfRows).first(where: {
            browser.tableView(browser.table, typeSelectStringFor: nil, row: $0)?.hasPrefix("01-") == true
        }) else { throw SmokeFailure.failed("Missing image fixture row") }
        browser.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        browser.window?.makeKeyAndOrderFront(nil); browser.window?.makeFirstResponder(browser.table)
        try sendKey("\r", code: 36, flags: [], to: browser)
        guard let viewer = mediaViewer, let window = viewer.window else { throw SmokeFailure.failed("Enter did not open media viewer") }
        defer { viewer.close() }
        try await waitForCondition("media image") { viewer.imageLoaded }
        try await testImageZoom(viewer: viewer, folder: folder, entries: browser.session.entries, image: image)
        guard viewer.currentURL == image, !viewer.canPrevious, viewer.canNext,
              window.isVisible, browser.window?.isVisible == true else { throw SmokeFailure.failed("Media order or separate window failed") }
        func key(_ code: UInt16, characters: String, flags: NSEvent.ModifierFlags = []) throws {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: code) else { throw SmokeFailure.failed("Cannot create media key") }
            NSApp.sendEvent(event)
        }
        try key(123, characters: "\u{F702}")
        guard viewer.currentURL == image else { throw SmokeFailure.failed("Previous wrapped at start") }
        if let index = arguments.firstIndex(of: "--preview"), arguments.indices.contains(index + 1), let content = window.contentView {
            let path = URL(fileURLWithPath: arguments[index + 1]).deletingPathExtension().path + "-media.png"
            content.layoutSubtreeIfNeeded(); content.displayIfNeeded()
            if let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                content.cacheDisplay(in: content.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
        }
        try key(124, characters: "\u{F703}")
        try await waitForCondition("audio ready") { viewer.currentURL == audio && viewer.playbackReady }
        guard let audioPlayer = viewer.player, audioPlayer.rate == 0 else { throw SmokeFailure.failed("Audio autoplayed") }
        audioPlayer.play()
        try await waitForCondition("audio advances") { audioPlayer.currentTime().seconds > 0.05 }
        audioPlayer.pause()
        guard let nativeView = window.contentView.flatMap({ descendants(of: $0).first { $0.accessibilityIdentifier() == "explorer.media.player" } }) else {
            throw SmokeFailure.failed("Missing native media controls")
        }
        let nativeFocus = descendants(of: nativeView).first { $0 is NSSlider && $0.acceptsFirstResponder } ?? nativeView
        guard window.makeFirstResponder(nativeFocus) else { throw SmokeFailure.failed("Cannot focus native playback controls") }
        try key(123, characters: "\u{F702}")
        guard viewer.currentURL == audio else { throw SmokeFailure.failed("File navigation stole native playback control keys") }
        viewer.focusNavigation()
        try key(121, characters: "\u{F72D}")
        try await waitForCondition("video ready") { viewer.currentURL == video && viewer.playbackReady }
        guard audioPlayer.currentItem == nil, audioPlayer.rate == 0, let videoPlayer = viewer.player,
              !viewer.canNext, videoPlayer.rate == 0 else { throw SmokeFailure.failed("Switch retained prior audio or autoplayed video") }
        let videoOutput = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        videoPlayer.currentItem?.add(videoOutput)
        videoPlayer.play()
        try await waitForCondition("video decoded frame") {
            videoPlayer.currentTime().seconds > 0.05 && videoOutput.hasNewPixelBuffer(forItemTime: videoPlayer.currentTime())
        }
        guard videoOutput.copyPixelBuffer(forItemTime: videoPlayer.currentTime(), itemTimeForDisplay: nil) != nil else {
            throw SmokeFailure.failed("Video failed to decode pixels")
        }
        videoPlayer.pause()
        videoPlayer.currentItem?.remove(videoOutput)
        try key(121, characters: "\u{F72D}")
        guard viewer.currentURL == video else { throw SmokeFailure.failed("Next wrapped at end") }
        try key(116, characters: "\u{F72C}")
        try await waitForCondition("previous audio") { viewer.currentURL == audio && viewer.playbackReady }
        guard videoPlayer.currentItem == nil, videoPlayer.rate == 0 else { throw SmokeFailure.failed("Video survived navigation") }
        try key(123, characters: "\u{F702}")
        try await waitForCondition("previous image") { viewer.currentURL == image && viewer.imageLoaded }
        guard let next = window.contentView.flatMap({ descendants(of: $0).first { $0.accessibilityIdentifier() == "explorer.media.next" } }) as? NSButton,
              let previous = window.contentView.flatMap({ descendants(of: $0).first { $0.accessibilityIdentifier() == "explorer.media.previous" } }) as? NSButton else {
            throw SmokeFailure.failed("Missing accessible navigation buttons")
        }
        next.performClick(nil)
        try await waitForCondition("next button audio") { viewer.currentURL == audio && viewer.playbackReady }
        let stablePlayer = viewer.player
        let language = L10n.preferences.selection
        changeLanguage(language == .german ? .english : .german)
        guard viewer.player === stablePlayer, window.isVisible, window.title.contains(L10n.text("media.title")),
              next.toolTip == L10n.text("media.next") else { throw SmokeFailure.failed("Language rebuild lost media or translations") }
        let font = ExplorerStyle.preferences.fontSize(for: .files)
        ExplorerStyle.preferences.setFontSize(font < 24 ? font + 1 : font - 1, for: .files)
        guard viewer.player === stablePlayer else { throw SmokeFailure.failed("Font rebuild replaced active player") }
        ExplorerStyle.preferences.setFontSize(font, for: .files)
        changeLanguage(language)
        try await Task.sleep(for: .milliseconds(100))
        window.makeKeyAndOrderFront(nil)
        // An editable control owns its arrow keys instead of navigating files.
        let text = NSTextField(string: "fixture text")
        text.frame = NSRect(x: 20, y: 20, width: 160, height: 24)
        window.contentView?.addSubview(text)
        window.makeFirstResponder(text); text.selectText(nil)
        try key(123, characters: "\u{F702}")
        guard viewer.currentURL == audio else { throw SmokeFailure.failed("Media navigation stole editing keys") }
        text.removeFromSuperview(); viewer.focusNavigation()
        previous.performClick(nil)
        try await waitForCondition("previous button image") { viewer.imageLoaded && viewer.currentURL == image }
        viewer.next(); viewer.next(); viewer.previous(); viewer.previous()
        try await waitForCondition("rapid final image") { viewer.imageLoaded && viewer.currentURL == image }
        try await Task.sleep(for: .milliseconds(200))
        guard viewer.player == nil else { throw SmokeFailure.failed("Late player appeared after rapid navigation") }
        let broken = folder.appendingPathComponent("broken.png")
        let brokenVideo = folder.appendingPathComponent("broken.mov")
        let missing = folder.appendingPathComponent("missing.wav")
        let alias = folder.appendingPathComponent("image-link.png")
        try Data("invalid media".utf8).write(to: broken)
        try Data("invalid media".utf8).write(to: brokenVideo)
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: image.path)
        defer { for url in [broken, brokenVideo, alias] { try? FileManager.default.removeItem(at: url) } }
        let fixtures = [broken, image, brokenVideo, missing, alias].map { FileEntry(url: $0, name: $0.lastPathComponent, isDirectory: false) }
        viewer.open(entries: fixtures, selectedURL: broken)
        try await waitForCondition("invalid image error") { viewer.message == L10n.text("media.unavailable") }
        viewer.next()
        try await waitForCondition("image after error") { viewer.imageLoaded }
        viewer.next()
        try await waitForCondition("invalid movie error") { viewer.message == L10n.text("media.unavailable") }
        viewer.next()
        try await waitForCondition("missing file error") { viewer.message == L10n.text("media.unavailable") }
        viewer.next()
        try await waitForCondition("symlink image") { viewer.currentURL == alias && viewer.imageLoaded }
        let audioEntry = FileEntry(url: audio, name: audio.lastPathComponent, isDirectory: false)
        viewer.open(entries: [audioEntry], selectedURL: audio)
        try await waitForCondition("audio for close") { viewer.playbackReady }
        let closingPlayer = viewer.player
        closingPlayer?.play()
        window.standardWindowButton(.closeButton)?.performClick(nil)
        guard !window.isVisible, viewer.player == nil, viewer.currentURL == nil,
              controller?.window?.isVisible == true else {
            throw SmokeFailure.failed("Closing viewer retained playback UI or closed browser")
        }
        try await waitForCondition("closed player released off main") { closingPlayer?.rate == 0 && closingPlayer?.currentItem == nil }
        viewer.open(entries: [audioEntry], selectedURL: audio)
        viewer.close()
        try await Task.sleep(for: .milliseconds(200))
        guard viewer.player == nil, !window.isVisible else { throw SmokeFailure.failed("Cancelled load reopened playback") }
        viewer.open(entries: [fixtures[1]], selectedURL: image)
        try await waitForCondition("image before Command-W") { viewer.imageLoaded }
        try key(13, characters: "w", flags: .command)
        guard !window.isVisible, controller?.workspace.activeTab != nil else { throw SmokeFailure.failed("Command-W closed browser tab instead of viewer") }
        guard let currentBrowser = controller else { throw SmokeFailure.failed("Browser lost after media") }
        currentBrowser.navigate(.visit(root)); try await waitForListing(currentBrowser)
        currentBrowser.window?.makeKeyAndOrderFront(nil)
        currentBrowser.window?.makeFirstResponder(currentBrowser.table)
    }

    private func checkDialog(_ dialog: NSWindow, named name: String, over main: NSWindow, visible: NSRect) throws {
        let expectedX = max(visible.minX, min(main.frame.midX - dialog.frame.width / 2, visible.maxX - dialog.frame.width))
        let expectedY = min(visible.maxY - dialog.frame.height, max(main.frame.midY - dialog.frame.height / 2, visible.minY))
        guard abs(dialog.frame.minX - expectedX) <= 2, abs(dialog.frame.minY - expectedY) <= 2 else {
            throw SmokeFailure.failed("\(name) origin \(dialog.frame.origin), expected \(expectedX), \(expectedY)")
        }
    }

    /// Check for Updates from the menu always answers: with nothing newer, or with GitHub out of
    /// reach, a message over the window says so (the Options show it in their own line, silently).
    private func testUpdateCheckAnnouncement(browser: ExplorerWindowController) async throws {
        guard let window = browser.window else { throw SmokeFailure.failed("No window for the update check") }
        let suite = "MyExplorer.UpdateSmoke.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { throw SmokeFailure.failed("No defaults for the update check") }
        defer { defaults.removePersistentDomain(forName: suite) }
        // The list behind (no release, or failing) while GitHub already names the latest release:
        // the update is offered all the same. A latest release that is not newer changes nothing.
        let installed = try UpdateInstaller.build(Bundle.main.bundleURL)
        for (code, latest) in [(200, (200, installed + 1)), (500, (200, installed + 1))] {
            SmokeGitHubReleases.status = code; SmokeGitHubReleases.latest = latest; SmokeGitHubReleases.asked = []
            let updater = GitHubUpdater(defaults: defaults, protocols: [SmokeGitHubReleases.self])
            updater.checkNow(from: window, announcing: true)
            try await waitForCondition("update offered from the latest release with the list at \(code)") { updater.prompt != nil && window.attachedSheet != nil }
            guard let offer = updater.prompt, offer.messageText.contains("9.9.9"), offer.messageText.contains(String(installed + 1)),
                  SmokeGitHubReleases.asked.contains(where: { $0.hasSuffix("/releases") }),
                  SmokeGitHubReleases.asked.contains(where: { $0.hasSuffix("/releases/latest") }) else {
                throw SmokeFailure.failed("Latest release not offered with the list at \(code): \(SmokeGitHubReleases.asked)")
            }
            updater.cancel()
            try await waitForCondition("update offer closed") { window.attachedSheet == nil }
        }
        for (code, key, quiet, latest) in [(200, "updates.current", false, nil), (500, "updates.failed", false, (500, 0)), (403, "updates.access", false, (403, 0)),
                                           (200, "updates.current", false, (200, installed)), (200, "updates.current", false, (500, 0)),
                                           (200, "updates.current", true, nil)] as [(Int, String, Bool, (Int, Int)?)] {
            SmokeGitHubReleases.status = code; SmokeGitHubReleases.latest = latest.map { (status: $0.0, build: $0.1) }
            let updater = GitHubUpdater(defaults: defaults, protocols: [SmokeGitHubReleases.self])
            updater.checkNow(from: window, announcing: !quiet)
            try await waitForCondition("update check \(code) answered") { updater.status == key }
            try await Task.sleep(nanoseconds: 300_000_000)
            if quiet {
                guard window.attachedSheet == nil, updater.announcement == nil else { throw SmokeFailure.failed("The Options' check showed a message") }
                continue
            }
            guard let alert = updater.announcement, let sheet = window.attachedSheet, sheet === alert.window,
                  alert.messageText == L10n.text(key), alert.informativeText.contains(String(try UpdateInstaller.build(Bundle.main.bundleURL))) else {
                throw SmokeFailure.failed("Update check \(code) said nothing: \(updater.status)")
            }
            window.endSheet(sheet)
            try await waitForCondition("update message closed") { window.attachedSheet == nil }
        }
    }

    private func testDialogPlacement(browser: ExplorerWindowController) async throws {
        guard let main = browser.window, let visible = main.screen?.visibleFrame else {
            throw SmokeFailure.failed("Missing Explorer display")
        }
        let original = main.frame
        defer { main.setFrame(original, display: false) }
        main.setFrame(NSRect(x: visible.minX + 10, y: visible.minY + 10, width: 780, height: 590), display: true)
        showFontSettings(nil)
        guard let fonts = fontSettings?.window else { throw SmokeFailure.failed("Missing font settings") }
        try self.checkDialog(fonts, named: "Font settings", over: main, visible: visible)
        fonts.close()
        main.setFrameOrigin(NSPoint(x: main.frame.minX + 45, y: main.frame.minY + 25))
        showFontSettings(nil)
        try self.checkDialog(fonts, named: "Reopened font settings", over: main, visible: visible)
        fonts.close()

        let alert = NSAlert()
        alert.messageText = "Dialog placement"
        alert.beginSheetModal(for: main) { _ in }
        try await Task.sleep(for: .milliseconds(450))
        defer { if alert.window.sheetParent != nil { main.endSheet(alert.window) } }
        try self.checkDialog(alert.window, named: "Sheet", over: main, visible: visible)
        main.endSheet(alert.window)
        try await Task.sleep(for: .milliseconds(350))

        let ocr = OCRWindowController()
        ocr.showWindow(nil)
        defer { ocr.close() }
        guard let secondary = ocr.window else { throw SmokeFailure.failed("Missing OCR window") }
        secondary.setFrame(NSRect(x: main.frame.minX + 130, y: main.frame.minY + 90,
                                  width: main.frame.width, height: main.frame.height), display: true)
        let save = NSSavePanel()
        save.beginSheetModal(for: secondary) { _ in }
        defer { if save.sheetParent != nil { save.cancel(nil) } }
        try await waitForCondition("OCR save sheet") { save.isVisible && secondary.attachedSheet === save }
        try await Task.sleep(for: .milliseconds(450))
        try self.checkDialog(save, named: "Save sheet on displaced OCR window", over: main, visible: visible)
        save.cancel(nil)
        try await waitForCondition("OCR sheet cancellation") { secondary.attachedSheet == nil }
        ocr.close()

        func checkModal(_ dialog: NSWindow, _ name: String, run: () -> NSApplication.ModalResponse) throws {
            var failure: Error?
            var inspected = false
            let timer = Timer(timeInterval: 0.4, repeats: false) { _ in
                MainActor.assumeIsolated {
                    inspected = true
                    do { try self.checkDialog(dialog, named: name, over: main, visible: visible) } catch { failure = error }
                    if let picker = dialog as? NSSavePanel { picker.cancel(nil) } else { NSApp.abortModal() }
                }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            defer { timer.invalidate() }
            _ = DialogPlacement.runModal(dialog, present: run)
            if let failure { throw failure }
            if !inspected { throw SmokeFailure.failed("Modal did not open") }
        }
        let modal = NSAlert()
        modal.messageText = "Dialog placement"
        try checkModal(modal.window, "Modal alert") { modal.runModal() }
        let picker = NSOpenPanel()
        try checkModal(picker, "Folder picker") { picker.runModal() }
        showAbout(nil)
        guard let about = NSApp.keyWindow, about !== main else { throw SmokeFailure.failed("Missing About panel") }
        try self.checkDialog(about, named: "About", over: main, visible: visible)
        about.close()
    }

    /// A forgotten master password (with a configuration of the test's own, never the real one).
    private func testForgottenMaster(root: URL) async throws {
        let fm = FileManager.default
        let base = root.appendingPathComponent("Recovery", isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        try fm.setAttributes([.groupOwnerAccountID: getegid()], ofItemAtPath: base.path)
        let service = SecureFolderService(directory: base.appendingPathComponent("Settings", isDirectory: true))
        let commands = SecureFolderCommands(service: service)
        try await service.configureMasterPassword(current: nil, new: "mestra antiga")
        var vaults: [URL] = []
        for name in ["Pasta A", "Pasta B"] {
            let folder = base.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            try fm.setAttributes([.groupOwnerAccountID: getegid()], ofItemAtPath: folder.path)
            try Data(name.utf8).write(to: folder.appendingPathComponent("nota.txt"))
            vaults.append(try await service.protect(folder, password: "senha " + name, masterPassword: "mestra antiga"))
        }
        defer { try? fm.removeItem(at: base) }
        let a = vaults[0], b = vaults[1]
        func opens(_ vault: URL, _ password: String) async throws {
            let mount = try await service.unlock(vault, password: password)
            guard fm.fileExists(atPath: mount.appendingPathComponent("nota.txt").path) else { throw SmokeFailure.failed("Opened without its file") }
            try await service.lock(vault)
        }
        var asked: [String] = []
        var answers: [(button: Int, values: [String])] = []
        commands.searchForSmoke = []
        commands.answerForSmoke = { title, fields, _ in
            asked.append(title + (fields.isEmpty ? "" : " " + fields.joined(separator: ",")))
            return answers.isEmpty ? (1, []) : answers.removeFirst()
        }
        func finish() async throws {
            try await waitForCondition("Forgotten master flow", timeout: .seconds(60)) { asked.last == "vault.rebind.done" || asked.last == "vault.error" }
            guard asked.last == "vault.rebind.done" else { throw SmokeFailure.failed("Recovery flow: \(asked) \(commands.messagesForSmoke)") }
        }

        // Forgotten: a new master; A bound with its password, B skipped.
        answers = [(0, []), (0, ["mestra nova", "mestra nova"]), (1, []), (0, []), (0, ["senha Pasta A"]), (1, [])]
        commands.forgotMaster()
        try await finish()
        guard asked.prefix(5) == ["vault.forgot.title", "vault.forgot.create vault.new,vault.confirm", "vault.rebind.title",
                                  "vault.rebind.title", "vault.rebind.type vault.folder_password"] else { throw SmokeFailure.failed("Recovery questions: \(asked)") }
        try await opens(a, "mestra nova")
        try await opens(b, "senha Pasta B")
        do { try await opens(b, "mestra nova"); throw SmokeFailure.failed("B opened by the new master before it was bound") } catch let failure as SmokeFailure { throw failure } catch {}
        guard await service.hasPreviousMaster else { throw SmokeFailure.failed("The old master was not kept") }

        // Later, the old master remembered: B bound with no folder password; the old master goes.
        asked = []
        answers = [(0, ["mestra nova"]), (0, []), (0, ["mestra antiga"])]
        commands.rebindFolders(nil)
        try await finish()
        try await opens(b, "mestra nova")
        guard !(await service.hasPreviousMaster), commands.messagesForSmoke.contains(L10n.format("vault.rebind.rebound_all", L10n.current.number(1))) else {
            throw SmokeFailure.failed("Old master: \(asked) \(commands.messagesForSmoke)")
        }

        // No folder anywhere: only the new password, and I Forgot reached from the master settings.
        let empty = SecureFolderService(directory: base.appendingPathComponent("Empty", isDirectory: true))
        try await empty.configureMasterPassword(current: nil, new: "esquecida")
        let alone = SecureFolderCommands(service: empty)
        alone.searchForSmoke = []
        asked = []
        answers = [(3, []), (0, []), (0, ["outra", "outra"])]
        alone.answerForSmoke = commands.answerForSmoke
        alone.configureMaster(nil)
        try await finish()
        guard asked == ["vault.master", "vault.forgot.title", "vault.forgot.create vault.new,vault.confirm", "vault.rebind.done"] else {
            throw SmokeFailure.failed("Forgot with no folders: \(asked)")
        }
        try await empty.configureMasterPassword(current: "outra", new: "mais uma")
    }

    private func testProtectFolderSetup(root: URL, browser: ExplorerWindowController) async throws {
        // Stands for the Keychain and the fingerprint; off until the Touch ID part of the test.
        let keys = SecureFolderKeyStoreFake()
        keys.isAvailable = false
        let service = SecureFolderService(directory: root.appendingPathComponent("VaultSettings"), keys: keys)
        let commands = SecureFolderCommands(service: service)
        let previous = browser.secureFolders
        browser.secureFolders = commands
        defer { browser.secureFolders = previous }
        let folder = root.appendingPathComponent("Selected folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        // /tmp fixtures inherit wheel. Use the account group for this user-owned folder.
        try FileManager.default.setAttributes([.groupOwnerAccountID: getegid()], ofItemAtPath: folder.path)
        let note = folder.appendingPathComponent("note")
        let contents = Data("disposable fixture".utf8)
        try contents.write(to: note)

        typealias Step = (title: String, values: [String], cancel: Bool)
        func selectProtect(_ steps: [Step], target: URL = folder) async throws {
            guard let menu = browser.table.menu else { throw SmokeFailure.failed("Missing file menu") }
            browser.rebuildContextMenu(menu, entries: [FileEntry(url: target, name: target.lastPathComponent, isDirectory: true)])
            guard let item = menu.item(withTitle: L10n.text("vault.protect")), let action = item.action else {
                throw SmokeFailure.failed("Missing Protect Folder")
            }
            var index = 0
            var rejectedWindow: NSWindow?
            var unexpected: String?
            let timer = Timer(timeInterval: 0.1, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard let view = NSApp.modalWindow?.contentView else { return }
                    let views = self.descendants(of: view)
                    let fields = views.compactMap { $0 as? NSSecureTextField }
                    let labels = views.compactMap { ($0 as? NSTextField)?.stringValue }
                    guard index < steps.count, labels.contains(L10n.text(steps[index].title)),
                          fields.count == steps[index].values.count else {
                        unexpected = "step \(index), fields \(fields.count), labels \(labels.filter { !$0.isEmpty && !steps.flatMap(\.values).contains($0) })"
                        NSApp.abortModal()
                        return
                    }
                    for field in fields {
                        guard let label = views.compactMap({ $0 as? NSTextField }).first(where: {
                            !$0.isEditable && $0.stringValue == field.accessibilityLabel()
                        }) else {
                            unexpected = "Missing password field label"
                            NSApp.abortModal()
                            return
                        }
                        let labelRect = label.convert(label.bounds, to: nil)
                        let fieldRect = field.convert(field.bounds, to: nil)
                        guard labelRect.height >= label.intrinsicContentSize.height,
                              labelRect.minY - fieldRect.maxY >= 6 else {
                            unexpected = "Password label compressed or too close to focus ring: \(labelRect), \(fieldRect)"
                            NSApp.abortModal()
                            return
                        }
                    }
                    if let previous = rejectedWindow {
                        guard previous === view.window,
                              fields.first?.stringValue == steps[index - 1].values.first,
                              views.contains(where: { ($0 as? NSTextField)?.stringValue == L10n.text("vault.mismatch") && !$0.isHiddenOrHasHiddenAncestor }) else {
                            unexpected = "Mismatch dismissed the form or lost the entered password"
                            NSApp.abortModal()
                            return
                        }
                        rejectedWindow = nil
                    }
                    let step = steps[index]
                    index += 1
                    for (field, value) in zip(fields, step.values) where field.stringValue != value { field.stringValue = value }
                    if !step.cancel, step.values.last?.isEmpty == true || step.values.suffix(2).first != step.values.last {
                        rejectedWindow = view.window
                    }
                    let key = step.cancel ? "dialog.cancel" : "dialog.confirm"
                    guard let button = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == L10n.text(key) }) else {
                        unexpected = "Missing password form button"
                        NSApp.abortModal()
                        return
                    }
                    button.performClick(nil)
                }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            defer { timer.invalidate() }
            guard NSApp.sendAction(action, to: item.target, from: item) else { throw SmokeFailure.failed("Protect Folder dispatch") }
            try await waitForCondition("Protect Folder completion") { commands.validateMenuItem(item) }
            guard unexpected == nil, index == steps.count else {
                throw SmokeFailure.failed("Protect Folder dialogs: \(unexpected ?? "completed \(index) of \(steps.count)")")
            }
        }

        try await selectProtect([("vault.master", ["", ""], false), ("vault.master", ["master", "different"], false),
                                 ("vault.master", ["", ""], true)])
        guard !(await service.hasMasterPassword), try Data(contentsOf: note) == contents else {
            throw SmokeFailure.failed("Cancelling master setup changed the fixture")
        }
        try await selectProtect([("vault.master", ["master", "different"], false), ("vault.master", ["master", "master"], false), ("vault.protect", ["folder", "folder"], false)])
        let otherFolder = root.appendingPathComponent("Another folder")
        try FileManager.default.createDirectory(at: otherFolder, withIntermediateDirectories: false)
        try await selectProtect([("vault.protect", ["", "", ""], true)], target: otherFolder)
        let vault = root.appendingPathComponent("Selected folder.myexplorervault")
        do {
            try await testFolderOpenedInPlace(root: root, browser: browser, commands: commands, service: service, keys: keys,
                                              vault: vault, contents: contents)
        } catch {
            try? await service.lockAll()
            throw error
        }
    }

    /// The protected folder as a folder: opened where it always was, one row, same tab.
    private func testFolderOpenedInPlace(root: URL, browser: ExplorerWindowController, commands: SecureFolderCommands,
                                         service: SecureFolderService, keys: SecureFolderKeyStoreFake, vault: URL, contents: Data) async throws {
        let fm = FileManager.default
        let folder = root.appendingPathComponent("Selected folder", isDirectory: true)
        // The test's own commands report to the windows as the app's do.
        commands.onChange = secureFolders.onChange
        commands.onConceal = secureFolders.onConceal
        commands.onRename = secureFolders.onRename
        commands.onUnlock = { [weak browser] url in browser?.navigate(.visit(url)) }
        let presence = FolderPresence.shared.isInsideLockedFolder
        FolderPresence.shared.isInsideLockedFolder = { [weak commands] in commands?.lockedPlace($0) != nil }
        defer { FolderPresence.shared.isInsideLockedFolder = presence }
        func same(_ a: URL, _ b: URL) -> Bool { a.explorerIdentity == b.explorerIdentity }
        func here() -> URL { browser.session.history.current.url }
        func row(_ name: String) -> FileEntry? { browser.session.entries.first { $0.url.lastPathComponent == name } }
        func show(_ url: URL) async throws {
            browser.navigate(.visit(url))
            try await waitForCondition("list at \(url.lastPathComponent)") { same(here(), url) && !browser.session.isLoading }
        }
        var asked: [String] = []
        func answer(_ password: String) {
            asked = []
            commands.messagesForSmoke = []
            commands.answerForSmoke = { title, fields, _ in asked.append(title); return (0, fields.map { _ in password }) }
        }

        // Locked: one row, the package under the folder's name, with nothing to navigate into.
        guard let tab = browser.workspace.activeID else { throw SmokeFailure.failed("No tab") }
        let tabs = browser.workspace.tabs.count
        try await show(root)
        guard let locked = row(vault.lastPathComponent), locked.isLockedSecureFolder, !locked.canNavigate,
              locked.displayName(showExtensions: true) == "Selected folder", row("Selected folder") == nil else {
            throw SmokeFailure.failed("A locked protected folder is not one row under its own name")
        }

        // Another item with the folder's name: nothing is mounted over it, and it is said.
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("mine".utf8).write(to: folder.appendingPathComponent("mine.txt"))
        answer("folder")
        browser.enterSecureFolder(vault)
        try await waitForCondition("refusal over an existing name", timeout: .seconds(60)) { asked.last == "vault.error" }
        guard asked == ["vault.unlock", "vault.error"], commands.messagesForSmoke.last == L10n.format("vault.name_taken", "Selected folder"),
              try Data(contentsOf: folder.appendingPathComponent("mine.txt")) == Data("mine".utf8), same(here(), root),
              SecureFolderMounts.shared.mountPoint(ofVault: vault) == nil else {
            throw SmokeFailure.failed("Opening over an existing folder: \(asked) \(commands.messagesForSmoke)")
        }
        try fm.removeItem(at: folder)

        // Opened from the password sheet of the window: mounted in its own place, same tab.
        commands.answerForSmoke = nil
        browser.enterSecureFolder(vault)
        try await waitForCondition("password sheet") { browser.window?.attachedSheet != nil }
        guard let sheet = browser.window?.attachedSheet?.contentView,
              let field = descendants(of: sheet).compactMap({ $0 as? NSSecureTextField }).first,
              let confirm = descendants(of: sheet).compactMap({ $0 as? NSButton }).first(where: { $0.title == L10n.text("dialog.confirm") }) else {
            throw SmokeFailure.failed("The password of a protected folder is not asked on a sheet of the window")
        }
        field.stringValue = "folder"
        confirm.performClick(nil)
        try await waitForCondition("folder opened in the same tab", timeout: .seconds(60)) {
            same(here(), folder) && !browser.session.isLoading && row("note") != nil
        }
        guard browser.workspace.activeID == tab, browser.workspace.tabs.count == tabs,
              try Data(contentsOf: folder.appendingPathComponent("note")) == contents,
              !fm.fileExists(atPath: folder.appendingPathComponent("Files").path),
              SecureFolderService.isInsideOpenFolder(folder.appendingPathComponent("note")) else {
            throw SmokeFailure.failed("The folder did not open in its own place, in the tab it was asked from")
        }

        // Open: one row, the folder itself; its package is not listed beside it.
        browser.navigate(.up)
        try await waitForCondition("folder above") { same(here(), root) && !browser.session.isLoading }
        guard let open = row("Selected folder"), open.isOpenSecureFolder, open.canNavigate, row(vault.lastPathComponent) == nil else {
            throw SmokeFailure.failed("An open protected folder is not one row: \(browser.session.entries.map(\.name))")
        }
        try await saveVaultPreview(browser, "open")
        let menu = NSMenu()
        browser.rebuildContextMenu(menu, entries: [open])
        guard menu.item(withTitle: L10n.text("vault.lock_one")) != nil, menu.item(withTitle: L10n.text("vault.unlock")) == nil,
              menu.item(withTitle: L10n.text("vault.protect")) == nil else {
            throw SmokeFailure.failed("Commands of an open protected folder")
        }

        // Entered again, by its row, by its package's address or by an address inside: nothing is asked.
        answer("wrong")
        browser.enterSecureFolder(vault)
        try await waitForCondition("entered again") { same(here(), folder) && !browser.session.isLoading }
        try await show(root)
        browser.navigate(.visit(vault))
        try await waitForCondition("package address") { same(here(), folder) && !browser.session.isLoading }
        guard asked.isEmpty, browser.workspace.tabs.count == tabs else { throw SmokeFailure.failed("Asked again while open: \(asked)") }

        // Whole, it is not copied, cut or deleted while open; the message says to lock it first.
        let files = FileCommands.shared
        files.claim(browser)
        files.errorsForSmoke = []
        files.trash([open])
        files.copy([open], cut: true)
        files.copy([open], cut: false)
        files.trash([FileEntry(url: root, name: root.lastPathComponent, isDirectory: true)])
        let refusals = files.errorsForSmoke ?? []
        files.errorsForSmoke = nil
        guard refusals == Array(repeating: L10n.format("vault.lock_first", "Selected folder"), count: 4),
              try Data(contentsOf: folder.appendingPathComponent("note")) == contents else {
            throw SmokeFailure.failed("An open protected folder was not refused whole: \(refusals)")
        }

        // Renamed while open: the folder and its package together, and the tab inside follows.
        let renamed = root.appendingPathComponent("Renamed folder", isDirectory: true)
        let renamedVault = root.appendingPathComponent("Renamed folder.myexplorervault", isDirectory: true)
        guard same(here(), folder) else { throw SmokeFailure.failed("Not inside the folder before renaming it") }
        files.rename(open, to: "Renamed folder")
        try await waitForCondition("renamed while open", timeout: .seconds(30)) {
            same(here(), renamed) && !browser.session.isLoading && row("note") != nil
        }
        guard fm.fileExists(atPath: renamedVault.path), !fm.fileExists(atPath: vault.path), !fm.fileExists(atPath: folder.path),
              try Data(contentsOf: renamed.appendingPathComponent("note")) == contents,
              !browser.session.history.back.contains(where: { same($0.url, folder) }),
              SecureFolderMounts.shared.mountPoint(ofVault: renamedVault) != nil else {
            throw SmokeFailure.failed("Rename of an open protected folder")
        }
        let picture = try await testOpenFolderAsAnyFolder(root: root, browser: browser, commands: commands, folder: renamed, vault: renamedVault)

        // A second tab inside by another path (a link), and a viewer on a file of the folder.
        let alias = root.appendingPathComponent("Link to unlocked folder")
        try fm.createSymbolicLink(at: alias, withDestinationURL: renamed)
        let linkedTab = browser.addTab(at: alias)
        try await waitForListing(browser)
        guard linkedTab.session.entries.contains(where: { $0.name == "note" }) else {
            throw SmokeFailure.failed("Missing secure file in linked tab")
        }
        linkedTab.filterQuery = "note"
        showOCR(root.appendingPathComponent("Example.pdf"))
        commands.onConceal?([renamed])
        guard browser.workspace.tabs.contains(where: { $0.id == linkedTab.id }), same(linkedTab.session.history.current.url, root),
              ocrViewer?.window?.isVisible == true else {
            throw SmokeFailure.failed("Lock kept a linked tab inside, or closed unrelated OCR")
        }
        showOCR(alias.appendingPathComponent("note"))
        commands.onConceal?([renamed])
        guard ocrViewer?.window?.isVisible == false else {
            throw SmokeFailure.failed("Lock retained OCR from a linked path")
        }
        browser.closeTab(id: linkedTab.id)
        try fm.removeItem(at: alias)

        // Locked from inside: the tab goes to the folder above, with the folder selected there,
        // and Back does not lead inside.
        guard let first = browser.workspace.tabs.first(where: { $0.id == tab }) else { throw SmokeFailure.failed("The tab was closed") }
        browser.selectTab(id: tab)
        try await show(renamed)
        commands.lock(renamedVault)
        try await waitForCondition("locked, tab in the folder above", timeout: .seconds(60)) {
            !fm.fileExists(atPath: renamed.path) && same(here(), root) && !browser.session.isLoading
                && browser.selectedListEntries.map(\.url.lastPathComponent) == [renamedVault.lastPathComponent]
        }
        guard browser.workspace.activeID == tab, browser.workspace.tabs.contains(where: { $0.id == first.id }),
              !first.session.history.back.contains(where: { same($0.url, renamed) || same($0.url, folder) }),
              first.session.history.forward.isEmpty, row("Renamed folder") == nil,
              row(renamedVault.lastPathComponent)?.isLockedSecureFolder == true,
              !SecureFolderService.isInsideOpenFolder(renamed) else {
            throw SmokeFailure.failed("Locking did not leave one locked row with the tab in the folder above")
        }
        try await saveVaultPreview(browser, "locked")
        try await testLockedFolderKeepsItsPlaces(root: root, browser: browser, commands: commands, folder: renamed, vault: renamedVault,
                                                 picture: picture)

        try await testComfortOfProtectedFolders(root: root, browser: browser, commands: commands, keys: keys, folder: renamed, vault: renamedVault)

        // An image of the versions before, with the content under "Files": moved to the root on
        // opening, the person's own "Files" inside kept.
        let direct = try await service.unlock(renamedVault, password: "folder")
        let legacy = direct.appendingPathComponent("Files", isDirectory: true)
        try fm.createDirectory(at: legacy, withIntermediateDirectories: false)
        try fm.moveItem(at: direct.appendingPathComponent("note"), to: legacy.appendingPathComponent("note"))
        try fm.createDirectory(at: legacy.appendingPathComponent("Files"), withIntermediateDirectories: false)
        try Data("inner".utf8).write(to: legacy.appendingPathComponent("Files/inner.txt"))
        try await service.lock(renamedVault)
        let slot = renamedVault.appendingPathComponent("credentials.json")
        guard var credentials = try JSONSerialization.jsonObject(with: Data(contentsOf: slot)) as? [String: Any],
              credentials.removeValue(forKey: "contentAtRoot") != nil else { throw SmokeFailure.failed("Credentials without the layout note") }
        try JSONSerialization.data(withJSONObject: credentials).write(to: slot, options: .atomic)
        answer("folder")
        // By an address inside the locked folder: the password is asked and the visit goes on.
        try await waitForCondition("known folders") { commands.lockedPlace(renamed.appendingPathComponent("Files")) != nil }
        browser.navigate(.visit(renamed.appendingPathComponent("Files", isDirectory: true)))
        try await waitForCondition("older image opened through an address inside", timeout: .seconds(60)) {
            same(here(), renamed.appendingPathComponent("Files")) && !browser.session.isLoading && row("inner.txt") != nil
        }
        guard asked == ["vault.unlock"], try Data(contentsOf: renamed.appendingPathComponent("note")) == contents,
              try Data(contentsOf: renamed.appendingPathComponent("Files/inner.txt")) == Data("inner".utf8),
              try fm.contentsOfDirectory(atPath: renamed.path).filter({ $0.hasPrefix(".myexplorer") }).isEmpty,
              (try JSONSerialization.jsonObject(with: Data(contentsOf: slot)) as? [String: Any])?["contentAtRoot"] as? Bool == true else {
            throw SmokeFailure.failed("Content of an older image did not move to the root: \(asked)")
        }

        // Locking while an alert is up, and while the password sheet of another folder is.
        commands.answerForSmoke = nil
        try await testLockDuringVaultAlert(commands: commands, mount: renamed, ordinaryFolder: root)
        try await waitForCondition("tab left the locked folder") { same(here(), root) && !browser.session.isLoading }
        try await waitForCondition("lock after the alert finished", timeout: .seconds(60)) { commands.validateMenuItem(NSMenuItem(title: "", action: #selector(SecureFolderCommands.configureMaster(_:)), keyEquivalent: "")) }
        try await waitForCondition("Lock All left one locked row") {
            !fm.fileExists(atPath: renamed.path) && row(renamedVault.lastPathComponent)?.isLockedSecureFolder == true && row("Renamed folder") == nil
        }
        browser.enterSecureFolder(renamedVault)
        try await waitForCondition("password sheet again") { browser.window?.attachedSheet != nil }
        commands.lockAll()
        try await waitForCondition("password sheet taken down by a lock") { browser.window?.attachedSheet == nil }
        try await waitForCondition("lock finished") { commands.validateMenuItem(NSMenuItem(title: "", action: #selector(SecureFolderCommands.configureMaster(_:)), keyEquivalent: "")) }
        guard !fm.fileExists(atPath: renamed.path) else { throw SmokeFailure.failed("A cancelled password sheet opened the folder") }

        // An interrupted run: what it left mounted is unmounted at launch, and the mount points it
        // noted are removed when empty, kept when not.
        let settings = root.appendingPathComponent("VaultSettings")
        var interrupted: SecureFolderService? = SecureFolderService(directory: settings)
        _ = try await interrupted?.unlock(renamedVault, password: "folder")
        guard try Data(contentsOf: renamed.appendingPathComponent("note")) == contents else { throw SmokeFailure.failed("Second run did not open the folder") }
        interrupted = nil
        let records = settings.appendingPathComponent("MountPoints")
        let empty = root.appendingPathComponent("Left empty", isDirectory: true), kept = root.appendingPathComponent("Left with content", isDirectory: true)
        for place in [empty, kept] {
            try fm.createDirectory(at: place, withIntermediateDirectories: false)
            let note = ["vault": place.path + ".myexplorervault", "mountPoint": place.path]
            try JSONSerialization.data(withJSONObject: note).write(to: records.appendingPathComponent(UUID().uuidString + ".json"))
        }
        try Data("mine".utf8).write(to: kept.appendingPathComponent("mine.txt"))
        let relaunched = SecureFolderCommands(service: SecureFolderService(directory: settings))
        relaunched.answerForSmoke = { _, _, _ in (0, []) }
        relaunched.observeSession()
        try await waitForCondition("cleanup at launch", timeout: .seconds(60)) {
            !fm.fileExists(atPath: renamed.path) && !fm.fileExists(atPath: empty.path)
                && ((try? fm.contentsOfDirectory(atPath: records.path))?.isEmpty ?? false)
        }
        guard try Data(contentsOf: kept.appendingPathComponent("mine.txt")) == Data("mine".utf8), fm.fileExists(atPath: renamedVault.path),
              !SecureFolderService.isInsideOpenFolder(renamed) else {
            throw SmokeFailure.failed("Cleanup at launch touched what was not an empty mount point")
        }
        try fm.removeItem(at: kept)
    }

    /// Phase 3 of docs/PROTECTED-FOLDERS.md, on a locked folder and leaving it locked: the lock
    /// button of the status bar, Touch ID (with a key store of the test's own: no Keychain, no
    /// system prompt), the idle lock on a clock of the test's own, and a folder in use by another
    /// process.
    private func testComfortOfProtectedFolders(root: URL, browser: ExplorerWindowController, commands: SecureFolderCommands,
                                               keys: SecureFolderKeyStoreFake, folder: URL, vault: URL) async throws {
        let fm = FileManager.default
        let name = folder.lastPathComponent
        func same(_ a: URL, _ b: URL) -> Bool { a.explorerIdentity == b.explorerIdentity }
        func here() -> URL { browser.session.history.current.url }
        func row(_ name: String) -> FileEntry? { browser.session.entries.first { $0.url.lastPathComponent == name } }
        func show(_ url: URL) async throws {
            browser.navigate(.visit(url))
            try await waitForCondition("list at \(url.lastPathComponent)") { same(here(), url) && !browser.session.isLoading }
        }
        func quiet() -> Bool {
            commands.validateMenuItem(NSMenuItem(title: "", action: #selector(SecureFolderCommands.configureMaster(_:)), keyEquivalent: ""))
        }
        func isOpen() -> Bool { SecureFolderMounts.shared.mountPoint(ofVault: vault) != nil }
        var asked: [String] = [], fields: [[String]] = [], buttons: [[String]] = []
        // What the Touch ID box is answered with ("on", "off", or left as it is), and whether a
        // folder in use is locked all the same.
        var box = "keep", force = false
        func answering() {
            asked = []; fields = []; buttons = []
            commands.messagesForSmoke = []
            commands.answerForSmoke = { title, asks, choices in
                asked.append(title); fields.append(asks); buttons.append(choices)
                switch title {
                case "vault.unlock": return (0, ["folder", box])
                case "vault.reset": return (0, ["master", "folder", "folder"])
                case "vault.in_use.title": return (force ? 0 : 1, [])
                default: return (0, [])
                }
            }
        }
        func enter() async throws {
            try await show(root)
            browser.enterSecureFolder(vault)
            try await waitForCondition("protected folder entered", timeout: .seconds(60)) {
                same(here(), folder) && !browser.session.isLoading && quiet()
            }
        }
        func locked(_ what: String) async throws {
            try await waitForCondition(what, timeout: .seconds(60)) {
                !fm.fileExists(atPath: folder.path) && !isOpen() && quiet() && same(here(), root) && !browser.session.isLoading
            }
        }
        func lock() async throws {
            commands.lock(vault)
            try await locked("protected folder locked")
        }
        let button = browser.vaultLock

        // No fingerprint on this Mac: the password prompt has no box. The status bar offers to
        // lock while the list shows the folder or a folder inside it, and only then.
        keys.isAvailable = false
        answering()
        try await show(root)
        guard button.isHidden, button.accessibilityIdentifier() == "explorer.vault.lock" else {
            throw SmokeFailure.failed("The lock button shows outside a protected folder")
        }
        try await enter()
        guard fields == [["vault.either"]], !button.isHidden, button.superview != nil,
              button.accessibilityLabel() == L10n.format("vault.lock_status", name) else {
            throw SmokeFailure.failed("Lock button of the status bar inside an open protected folder: \(fields) \(button.isHidden)")
        }
        let inner = folder.appendingPathComponent("Status bar", isDirectory: true)
        try fm.createDirectory(at: inner, withIntermediateDirectories: false)
        try await show(inner)
        guard !button.isHidden else { throw SmokeFailure.failed("The lock button hides in a folder inside the protected one") }
        try await show(root)
        guard button.isHidden else { throw SmokeFailure.failed("The lock button stays above the protected folder") }
        try await show(inner)
        button.performClick(nil)
        try await locked("locked from the status bar")
        guard button.isHidden, row(vault.lastPathComponent)?.isLockedSecureFolder == true else {
            throw SmokeFailure.failed("The status bar did not lock the folder shown")
        }

        // With fingerprints (the fake's), the sheet has the box, unchecked. Checked and the
        // password accepted, the folder's key is kept, and no fingerprint was asked for yet.
        keys.isAvailable = true
        commands.answerForSmoke = nil
        try await show(root)
        browser.enterSecureFolder(vault)
        try await waitForCondition("password sheet with the Touch ID box") { browser.window?.attachedSheet != nil }
        guard let sheet = browser.window?.attachedSheet?.contentView,
              let field = descendants(of: sheet).compactMap({ $0 as? NSSecureTextField }).first,
              let confirm = descendants(of: sheet).compactMap({ $0 as? NSButton }).first(where: { $0.title == L10n.text("dialog.confirm") }),
              let touch = descendants(of: sheet).compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityIdentifier() == "vault.touchID" }),
              touch.title == L10n.text("vault.touch_id"), touch.state == .off, !touch.isHiddenOrHasHiddenAncestor else {
            throw SmokeFailure.failed("The password sheet has no unchecked Touch ID box on a Mac with fingerprints")
        }
        touch.performClick(nil)
        field.stringValue = "folder"
        confirm.performClick(nil)
        try await waitForCondition("opened with the box checked", timeout: .seconds(60)) { same(here(), folder) && !browser.session.isLoading && quiet() }
        guard keys.keys.count == 1, keys.keys.values.first?.count == 32, keys.asked.isEmpty else {
            throw SmokeFailure.failed("Checking the box did not keep one key: \(keys.keys.count) \(keys.asked)")
        }
        answering()
        try await lock()

        // Next time the fingerprint opens it, and no password is asked.
        keys.finger = .accepted
        answering()
        try await enter()
        guard asked.isEmpty, keys.asked == [L10n.format("vault.touch_id.reason", name)],
              fm.fileExists(atPath: folder.appendingPathComponent("note").path) else {
            throw SmokeFailure.failed("The fingerprint did not open the folder by itself: \(asked) \(keys.asked)")
        }
        try await lock()

        // The fingerprint cancelled: the password prompt, with the box; unchecked, the key goes.
        keys.finger = .cancelled
        keys.asked = []
        box = "off"
        answering()
        try await enter()
        guard asked == ["vault.unlock"], fields == [["vault.either", "vault.touch_id"]], keys.asked.count == 1, keys.keys.isEmpty else {
            throw SmokeFailure.failed("A cancelled fingerprint, then the box unchecked: \(asked) \(fields) \(keys.keys.count)")
        }
        try await lock()

        // Kept again, the key goes when the folder's password is reset.
        box = "on"
        answering()
        try await enter()
        guard keys.keys.count == 1 else { throw SmokeFailure.failed("The box did not keep the key again") }
        try await lock()
        answering()
        commands.reset(vault)
        try await waitForCondition("password reset", timeout: .seconds(60)) { asked.contains("vault.reset") && quiet() }
        guard asked == ["vault.reset"], keys.keys.isEmpty else {
            throw SmokeFailure.failed("Resetting the password kept the key for the fingerprint: \(asked) \(commands.messagesForSmoke)")
        }
        keys.isAvailable = false
        keys.finger = .accepted
        box = "keep"

        // Options › General: never by default, and the choice is kept.
        showOptions(nil)
        guard let options = optionsSettings, options.idleLock.numberOfItems == SecureFolderIdleLock.choices.count,
              options.idleLock.indexOfSelectedItem == 0, options.idleLock.titleOfSelectedItem == L10n.text("options.idle_lock.never"),
              !options.idleLock.isHiddenOrHasHiddenAncestor, ExplorerStyle.browserPreferences.idleLockMinutes == 0 else {
            throw SmokeFailure.failed("Options has no idle lock set to never")
        }
        options.idleLock.selectItem(at: 2)
        _ = options.idleLock.sendAction(options.idleLock.action, to: options.idleLock.target)
        guard ExplorerStyle.browserPreferences.idleLockMinutes == 15 else { throw SmokeFailure.failed("The idle lock chosen in Options was not kept") }
        options.close()
        ExplorerStyle.browserPreferences.idleLockMinutes = 0
        defer { ExplorerStyle.browserPreferences.idleLockMinutes = 0 }

        // Idle lock, on the test's clock: never by default; with five minutes chosen, a click in
        // the app starts the count again, and five minutes with none lock the folder.
        var now: TimeInterval = 10_000
        let clock = commands.clock
        commands.clock = { now }
        defer { commands.clock = clock }
        commands.observeActivity()
        answering()
        try await enter()
        now += 100_000
        commands.checkIdle()
        guard isOpen(), quiet() else { throw SmokeFailure.failed("Idle lock fired while set to never") }
        ExplorerStyle.browserPreferences.idleLockMinutes = 5
        commands.noteActivity()
        now += 299
        commands.checkIdle()
        guard isOpen(), quiet() else { throw SmokeFailure.failed("Idle lock fired before its time") }
        guard let window = browser.window else { throw SmokeFailure.failed("No window") }
        for type in [NSEvent.EventType.otherMouseDown, .otherMouseUp] {
            guard let click = NSEvent.mouseEvent(with: type, location: NSPoint(x: 6, y: 6), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                throw SmokeFailure.failed("No click to post")
            }
            NSApp.postEvent(click, atStart: false)
        }
        try await waitForCondition("click noted as activity") { commands.lastActivity == now }
        now += 299
        commands.checkIdle()
        guard isOpen(), quiet() else { throw SmokeFailure.failed("A click in the app did not start the idle count again") }
        now += 2
        commands.checkIdle()
        try await locked("locked by the idle time")
        guard asked == ["vault.unlock"] else { throw SmokeFailure.failed("Idle lock asked: \(asked)") }
        ExplorerStyle.browserPreferences.idleLockMinutes = 0

        // What the app itself holds never keeps the folder open: with the Trash window watching
        // the folder's own Trash, it locks with no question.
        answering()
        try await enter()
        let trash = showTrash(browser)
        try await Task.sleep(for: .milliseconds(1200))
        asked = []
        try await lock()
        guard asked.isEmpty else { throw SmokeFailure.failed("The app's own Trash window kept the folder in use: \(asked) \(commands.messagesForSmoke)") }
        trash.close()

        // A file open in another process: said, with the way to lock all the same. Cancelled, the
        // folder stays open; accepted, it is locked.
        func hold() async throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
            process.arguments = ["-f", folder.appendingPathComponent("note").path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            try await Task.sleep(for: .milliseconds(800))
            guard process.isRunning else { throw SmokeFailure.failed("Could not hold a file of the folder open") }
            return process
        }
        func release(_ process: Process) { if process.isRunning { process.terminate() }; process.waitUntilExit() }
        answering()
        try await enter()
        var holder = try await hold()
        asked = []; buttons = []
        force = false
        button.performClick(nil)
        try await waitForCondition("folder in use said", timeout: .seconds(60)) { asked.contains("vault.in_use.title") && quiet() }
        try await waitForCondition("tab above the folder kept open") { same(here(), root) && !browser.session.isLoading && row(name) != nil }
        guard asked == ["vault.in_use.title"], buttons == [["vault.in_use.force", "dialog.cancel"]], isOpen(),
              fm.fileExists(atPath: folder.appendingPathComponent("note").path), row(name)?.isOpenSecureFolder == true else {
            release(holder)
            throw SmokeFailure.failed("A folder in use was not kept open after Cancel: \(asked) \(buttons)")
        }
        asked = []
        force = true
        commands.lock(vault)
        do { try await locked("locked all the same") } catch { release(holder); throw error }
        release(holder)
        guard asked == ["vault.in_use.title"] else { throw SmokeFailure.failed("Lock anyway: \(asked) \(commands.messagesForSmoke)") }

        // The screen locked: forced with no question.
        force = false
        answering()
        try await enter()
        holder = try await hold()
        asked = []
        commands.lockAll(reason: .screenLocked)
        do { try await locked("forced by the screen lock") } catch { release(holder); throw error }
        release(holder)
        guard asked.isEmpty else { throw SmokeFailure.failed("A lock by the screen asked: \(asked) \(commands.messagesForSmoke)") }
        commands.answerForSmoke = nil
    }

    private func showTrash(_ browser: ExplorerWindowController) -> TrashBrowserController { browser.showTrash() }

    /// The image files in this app's folder of caches: nothing decoded from a protected folder may
    /// add one.
    private func cachedPictureFiles() -> Set<String> {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
              let identifier = Bundle.main.bundleIdentifier,
              let files = FileManager.default.enumerator(at: caches.appendingPathComponent(identifier), includingPropertiesForKeys: nil) else { return [] }
        var found = Set<String>()
        for case let file as URL in files {
            guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? handle.close() }
            let head = [UInt8]((try? handle.read(upToCount: 12)) ?? Data())
            let picture = head.starts(with: [0x89, 0x50, 0x4E, 0x47]) || head.starts(with: [0xFF, 0xD8, 0xFF])
                || head.starts(with: [0x49, 0x49, 0x2A]) || head.starts(with: [0x4D, 0x4D, 0x00, 0x2A])
                || (head.count >= 8 && Array(head[4..<8]) == Array("ftyp".utf8))
            if picture { found.insert(file.path) }
        }
        return found
    }

    /// The items of the Trash the app lists that are inside `folder` (an open protected folder).
    private func trashed(inside folder: URL, _ entries: [TrashEntry]) -> [TrashEntry] {
        let place = SecureFolderMounts.plain(folder.resolvingSymlinksInPath().path) + "/"
        return entries.filter { SecureFolderMounts.plain($0.location.resolvingSymlinksInPath().path).hasPrefix(place) }
    }

    /// Inside an open protected folder everything is as in any folder of this Mac, and the
    /// folder's own row is a folder's row. Leaves a picture, two folders (a favorite and a recent
    /// one) and an item in the folder's Trash for `testLockedFolderKeepsItsPlaces`.
    private func testOpenFolderAsAnyFolder(root: URL, browser: ExplorerWindowController, commands: SecureFolderCommands,
                                           folder: URL, vault: URL) async throws -> FileEntry {
        let fm = FileManager.default, files = FileCommands.shared, shortcuts = ExplorerStyle.folderShortcuts
        func same(_ a: URL, _ b: URL) -> Bool { a.explorerIdentity == b.explorerIdentity }
        func here() -> URL { browser.session.history.current.url }
        func row(_ name: String) -> FileEntry? { browser.session.entries.first { $0.url.lastPathComponent == name } }
        func show(_ url: URL) async throws {
            browser.navigate(.visit(url))
            try await waitForCondition("list at \(url.lastPathComponent)") { same(here(), url) && !browser.session.isLoading }
        }
        func listed(_ names: String...) async throws {
            browser.navigate(.reload)
            try await waitForCondition("\(names) listed") { !browser.session.isLoading && names.allSatisfy { row($0) != nil } }
        }
        let photo = folder.appendingPathComponent("photo.png")
        let trips = folder.appendingPathComponent("Trips", isDirectory: true), bills = folder.appendingPathComponent("Bills", isDirectory: true)
        try fm.copyItem(at: root.appendingPathComponent("Preview.png"), to: photo)
        for place in [trips, bills] { try fm.createDirectory(at: place, withIntermediateDirectories: false) }
        try Data("ticket".utf8).write(to: trips.appendingPathComponent("ticket.txt"))
        try await show(folder)
        try await listed("photo.png", "Trips", "Bills", "note")

        // Pictures: shown small and in the preview, kept in memory, never written to disk.
        let picturesOnDisk = cachedPictureFiles()
        guard let picture = row("photo.png"), let note = row("note"), MediaKind.detect(picture) == .image else {
            throw SmokeFailure.failed("Missing picture inside the protected folder")
        }
        let thumbnail = await Thumbnails.shared.load(picture, kind: .image, edge: 96)
        let shown = await PreviewImageLoader.shared.prepare(picture, image: true, maximumEdge: 320)
        let looked = await PreviewImageLoader.shared.prepare(note, image: false, maximumEdge: 320)
        let kept = await PreviewImageLoader.shared.cachedItemCount
        guard thumbnail != nil, Thumbnails.shared.cached(picture, edge: 96) != nil, case .image = shown, case .quickLook = looked, kept > 0 else {
            throw SmokeFailure.failed("Pictures inside a protected folder are not shown: thumbnail \(thumbnail != nil), kept \(kept)")
        }
        guard cachedPictureFiles().subtracting(picturesOnDisk).isEmpty else {
            throw SmokeFailure.failed("A picture from a protected folder was written to the caches")
        }

        // Tags (on an item and on the folder itself), Group by and the view mode, all remembered.
        try FinderTags.change("Work", add: true, at: photo)
        try FinderTags.change("Private", add: true, at: folder)
        browser.setViewMode(.largeIcons)
        browser.setGrouping(.tags)
        try await waitForCondition("grouped by tag inside") {
            browser.listGroups.contains { $0.title == .literal("Work") && $0.count == 1 }
        }
        guard browser.viewMode == .largeIcons, ExplorerStyle.folderViewModes.mode(for: folder.explorerIdentity) == .largeIcons,
              ExplorerStyle.folderGroupings.grouping(for: folder.explorerIdentity) == .tags,
              try FinderTags.readDetailed(folder).map(\.name) == ["Private"] else {
            throw SmokeFailure.failed("View mode, grouping or tags inside a protected folder")
        }

        // Quick actions, permissions, Duplicate, Make Alias and favorites; Protect Folder stays out.
        let converted = folder.appendingPathComponent("photo.jpg")
        guard ImageQuickAction.jpeg.supports([picture]),
              QuickActionCommands.menu(for: [picture], in: browser.window)?.item(withTitle: L10n.text("quick.jpeg")) != nil else {
            throw SmokeFailure.failed("No quick actions inside a protected folder")
        }
        try await ImageQuickAction.jpeg.export([photo], to: converted)
        try ItemPermissions.inspect(photo).apply(accessBits: 0o600, to: photo)
        var info = stat()
        guard fm.fileExists(atPath: converted.path), lstat(photo.path, &info) == 0, info.st_mode & 0o777 == 0o600 else {
            throw SmokeFailure.failed("Quick action or permissions inside a protected folder")
        }
        let menu = NSMenu()
        browser.rebuildContextMenu(menu, entries: [picture])
        guard menu.item(withTitle: L10n.text("command.duplicate")) != nil, menu.item(withTitle: L10n.text("command.make_alias")) != nil,
              menu.item(withTitle: L10n.text("search.tags_edit")) != nil else {
            throw SmokeFailure.failed("Commands of a file inside a protected folder")
        }
        guard let tripsRow = row("Trips") else { throw SmokeFailure.failed("Missing folder inside") }
        browser.rebuildContextMenu(menu, entries: [tripsRow])
        guard menu.item(withTitle: L10n.text("favorites.add")) != nil, menu.item(withTitle: L10n.text("vault.protect")) == nil,
              browser.canKeepAsShortcut(trips), browser.canKeepAsShortcut(folder), !browser.canKeepAsShortcut(vault) else {
            throw SmokeFailure.failed("Favorites or Protect Folder inside a protected folder")
        }
        files.claim(browser)
        files.duplicate([picture])
        try await waitForCondition("duplicate inside", timeout: .seconds(30)) { !files.isBusy && fm.fileExists(atPath: folder.appendingPathComponent("photo (2).png").path) }

        // Deleted: to the Trash of the folder's own volume, listed with where it came from, its
        // name written nowhere else; Undo puts it back.
        let origins = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MyExplorer/TrashOrigins")
        let receipts = Set((try? fm.contentsOfDirectory(atPath: origins.path)) ?? [])
        files.answerForSmoke = { _ in .alertSecondButtonReturn }
        defer { files.answerForSmoke = nil }
        func delete() async throws {
            try await listed("photo.jpg")
            guard let doomed = row("photo.jpg") else { throw SmokeFailure.failed("Missing item to delete") }
            files.trash([doomed])
            try await waitForCondition("deleted inside", timeout: .seconds(30)) {
                !files.isBusy && files.undoKind == .trash && !fm.fileExists(atPath: converted.path)
            }
        }
        try await delete()
        var inTrash = trashed(inside: folder, try await TrashLibrary.shared.inventory().entries)
        guard inTrash.map(\.name) == ["photo.jpg"], inTrash[0].original.map({ same($0, converted) }) == true,
              Set((try? fm.contentsOfDirectory(atPath: origins.path)) ?? []) == receipts else {
            throw SmokeFailure.failed("Deleted inside a protected folder: in its Trash \(inTrash.map(\.name)), origin \(inTrash.first?.original != nil)")
        }
        files.undo()
        try await waitForCondition("Undo of a deletion inside", timeout: .seconds(30)) { !files.isBusy && fm.fileExists(atPath: converted.path) }
        inTrash = trashed(inside: folder, try await TrashLibrary.shared.inventory().entries)
        guard inTrash.isEmpty else { throw SmokeFailure.failed("Undo left the item in the protected folder's Trash") }
        try await delete()

        // A session saved from inside: the folder above, with the protected folder to select.
        try await show(bills)
        sessionPreferences.setRestoreTabs(true)
        saveSession()
        let saved = sessionPreferences.restorationPlan(fallback: root, availableConnectionIDs: []).map { $0.tabs[$0.activeIndex] }
        sessionPreferences.setRestoreTabs(false)
        guard let saved, same(saved.url, root), saved.selection == vault.lastPathComponent else {
            throw SmokeFailure.failed("A tab inside a protected folder was saved as \(saved?.url.path ?? "nothing"), selecting \(saved?.selection ?? "nothing")")
        }
        // A favorite and a recent folder inside.
        shortcuts.addFavorite(trips)
        guard shortcuts.isFavorite(trips), shortcuts.visibleRecents(exists: FolderShortcuts.folderExists).contains(where: { $0.lastPathComponent == "Bills" }) else {
            throw SmokeFailure.failed("Favorite or recent folder inside a protected folder not kept")
        }

        // Its own row: a drop and a paste go into it, and it can be a favorite and take tags.
        try await show(root)
        let rows = 0..<browser.numberOfRows(in: browser.table)
        guard let open = row(folder.lastPathComponent), open.isOpenSecureFolder,
              let target = rows.first(where: { browser.tableView(browser.table, typeSelectStringFor: nil, row: $0) == folder.lastPathComponent }),
              let notes = row("Notes.txt"), let roadmap = row("Roadmap.csv"), let tableMenu = browser.table.menu else {
            throw SmokeFailure.failed("Missing the open protected folder's row")
        }
        let board = NSPasteboard(name: .init("MyExplorer.VaultDropSmoke.\(UUID())"))
        defer { board.releaseGlobally() }
        board.writeObjects([notes.url as NSURL])
        let drop = SmokeDraggingInfo(pasteboard: board, window: browser.window)
        guard browser.tableView(browser.table, validateDrop: drop, proposedRow: target, proposedDropOperation: .on) == .copy,
              browser.tableView(browser.table, acceptDrop: drop, row: target, dropOperation: .on) else {
            throw SmokeFailure.failed("A drop on an open protected folder's row was refused")
        }
        try await waitForCondition("dropped into the protected folder", timeout: .seconds(30)) {
            !files.isBusy && fm.fileExists(atPath: folder.appendingPathComponent("Notes.txt").path)
        }
        await files.copy([roadmap], cut: false)?.value
        browser.rebuildContextMenu(tableMenu, entries: [open])
        guard let paste = tableMenu.item(withTitle: L10n.text("command.paste_files")), let action = paste.action,
              tableMenu.item(withTitle: L10n.text("favorites.add")) != nil, tableMenu.item(withTitle: L10n.text("search.tags_edit")) != nil,
              NSApp.sendAction(action, to: paste.target, from: paste) else {
            throw SmokeFailure.failed("Commands of an open protected folder's row")
        }
        try await waitForCondition("pasted into the protected folder", timeout: .seconds(30)) {
            !files.isBusy && fm.fileExists(atPath: folder.appendingPathComponent("Roadmap.csv").path)
        }
        guard fm.fileExists(atPath: notes.url.path), fm.fileExists(atPath: roadmap.url.path) else {
            throw SmokeFailure.failed("A copy into the protected folder took the originals")
        }
        try await show(folder)
        return picture
    }

    /// Locked, a protected folder keeps its places: favorites and recent folders inside stay
    /// (opening one asks the password and goes on), a saved tab reopens in the folder above, the
    /// tree has its one row, and what was deleted inside is listed again once the folder is open.
    private func testLockedFolderKeepsItsPlaces(root: URL, browser: ExplorerWindowController, commands: SecureFolderCommands,
                                                folder: URL, vault: URL, picture: FileEntry) async throws {
        let fm = FileManager.default, files = FileCommands.shared, shortcuts = ExplorerStyle.folderShortcuts
        let trips = folder.appendingPathComponent("Trips", isDirectory: true)
        func same(_ a: URL, _ b: URL) -> Bool { a.explorerIdentity == b.explorerIdentity }
        func here() -> URL { browser.session.history.current.url }
        func row(_ name: String) -> FileEntry? { browser.session.entries.first { $0.url.lastPathComponent == name } }
        var asked: [String] = []
        func answer(_ password: String?) {
            asked = []
            commands.answerForSmoke = { title, fields, _ in asked.append(title); return (password == nil ? 1 : 0, fields.map { _ in password ?? "" }) }
        }
        defer { commands.answerForSmoke = nil }
        func idle() async throws {
            try await waitForCondition("protected folders at rest", timeout: .seconds(60)) {
                commands.validateMenuItem(NSMenuItem(title: "", action: #selector(SecureFolderCommands.configureMaster(_:)), keyEquivalent: ""))
            }
        }
        func lock() async throws {
            try await idle()
            commands.lock(vault)
            try await waitForCondition("locked again", timeout: .seconds(60)) {
                !fm.fileExists(atPath: folder.path) && same(here(), root) && !browser.session.isLoading
                    && row(vault.lastPathComponent)?.isLockedSecureFolder == true
            }
            try await idle()
        }
        guard let tab = browser.workspace.activeID else { throw SmokeFailure.failed("No tab") }

        // Nothing decoded from the folder stays in memory, and its Trash is out of the list.
        try await waitForCondition("pictures forgotten on locking") { Thumbnails.shared.cached(picture, edge: 96) == nil }
        for _ in 0..<100 where await PreviewImageLoader.shared.cachedItemCount > 0 { try await Task.sleep(for: .milliseconds(20)) }
        guard await PreviewImageLoader.shared.cachedItemCount == 0,
              trashed(inside: folder, try await TrashLibrary.shared.inventory().entries).isEmpty else {
            throw SmokeFailure.failed("A locked protected folder left pictures in memory or items in the Trash list")
        }

        // The favorite and the recent folder inside are still there.
        try await waitForCondition("known folders") { commands.lockedPlace(trips) != nil }
        // (The favorite as it is kept, by its resolved path: /private/tmp for this fixture.)
        guard !fm.fileExists(atPath: trips.path), FolderPresence.shared.exists(trips),
              let favorite = shortcuts.favorites.first(where: { $0.lastPathComponent == "Trips" }), FolderPresence.shared.exists(favorite),
              shortcuts.visibleRecents(exists: FolderPresence.shared.exists).contains(where: { $0.lastPathComponent == "Bills" }) else {
            throw SmokeFailure.failed("Locking forgot a favorite or a recent folder inside the protected folder")
        }

        // The tab saved inside, at the next launch: the folder above, the folder selected, nothing asked.
        answer("wrong")
        let state = SessionTabState(url: root, selection: vault.lastPathComponent)
        let restored = browser.workspace.addTab(at: state.url, select: false, startLoading: false, restorationFallback: root,
                                                initialSelection: state.initialSelection)
        browser.selectTab(id: restored.id)
        try await waitForCondition("restored tab selects the locked folder") {
            same(here(), root) && !browser.session.isLoading
                && browser.selectedListEntries.map(\.url.lastPathComponent) == [vault.lastPathComponent]
        }
        guard asked.isEmpty, SecureFolderMounts.shared.mountPoint(ofVault: vault) == nil else {
            throw SmokeFailure.failed("Restoring a tab asked for the password: \(asked)")
        }
        browser.closeTab(id: restored.id)
        browser.selectTab(id: tab)
        try await waitForCondition("back in the first tab") { same(here(), root) && !browser.session.isLoading }

        // The tree: one row, locked. Clicked and the password cancelled, the selection goes back
        // to the folder the list shows.
        let outline = browser.tree.outline
        guard let treeRoot = (0..<outline.numberOfRows).compactMap({ outline.item(atRow: $0) as? FolderNode }).first(where: { same($0.url, root) }) else {
            throw SmokeFailure.failed("The fixture is not in the tree")
        }
        outline.expandItem(treeRoot)
        func protected() -> [FolderNode] { (treeRoot.children ?? []).filter { $0.secureFolder != nil } }
        func selected() -> FolderNode? { outline.item(atRow: outline.selectedRow) as? FolderNode }
        try await waitForCondition("tree lists the locked folder once") {
            protected().count == 1 && protected()[0].isLockedSecureFolder && protected()[0].title == folder.lastPathComponent
                && treeRoot.children?.contains { same($0.url, folder) } == false && outline.row(forItem: protected()[0]) >= 0
        }
        guard !outline.isExpandable(protected()[0]) else { throw SmokeFailure.failed("A locked protected folder can be expanded in the tree") }
        browser.syncTreeToOpenFolder()
        guard selected() === treeRoot else { throw SmokeFailure.failed("The tree does not follow the list") }
        answer(nil)
        outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: protected()[0])), byExtendingSelection: false)
        try await waitForCondition("cancelled password returns the tree's selection") { asked == ["vault.unlock"] && selected() === treeRoot }
        try await idle()
        guard same(here(), root), SecureFolderMounts.shared.mountPoint(ofVault: vault) == nil else {
            throw SmokeFailure.failed("A cancelled password in the tree moved the list or opened the folder")
        }

        // Clicked and opened: the list goes in, and the tree has the open folder's one row.
        answer("folder")
        outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: protected()[0])), byExtendingSelection: false)
        try await waitForCondition("opened from the tree", timeout: .seconds(60)) { same(here(), folder) && !browser.session.isLoading }
        try await waitForCondition("tree lists the open folder once") {
            protected().count == 1 && protected()[0].secureFolderOpen && same(protected()[0].url, folder) && selected() === protected()[0]
        }
        // As it was left: the view mode and the grouping of the folder.
        guard asked == ["vault.unlock"], browser.viewMode == .largeIcons, browser.folderGrouping == .tags else {
            throw SmokeFailure.failed("View mode or grouping not kept across locking: \(browser.viewMode) \(browser.folderGrouping), asked \(asked)")
        }

        // Its Trash is listed again, and Restore in the Trash window puts the item back.
        let trash = browser.showTrash()
        defer { trash.close() }
        try await waitForCondition("the protected folder's Trash listed again", timeout: .seconds(30)) {
            trash.isIdleForSmoke && self.trashed(inside: folder, trash.listedForSmoke).contains { $0.name == "photo.jpg" && $0.original != nil }
        }
        trash.putBackForSmoke { !self.trashed(inside: folder, [$0]).isEmpty }
        try await waitForCondition("restored from the protected folder's Trash", timeout: .seconds(30)) {
            !files.isBusy && trash.isIdleForSmoke && fm.fileExists(atPath: folder.appendingPathComponent("photo.jpg").path)
                && self.trashed(inside: folder, trash.listedForSmoke).isEmpty
        }
        try await lock()
        try await waitForCondition("tree lists the locked folder again") { protected().count == 1 && protected()[0].isLockedSecureFolder }
        try await waitForCondition("its Trash left the window") { trash.isIdleForSmoke && self.trashed(inside: folder, trash.listedForSmoke).isEmpty }

        // The favorite opened while its folder is locked: the password is asked and the visit goes on.
        answer("folder")
        browser.navigate(.visit(favorite))
        try await waitForCondition("favorite inside a locked folder opened", timeout: .seconds(60)) {
            here().lastPathComponent == "Trips" && !browser.session.isLoading && row("ticket.txt") != nil
        }
        guard asked == ["vault.unlock"] else { throw SmokeFailure.failed("A favorite inside a locked folder asked: \(asked)") }
        try await lock()
        shortcuts.removeFavorite(favorite)
        outline.collapseItem(treeRoot)
    }

    /// With --preview, the window as it lists a protected folder: its one row and its padlock.
    private func saveVaultPreview(_ browser: ExplorerWindowController, _ state: String) async throws {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--preview"), arguments.indices.contains(index + 1) else { return }
        try await Task.sleep(for: .milliseconds(300))
        let base = URL(fileURLWithPath: arguments[index + 1]).deletingPathExtension().path
        try browser.savePreview(to: URL(fileURLWithPath: base + "-" + state + ".png"))
    }

    private func testLockDuringVaultAlert(commands: SecureFolderCommands, mount: URL, ordinaryFolder: URL) async throws {
        var requested = false
        var deadline: Date?
        var abortedByTest = false
        let timer = Timer(timeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard NSApp.modalWindow != nil else { return }
                if !requested {
                    requested = true
                    deadline = Date().addingTimeInterval(3)
                    commands.lockAll()
                } else if let deadline, Date() > deadline {
                    abortedByTest = true
                    NSApp.abortModal()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        // This validation alert has no password fields. It must also yield to a lock.
        commands.unlock(ordinaryFolder)
        try await waitForCondition("vault detached while validation alert was open") {
            requested && !FileManager.default.fileExists(atPath: mount.appendingPathComponent("note").path)
        }
        guard !abortedByTest else { throw SmokeFailure.failed("Lock waited for the user to dismiss an alert") }
    }

    private func testTrashUndo(root: URL, browser: ExplorerWindowController) async throws {
        let folder = root.appendingPathComponent("Restore test")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appendingPathComponent("Restore-" + UUID().uuidString + ".txt")
        let original = Data("Deleted file".utf8), other = Data("New occupant".utf8)
        try original.write(to: file)
        browser.navigate(.visit(folder))
        try await waitForListing(browser)
        let commands = FileCommands.shared
        func choose(_ key: String) throws {
            guard let content = NSApp.windows.first(where: { $0.sheetParent is NSPanel })?.contentView,
                  let button = descendants(of: content).compactMap({ $0 as? NSButton }).first(where: { $0.title == L10n.text(key) }) else {
                throw SmokeFailure.failed("Missing decision button " + key)
            }
            button.performClick(nil)
        }
        let tree = browser.tree.outline
        guard let trashRow = (0..<tree.numberOfRows).first(where: {
            (tree.item(atRow: $0) as? FolderNode)?.url.scheme == "myexplorer-trash"
        }), let trashNode = tree.item(atRow: trashRow) else { throw SmokeFailure.failed("Missing Trash in sidebar") }
        func remove() async throws {
            try await waitForCondition("file listed for dragging") { browser.visibleEntries.contains { $0.name == file.lastPathComponent } }
            guard let row = (0..<browser.table.numberOfRows).first(where: { browser.entry(atRow: $0)?.name == file.lastPathComponent }),
                  let writer = browser.tableView(browser.table, pasteboardWriterForRow: row) else { throw SmokeFailure.failed("Missing drag source") }
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            guard board.writeObjects([writer]) else { throw SmokeFailure.failed("Missing dragged file") }
            let drag = SmokeDraggingInfo(pasteboard: board, window: browser.window, source: browser.table)
            let onItem = NSOutlineViewDropOnItemIndex
            guard browser.tree.outlineView(tree, validateDrop: drag, proposedItem: trashNode, proposedChildIndex: onItem) == .move,
                  browser.tree.outlineView(tree, acceptDrop: drag, item: trashNode, childIndex: onItem) else {
                throw SmokeFailure.failed("Sidebar Trash rejected the file")
            }
            try await waitForCondition("delete prompt") { commands.hasPendingDecision }
            try choose("command.delete")
            // The operation may not have started when the button returns, so wait for its result
            // rather than for the commands to be idle.
            do {
                try await waitForCondition("trash recorded") {
                    !commands.isBusy && commands.undoKind == .trash && !FileManager.default.fileExists(atPath: file.path)
                }
            } catch {
                throw SmokeFailure.failed("Delete did not record local Trash URL")
            }
        }
        func undo(_ modifier: NSEvent.ModifierFlags) throws {
            browser.window?.makeKeyAndOrderFront(nil)
            browser.window?.makeFirstResponder(browser.table)
            try sendKey("z", code: 6, flags: modifier, to: browser)
        }
        try await remove()
        try undo(.control)
        try await waitForCondition("Ctrl+Z restored") { !commands.isBusy }
        guard try Data(contentsOf: file) == original else { throw SmokeFailure.failed("Wrong restored contents") }
        try await remove()
        try other.write(to: file)
        try undo(.command)
        try await waitForCondition("restore conflict") { commands.hasPendingDecision }
        try choose("cloud.conflict.cancel")
        try await waitForCondition("cancel restore") { !commands.isBusy }
        guard try Data(contentsOf: file) == other, commands.undoKind == .trash else { throw SmokeFailure.failed("Cancel lost a file") }
        try undo(.command)
        try await waitForCondition("restore conflict retry") { commands.hasPendingDecision }
        try choose("cloud.conflict.keep_both")
        try await waitForCondition("restore both") { !commands.isBusy }
        let restored = folder.appendingPathComponent(file.deletingPathExtension().lastPathComponent + " (2).txt")
        guard try Data(contentsOf: restored) == original, try Data(contentsOf: file) == other, commands.undoKind == nil else {
            throw SmokeFailure.failed("Keep Both did not preserve both files")
        }

        // Exercise the sidebar and its independent permanent-delete confirmation using only this fixture.
        try await remove()
        tree.selectRowIndexes(IndexSet(integer: trashRow), byExtendingSelection: false)
        guard let trashWindow = NSApp.windows.first(where: { $0.isVisible && $0.title == L10n.text("trash.title") }) else {
            throw SmokeFailure.failed("Missing Trash window")
        }
        guard let content = trashWindow.contentView else { throw SmokeFailure.failed("Missing Trash content") }
        let controls = descendants(of: content)
        let buttons = controls.compactMap { $0 as? NSButton }
        guard let table = controls.compactMap({ $0 as? NSTableView }).first,
              let erase = buttons.first(where: { $0.title == L10n.text("trash.erase") }),
              let restore = buttons.first(where: { $0.title == L10n.text("trash.restore") }) else {
            throw SmokeFailure.failed("Missing Trash controls")
        }
        func fixtureRow() -> Int? {
            (0..<table.numberOfRows).first {
                (table.view(atColumn: 0, row: $0, makeIfNecessary: true) as? NSTextField)?.stringValue == file.lastPathComponent
            }
        }
        try await waitForCondition("Trash displays the deleted fixture") { fixtureRow() != nil }
        guard let row = fixtureRow() else { throw SmokeFailure.failed("Deleted fixture disappeared") }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        guard erase.isEnabled, restore.isEnabled else { throw SmokeFailure.failed("Missing Trash actions for known origin") }
        erase.performClick(nil)
        guard let sheet = trashWindow.attachedSheet, let sheetContent = sheet.contentView,
              let cancel = descendants(of: sheetContent).compactMap({ $0 as? NSButton }).first(where: { $0.title == L10n.text("dialog.cancel") }) else {
            throw SmokeFailure.failed("Permanent deletion did not ask for confirmation")
        }
        cancel.performClick(nil)
        try await waitForCondition("permanent deletion cancelled") { trashWindow.attachedSheet == nil && restore.isEnabled }
        restore.performClick(nil)
        try await waitForCondition("Trash restored fixture") { !commands.isBusy && FileManager.default.fileExists(atPath: file.path) }
        guard try Data(contentsOf: file) == other, commands.undoKind == nil else { throw SmokeFailure.failed("Unexpected restored item or undo history") }
        trashWindow.close()
    }

    private func testAddressClipboard(_ browser: ExplorerWindowController) async throws {
        let table = browser.table
        guard let row = (0..<table.numberOfRows).first(where: {
            let name = browser.tableView(table, typeSelectStringFor: nil, row: $0)
            return name == "Notes.txt" || name == "Notes"
        }) else { throw SmokeFailure.failed("Missing selected file for address clipboard test") }
        browser.window?.makeKeyAndOrderFront(nil)
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        guard let window = browser.window else { throw SmokeFailure.failed("Missing browser window") }
        window.makeFirstResponder(table)
        let point = browser.address.convert(NSPoint(x: browser.address.bounds.maxX - 14, y: browser.address.bounds.midY), to: nil)
        func clickAddress(count: Int = 1) throws {
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: count, pressure: 1) else { throw SmokeFailure.failed("Address click event") }
                return event
            }
            NSApp.postEvent(try event(.leftMouseUp), atStart: true)
            window.sendEvent(try event(.leftMouseDown))
        }
        try clickAddress()
        guard let editor = browser.address.currentEditor() as? NSTextView, browser.window?.firstResponder === editor else {
            throw SmokeFailure.failed("Address did not receive text focus")
        }
        guard !editor.string.isEmpty, editor.selectedRange() == NSRange(location: 0, length: (editor.string as NSString).length) else {
            throw SmokeFailure.failed("First click did not select the address")
        }
        try clickAddress(count: 2)
        guard editor.selectedRange().length == 0 else { throw SmokeFailure.failed("Second click did not place the caret") }
        let board = NSPasteboard.general
        let restore = try preserveClipboard(board)
        defer { restore() }
        let path = editor.string
        for flags: NSEvent.ModifierFlags in [.control, .command] {
            editor.string = path
            let text = path as NSString
            let cursor = NSRange(location: text.length, length: 0)
            editor.setSelectedRange(cursor)
            board.clearContents()
            try sendKey("c", code: 8, flags: flags, to: browser)
            guard board.string(forType: .string) == path, editor.selectedRange() == cursor else {
                throw SmokeFailure.failed("Address copy at insertion point failed for \(flags)")
            }
            let fullRange = NSRange(location: 0, length: text.length)
            editor.setSelectedRange(NSRange(location: text.length / 2, length: 0))
            try sendKey("a", code: 0, flags: flags, to: browser)
            guard editor.selectedRange() == fullRange, browser.window?.firstResponder === editor,
                  table.selectedRowIndexes == IndexSet(integer: row) else {
                throw SmokeFailure.failed("Address select all failed for \(flags): range \(editor.selectedRange()) of \(fullRange), responder \(String(describing: browser.window?.firstResponder)), rows \(table.selectedRowIndexes.count), active \(NSApp.isActive), key \(browser.window?.isKeyWindow == true)")
            }
            let selection = flags == .control ? fullRange : text.range(of: text.lastPathComponent, options: .backwards)
            guard selection.location != NSNotFound, selection.length > 0 else { throw SmokeFailure.failed("Missing address text") }
            editor.setSelectedRange(selection)
            board.clearContents()
            try sendKey("c", code: 8, flags: flags, to: browser)
            guard board.string(forType: .string) == text.substring(with: selection),
                  editor.string == path else { throw SmokeFailure.failed("Address copy failed for \(flags)") }
            board.clearContents()
            try sendKey("x", code: 7, flags: flags, to: browser)
            let cutText = text.substring(with: selection)
            guard board.string(forType: .string) == cutText,
                  editor.string == text.replacingCharacters(in: selection, with: ""),
                  table.selectedRowIndexes == IndexSet(integer: row) else {
                throw SmokeFailure.failed("Address cut failed for \(flags)")
            }
            let changeCount = board.changeCount
            try sendKey("x", code: 7, flags: flags, to: browser)
            guard board.changeCount == changeCount else { throw SmokeFailure.failed("Empty cut changed clipboard") }
            try sendKey("v", code: 9, flags: flags, to: browser)
            try await waitForCondition("paste cut address back") { editor.string == path }
            editor.setSelectedRange(selection)
            let replacement = "Pasta Açúcar 日本語"
            board.clearContents()
            board.setString(replacement, forType: .string)
            try sendKey("v", code: 9, flags: flags, to: browser)
            let expected = text.replacingCharacters(in: selection, with: replacement)
            try await waitForCondition("address editor to finish pasting") { editor.string == expected }
            guard table.selectedRowIndexes == IndexSet(integer: row), !FileCommands.shared.isBusy else {
                throw SmokeFailure.failed("Address paste affected the file list for \(flags)")
            }
        }
        editor.string = path
    }

    private func testAddressCompletion(root: URL, browser: ExplorerWindowController) async throws {
        try await testAddressLayers(root: root, browser: browser)
        try await testAddressClipboard(browser)
        browser.focusAddress(nil)
        guard let editor = browser.address.currentEditor() as? NSTextView else {
            throw SmokeFailure.failed("Address editor missing")
        }
        func type(_ value: String) {
            editor.insertText(value, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        }
        let currentAddress = CloudAccounts.shared.address(for: browser.session.history.current.url)
        func checkEscape(_ expected: String) throws {
            let location = browser.session.history.current.url
            try sendKey("\u{1b}", code: 53, flags: [], to: browser)
            guard !browser.addressSuggestions.isVisible, editor.string == expected,
                  browser.address.stringValue == expected, browser.window?.firstResponder === editor,
                  browser.session.history.current.url == location else {
                throw SmokeFailure.failed("Escape did not restore the current address in place")
            }
        }
        type("")
        try checkEscape(currentAddress)
        type("Down")
        try checkEscape(currentAddress)
        type("Doc")
        try await waitForCondition("address suggestions") { browser.addressSuggestions.isVisible }
        try sendKey("\t", code: 48, flags: [], to: browser)
        guard editor.string == "Documents/" else { throw SmokeFailure.failed("Tab completed the wrong path") }
        try await waitForCondition("nested suggestions") { browser.addressSuggestions.isVisible }
        try checkEscape(currentAddress)
        type("Documents/Pr")
        try await waitForCondition("nested prefix") { browser.addressSuggestions.isVisible }
        try sendKey("\u{f701}", code: 125, flags: [], to: browser)
        try sendKey("\r", code: 36, flags: [], to: browser)
        try await waitForListing(browser)
        guard browser.session.history.current.url.explorerIdentity == root.appendingPathComponent("Documents/Projects").explorerIdentity,
              !browser.addressSuggestions.isVisible else { throw SmokeFailure.failed("Enter did not open the selected folder") }
        browser.focusAddress(nil)
        type("../../Do")
        try checkEscape(CloudAccounts.shared.address(for: browser.session.history.current.url))
        type("../../Do")
        browser.window?.makeFirstResponder(browser.table)
        try await Task.sleep(for: .milliseconds(300))
        guard !browser.addressSuggestions.isVisible else { throw SmokeFailure.failed("Late suggestions after leaving address") }
    }

    /// The trail of folders and the path in text take turns in one place: never both at once.
    private func testAddressLayers(root: URL, browser: ExplorerWindowController) async throws {
        var wrong: [String] = []
        func check(_ when: String, editing: Bool? = nil) {
            let edits = browser.address.currentEditor() != nil, trail = !browser.breadcrumbs.isHidden
            let textShows = edits || browser.address.textColor != .clear
            if trail == textShows || editing.map({ $0 != edits }) == true {
                wrong.append("\(when): trail \(trail), text \(textShows), editing \(edits)")
            }
        }
        func type(_ value: String) throws {
            browser.focusAddress(nil)
            guard let editor = browser.address.currentEditor() as? NSTextView else { throw SmokeFailure.failed("Address editor missing") }
            editor.insertText(value, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        }
        browser.window?.makeFirstResponder(browser.table)
        check("the list has the keyboard", editing: false)
        browser.focusAddress(nil); check("focused", editing: true)
        browser.focusAddress(nil); check("focused again", editing: true)
        // Refused addresses: the field keeps the keyboard, for the text to be corrected.
        for text in ["bogus://nowhere", "", "   "] {
            try type(text)
            try sendKey("\r", code: 36, flags: [], to: browser)
            try await Task.sleep(for: .milliseconds(100))
            check("Return on \"\(text)\"")
            browser.window?.makeFirstResponder(browser.table)
            check("left after \"\(text)\"", editing: false)
        }
        try type(root.appendingPathComponent("not-there").path)
        try sendKey("\r", code: 36, flags: [], to: browser)
        try await waitForCondition("missing folder") { !browser.session.isLoading }
        check("Return on a missing folder")
        browser.navigate(.visit(root)); try await waitForListing(browser)
        // While the path is edited: another tab, a folder opened, the window losing the keyboard.
        browser.focusAddress(nil)
        guard let first = browser.workspace.activeTab?.id else { throw SmokeFailure.failed("No active tab") }
        let added = browser.addTab(at: root.appendingPathComponent("Documents"))
        try await waitForListing(browser); check("new tab while editing")
        browser.focusAddress(nil)
        browser.selectTab(id: first)
        check("other tab while editing")
        browser.closeTab(id: added.id)
        browser.focusAddress(nil)
        browser.navigate(.visit(root.appendingPathComponent("Documents"))); try await waitForListing(browser)
        check("folder opened while editing")
        browser.navigate(.visit(root)); try await waitForListing(browser)
        browser.focusAddress(nil)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: browser.window)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: browser.window)
        check("window left and came back")
        try sendKey("\u{1b}", code: 53, flags: [], to: browser); check("Escape")
        browser.address.abortEditing(); check("editing aborted")
        browser.window?.makeFirstResponder(browser.table); check("back to the list", editing: false)
        guard wrong.isEmpty else { throw SmokeFailure.failed("Address layers:\n" + wrong.joined(separator: "\n")) }
    }

    /// A ZIP of the folder works as a folder: in the tree, in the list and for the file commands.
    private func testZipBrowsing(root: URL, browser: ExplorerWindowController) async throws {
        let fm = FileManager.default, commands = FileCommands.shared
        let place = root.appendingPathComponent("ZipBrowsing", isDirectory: true)
        try fm.createDirectory(at: place.appendingPathComponent("Pasta ação/sub"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: place) }
        try Data("um".utf8).write(to: place.appendingPathComponent("um.txt"))
        try Data("dois".utf8).write(to: place.appendingPathComponent("Pasta ação/sub/dois.txt"))
        let zip = place.appendingPathComponent("Pacote.zip")
        _ = try await ArchiveService().compress(urls: [place.appendingPathComponent("um.txt"), place.appendingPathComponent("Pasta ação")], to: zip)
        var answers: [NSApplication.ModalResponse] = []
        commands.errorsForSmoke = []; commands.askedForSmoke = []
        commands.answerForSmoke = { _ in answers.isEmpty ? .alertFirstButtonReturn : answers.removeFirst() }
        defer { commands.answerForSmoke = nil; commands.errorsForSmoke = nil }
        func names() -> [String] { browser.visibleEntries.map(\.name).sorted() }
        func inside(_ key: String = "") -> URL { ArchiveLocation(archive: zip, key: key).url }
        func fail(_ what: String) -> SmokeFailure {
            .failed("ZIP \(what): \(names()), errors \(commands.errorsForSmoke ?? []), asked \(commands.askedForSmoke), message \(browser.session.errorMessage ?? "")")
        }
        func settled(_ what: String, _ expected: [String]) async throws {
            do { try await waitForCondition("ZIP \(what)") { !commands.isBusy && !browser.session.isLoading && names() == expected.sorted() } }
            catch { throw fail(what) }
        }
        func select(_ name: String) throws {
            browser.window?.makeFirstResponder(browser.table)
            guard let index = browser.visibleEntries.firstIndex(where: { $0.name == name }) else { throw fail("has no \(name)") }
            browser.selectEntries(IndexSet(integer: index))
        }

        let expands = ExplorerStyle.browserPreferences.expandTreeToOpenFolder
        ExplorerStyle.browserPreferences.expandTreeToOpenFolder = true
        defer { ExplorerStyle.browserPreferences.expandTreeToOpenFolder = expands }
        // Opened from the list, as a double click does; the tree shows it under its folder.
        browser.navigate(.visit(place)); try await waitForListing(browser)
        commands.claim(browser)
        try select("Pacote.zip")
        browser.openSelected(nil)
        try await settled("opened", ["um.txt", "Pasta ação"])
        guard browser.session.history.current.url == inside(), browser.address.stringValue == zip.path,
              browser.window?.title.contains("Pacote.zip") == true else { throw fail("address \(browser.address.stringValue)") }
        try await waitForCondition("ZIP selected in the tree") { browser.tree.selectedFolder?.entry.url.explorerListedIdentity == zip.explorerIdentity }
        guard let node = browser.tree.outline.item(atRow: browser.tree.outline.selectedRow) as? FolderNode, node.title == "Pacote.zip",
              browser.tree.outline.isExpandable(node) else { throw fail("node in the tree") }
        browser.tree.outline.expandItem(node)
        try await waitForCondition("folders of the ZIP in the tree") { node.children?.map(\.title) == ["Pasta ação"] }

        // Paste in through the clipboard, with the list showing it by itself.
        let restore = try preserveClipboard(NSPasteboard.general)
        defer { restore() }
        let coming = root.appendingPathComponent("ZipComing", isDirectory: true)
        try fm.createDirectory(at: coming, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: coming) }
        let three = coming.appendingPathComponent("tres.txt")
        try Data("três".utf8).write(to: three)
        commands.copy([FileEntry(url: three, name: "tres.txt", isDirectory: false)], cut: false)
        browser.pasteFiles(nil)
        try await settled("paste", ["um.txt", "Pasta ação", "tres.txt"])
        // Again, replaced.
        try Data("três de novo".utf8).write(to: three)
        answers = [.alertFirstButtonReturn]
        commands.transfer([three], to: inside(), move: false)
        try await settled("replace", ["um.txt", "Pasta ação", "tres.txt"])
        var opened: URL?
        commands.openedCopyForSmoke = { opened = $0 }
        defer { commands.openedCopyForSmoke = nil }
        try select("tres.txt")
        browser.openSelected(nil)
        try await waitForCondition("ZIP copy opened") { opened != nil }
        guard let opened, try String(contentsOf: opened, encoding: .utf8) == "três de novo" else { throw fail("opened copy") }
        func offered(_ what: String, _ saved: String, as app: () -> Void = { NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp) }) async throws {
            commands.askedForSmoke = []
            try Data(saved.utf8).write(to: opened, options: .atomic)
            app()
            try await waitForCondition("ZIP \(what)") { !commands.askedForSmoke.isEmpty && !commands.isBusy }
            guard commands.askedForSmoke == [L10n.format("zip.update.question", "tres.txt", "Pacote.zip") + "\n" + L10n.text("zip.update.note")] else { throw fail(what) }
        }
        func held() async throws -> String {
            let copy = root.appendingPathComponent("ZipHeld-" + UUID().uuidString)
            defer { try? fm.removeItem(at: copy) }
            try await ArchiveFileSystem(archive: zip).download("tres.txt", to: copy, progress: nil)
            return try String(contentsOf: copy, encoding: .utf8)
        }
        // Saved in its app: offered on coming back, and written. Undo takes it back.
        answers = [.alertFirstButtonReturn]
        try await offered("update offered", "três editado")
        guard try await held() == "três editado", commands.undoKind == .change else { throw fail("update") }
        commands.undo(); try await settled("Undo of the update", ["um.txt", "Pasta ação", "tres.txt"])
        guard try await held() == "três de novo" else { throw fail("Undo of the update") }
        // Declined: the ZIP stays, and the same change is not offered again, even on quitting.
        answers = [.alertSecondButtonReturn]
        try await offered("update declined", "três recusado")
        guard try await held() == "três de novo", commands.hasUnsettledCopies else { throw fail("declined") }
        commands.askedForSmoke = []
        guard await commands.settleOpenedCopies(), commands.askedForSmoke.isEmpty, !commands.hasUnsettledCopies else { throw fail("offered twice") }
        // Opened again: the file of the ZIP, not the copy with the declined change.
        let former = opened
        var again: URL?
        commands.openedCopyForSmoke = { again = $0 }
        try select("tres.txt"); browser.openSelected(nil)
        try await waitForCondition("ZIP copy opened again") { again != nil && !commands.isBusy }
        guard let first = again, first != former, try String(contentsOf: first, encoding: .utf8) == "três de novo" else { throw fail("opened again") }
        again = nil; browser.openSelected(nil)
        try await waitForCondition("ZIP copy reused") { again != nil && !commands.isBusy }
        guard again == first, commands.openedCopies.count == 2 else { throw fail("second copy of the same file") }
        // A change left for the moment of quitting; with the ZIP gone, quitting stops once and the file is kept.
        commands.askedForSmoke = []
        try Data("três no fim".utf8).write(to: first, options: .atomic)
        answers = [.alertFirstButtonReturn]
        guard await commands.settleOpenedCopies(), try await held() == "três no fim" else { throw fail("update on quitting") }
        try await settled("after the update on quitting", ["um.txt", "Pasta ação", "tres.txt"])
        let hidden = root.appendingPathComponent("Pacote.away")
        try Data("três perdido".utf8).write(to: first, options: .atomic)
        try fm.moveItem(at: zip, to: hidden)
        answers = [.alertFirstButtonReturn]
        let refused = await commands.settleOpenedCopies()
        try fm.moveItem(at: hidden, to: zip)
        guard !refused, commands.errorsForSmoke?.last?.contains(first.path) == true, fm.fileExists(atPath: first.path),
              await commands.settleOpenedCopies() else { throw fail("ZIP gone on quitting") }
        commands.errorsForSmoke = []
        // The copy follows a rename; once that is undone its place is gone, and it is not put there unasked.
        browser.navigate(.visit(inside())); try await settled("before the rename of an opened file", ["um.txt", "Pasta ação", "tres.txt"])
        commands.rename(FileEntry(url: inside("tres.txt"), name: "tres.txt", isDirectory: false), to: "quatro.txt")
        try await settled("rename of an opened file", ["um.txt", "Pasta ação", "quatro.txt"])
        guard commands.openedCopies.last?.place == inside("quatro.txt") else { throw fail("copy left behind by a rename") }
        commands.undo(); try await settled("Undo of that rename", ["um.txt", "Pasta ação", "tres.txt"])
        commands.askedForSmoke = []; answers = [.alertSecondButtonReturn]
        try Data("três sem lugar".utf8).write(to: first, options: .atomic)
        guard await commands.settleOpenedCopies(), commands.askedForSmoke.count == 1,
              commands.askedForSmoke[0].hasPrefix(L10n.format("zip.update.missing", "quatro.txt", "Pacote.zip")) else { throw fail("missing place") }
        for copy in [former, first] { try? fm.removeItem(at: copy.deletingLastPathComponent()) }
        browser.navigate(.visit(inside())); try await settled("before New Folder", ["um.txt", "Pasta ação", "tres.txt"])

        // New Folder and rename.
        guard commands.canCreateFolder(in: inside()) else { throw fail("New Folder off") }
        commands.newFolder(in: inside())
        let made = L10n.text("folder.default")
        try await settled("New Folder", ["um.txt", "Pasta ação", "tres.txt", made])
        browser.window?.makeFirstResponder(browser.table)
        commands.rename(FileEntry(url: inside(made + "/"), name: made, isDirectory: true), to: "Nova")
        try await settled("rename", ["um.txt", "Pasta ação", "tres.txt", "Nova"])
        // The ZIP was moved away and back above: if the tree read the folder meanwhile, its row is
        // another one now, and closed. The row that is in the tree is the one looked at.
        try await waitForCondition("new folder in the tree") {
            guard let shown = browser.tree.outline.item(atRow: browser.tree.outline.selectedRow) as? FolderNode, shown.title == "Pacote.zip" else { return false }
            if !browser.tree.outline.isItemExpanded(shown) { browser.tree.outline.expandItem(shown) }
            return shown.children?.map(\.title).sorted() == ["Nova", "Pasta ação"]
        }
        // Cut and paste within.
        try select("tres.txt")
        browser.cutFiles(nil)
        browser.navigate(.visit(inside("Nova/"))); try await settled("inner", [])
        browser.pasteFiles(nil)
        try await settled("move", ["tres.txt"])
        guard browser.address.stringValue.hasSuffix("Pacote.zip/Nova/") || browser.address.stringValue.hasSuffix("Pacote.zip/Nova") else { throw fail("inner address \(browser.address.stringValue)") }
        // Typed in the address bar.
        browser.focusAddress(nil)
        browser.address.stringValue = zip.path + "/Pasta ação"
        try sendKey("\r", code: 36, flags: [], to: browser)
        try await settled("typed address", ["sub"])
        browser.goUp(nil); try await settled("Up inside", ["um.txt", "Pasta ação", "Nova"])
        guard browser.selectedTableEntries().map(\.name) == ["Pasta ação"] else { throw fail("Up did not select the folder") }
        // Copied out.
        let out = root.appendingPathComponent("ZipOut", isDirectory: true)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: out) }
        commands.transfer([inside("Pasta ação/"), inside("um.txt")], to: out, move: false)
        try await waitForCondition("ZIP copy out") { !commands.isBusy }
        guard try String(contentsOf: out.appendingPathComponent("Pasta ação/sub/dois.txt"), encoding: .utf8) == "dois",
              try String(contentsOf: out.appendingPathComponent("um.txt"), encoding: .utf8) == "um" else { throw fail("copy out") }
        // A drag across the edge of the ZIP copies; with Command it moves.
        let dropped = out.appendingPathComponent("um.txt"), both: NSDragOperation = [.copy, .move]
        guard FileDrop.operation(for: [dropped], to: inside(), allowed: both, modifiers: []) == .copy,
              FileDrop.operation(for: [dropped], to: inside(), allowed: both, modifiers: .command) == .move,
              FileDrop.operation(for: [inside("um.txt")], to: out, allowed: both, modifiers: []) == .copy,
              FileDrop.operation(for: [inside("um.txt")], to: inside("Nova/"), allowed: both, modifiers: []) == .move,
              !commands.canTransfer([inside("Pasta ação/")], to: inside("Pasta ação/sub/"), move: true) else { throw fail("drag rules") }
        // Cut in the ZIP, pasted in a folder, taken back; then cut again and pasted back in.
        let there = out.appendingPathComponent("dest", isDirectory: true)
        try fm.createDirectory(at: there, withIntermediateDirectories: true)
        try select("um.txt"); browser.cutFiles(nil)
        browser.navigate(.visit(there)); try await settled("folder for the cut", [])
        browser.pasteFiles(nil)
        try await settled("cut to the disk", ["um.txt"])
        guard commands.undoKind == .move, commands.pasteURLs.isEmpty,
              try await ArchiveFileSystem(archive: zip).itemIfPresent(at: "/um.txt") == nil else { throw fail("still in the ZIP") }
        try select("um.txt"); browser.cutFiles(nil)
        browser.navigate(.visit(inside())); try await settled("ZIP without it", ["Pasta ação", "Nova"])
        browser.pasteFiles(nil)
        try await settled("cut to the ZIP", ["um.txt", "Pasta ação", "Nova"])
        guard !fm.fileExists(atPath: there.appendingPathComponent("um.txt").path), commands.pasteURLs.isEmpty else { throw fail("still on the disk") }
        commands.undo(); try await settled("Undo of the way in", ["Pasta ação", "Nova"])
        guard try String(contentsOf: there.appendingPathComponent("um.txt"), encoding: .utf8) == "um" else { throw fail("not back on the disk") }
        commands.undo(); try await settled("Undo of the way out", ["um.txt", "Pasta ação", "Nova"])
        guard !fm.fileExists(atPath: there.appendingPathComponent("um.txt").path) else { throw fail("left on the disk") }
        // What needs a file of the disk stays off.
        try select("um.txt")
        for action in [#selector(ExplorerWindowController.duplicateFiles(_:)), #selector(ExplorerWindowController.makeAliases(_:)),
                       #selector(ExplorerWindowController.compressFiles(_:)), #selector(ExplorerWindowController.extractFile(_:))] {
            let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
            item.target = browser
            guard !browser.validateMenuItem(item) else { throw fail("\(action) is on") }
        }
        // Delete is asked.
        commands.askedForSmoke = []
        answers = [.alertFirstButtonReturn]
        browser.trashFiles(nil)
        try await waitForCondition("ZIP delete asked") { !commands.isBusy && !commands.askedForSmoke.isEmpty }
        guard commands.askedForSmoke.last?.contains(L10n.text("zip.delete.undo")) == true else { throw fail("delete not asked") }
        try await settled("delete cancelled", ["um.txt", "Pasta ação", "Nova"])
        try select("um.txt")
        answers = [.alertSecondButtonReturn]
        browser.trashFiles(nil)
        try await settled("delete", ["Pasta ação", "Nova"])
        // Taken back with Command-Z, then deleted again.
        guard commands.undoKind == .trash else { throw fail("delete not undoable") }
        browser.window?.makeFirstResponder(browser.table)
        try sendKey("z", code: 6, flags: .command, to: browser)
        try await settled("Undo of a deletion", ["um.txt", "Pasta ação", "Nova"])
        // Left open until the end: the run quits with a copy still to be looked at.
        try select("um.txt"); again = nil; browser.openSelected(nil)
        try await waitForCondition("ZIP copy left open") { again != nil && !commands.isBusy }
        guard let left = again, commands.hasUnsettledCopies else { throw fail("copy left open") }
        defer { try? fm.removeItem(at: left.deletingLastPathComponent()) }
        // New Folder and Escape leave nothing to undo of their own.
        commands.newFolder(in: inside())
        try await settled("another New Folder", ["um.txt", "Pasta ação", "Nova", made])
        browser.window?.makeFirstResponder(browser.table)
        commands.discardNewFolder(inside(made + "/"))
        try await settled("New Folder discarded", ["um.txt", "Pasta ação", "Nova"])
        // The folder open inside goes with the Undo that takes it away: the list goes up.
        commands.newFolder(in: inside())
        try await settled("New Folder to undo", ["um.txt", "Pasta ação", "Nova", made])
        browser.navigate(.visit(inside(made + "/"))); try await settled("inside the new folder", [])
        guard commands.undoKind == .change else { throw fail("New Folder not undoable") }
        commands.undo()
        try await settled("Undo of New Folder", ["um.txt", "Pasta ação", "Nova"])
        guard browser.session.history.current.url == inside() else { throw fail("folder gone") }
        // Not asked when the option says so: it can be taken back.
        let confirms = ExplorerStyle.browserPreferences.confirmDeletion
        ExplorerStyle.browserPreferences.confirmDeletion = false
        defer { ExplorerStyle.browserPreferences.confirmDeletion = confirms }
        commands.askedForSmoke = []
        try select("um.txt")
        browser.trashFiles(nil)
        try await settled("delete without asking", ["Pasta ação", "Nova"])
        guard commands.askedForSmoke.isEmpty else { throw fail("asked") }
        guard commands.errorsForSmoke == [] else { throw fail("errors") }
        // Up leaves the ZIP, selected in its folder.
        browser.goUp(nil); try await settled("Up", ["Pacote.zip", "Pasta ação", "um.txt"])
        guard browser.selectedTableEntries().map(\.name) == ["Pacote.zip"] else { throw fail("Up did not select the ZIP") }
        // It goes away while shown.
        browser.navigate(.back); try await waitForListing(browser)
        browser.navigate(.visit(inside())); try await waitForListing(browser)
        try fm.removeItem(at: zip)
        browser.refresh(nil)
        try await waitForCondition("ZIP gone") { !browser.session.isLoading && (browser.session.failure != nil || browser.session.history.current.url.isFileURL) }
        browser.navigate(.visit(root)); try await waitForListing(browser)
    }

    /// Issue #1: a Markdown file is shown formatted in the preview pane, not as its source.
    private func testMarkdownPreview(root: URL, browser: ExplorerWindowController) async throws {
        let folder = root.appendingPathComponent("MarkdownPreview", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.copyItem(at: root.appendingPathComponent("Preview.png"), to: folder.appendingPathComponent("Logo.png"))
        let guide = """
        # Guide title

        Text with **bold**, *italic*, ~~strike~~ and `code`, see [Section two](#section-two) and [the other file](Other.md).
        A note[^n] and <span>inline html</span>.

        - [x] finished task
        - [ ] open task
          1. nested step

        > A quote

        | Name | Value |
        |:-----|------:|
        | one  | 1     |

        ```swift
        let answer = 42 // comment
        ```

        <div>raw block</div>

        ![Local logo](Logo.png) ![Remote picture](https://example.invalid/remote.png)

        ---

        ## Section two

        End.

        [^n]: The footnote text.
        """
        try guide.write(to: folder.appendingPathComponent("Guide.md"), atomically: true, encoding: .utf8)
        try "# Other\n".write(to: folder.appendingPathComponent("Other.md"), atomically: true, encoding: .utf8)
        try Data(repeating: 0x61, count: MarkdownFile.byteLimit + 10).write(to: folder.appendingPathComponent("Big.md"))
        try Data([0x23, 0x20, 0x4F, 0x6C, 0xE1, 0x0A]).write(to: folder.appendingPathComponent("Latin.md"))
        var large = "# Large\n\n"
        var section = 0
        while large.utf8.count < MarkdownFile.byteLimit - 4_000 {
            section += 1
            large += "## Part \(section)\n\nSome **bold** and *italic* text with `code` and a [link](#large).\n\n- item one\n- item two\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n```swift\nlet value = \(section)\n```\n\n"
        }
        large += "## Large end\n"
        try large.write(to: folder.appendingPathComponent("Large.md"), atomically: true, encoding: .utf8)

        let pane = browser.previewPaneController
        func select(_ name: String) throws {
            guard let index = (0..<browser.table.numberOfRows).first(where: { browser.tableView(browser.table, typeSelectStringFor: nil, row: $0) == name }) else {
                throw SmokeFailure.failed("Missing Markdown fixture \(name)")
            }
            browser.table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        }
        browser.navigate(.visit(folder))
        try await waitForListing(browser)
        try await waitForCondition("Markdown fixture listing") {
            browser.session.history.current.url.standardizedFileURL.path == folder.standardizedFileURL.path && browser.table.numberOfRows == 6
        }
        if !browser.previewPaneVisible { browser.previewButton.performClick(nil) }
        try select("Guide.md")
        try await waitForCondition("formatted Markdown") { pane.markdownText != nil }
        guard pane.markdownDisplayMode == .formatted, let text = pane.markdownText, !pane.showsQuickLook else { throw SmokeFailure.failed("Markdown not formatted") }
        for expected in ["Guide title", "bold", "☑", "☐", "finished task", "A quote", "let answer = 42", "<span>inline html</span>", "<div>raw block</div>", "Remote picture", "The footnote text."] {
            guard text.contains(expected) else { throw SmokeFailure.failed("Formatted Markdown is missing \(expected)") }
        }
        for source in ["# Guide", "**bold**", "- [x]", "[^n]:", "```"] {
            guard !text.contains(source) else { throw SmokeFailure.failed("Formatted Markdown still shows \(source)") }
        }
        guard let storage = pane.markdownStorage else { throw SmokeFailure.failed("No Markdown storage") }
        var cells = 0, highlighted = false
        storage.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
            if let style = value as? NSParagraphStyle, style.textBlocks.contains(where: { $0 is NSTextTableBlock }) { cells += 1 }
        }
        storage.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
            if (value as? NSColor) == .systemPink { highlighted = true }
        }
        guard cells == 4 else { throw SmokeFailure.failed("Table has \(cells) cells instead of 4") }
        guard highlighted else { throw SmokeFailure.failed("Swift code not highlighted") }
        try await waitForCondition("local Markdown image") { pane.markdownImagesSettled }
        guard pane.markdownImageCount == 1 else { throw SmokeFailure.failed("Local image count \(pane.markdownImageCount), remote must not load") }
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--preview"), arguments.indices.contains(index + 1), let content = browser.window?.contentView {
            browser.previewPaneWidth = 460
            try await Task.sleep(for: .milliseconds(400))
            pane.scrollMarkdown(to: "guide-title")
            content.layoutSubtreeIfNeeded(); content.displayIfNeeded()
            if let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                content.cacheDisplay(in: content.bounds, to: bitmap)
                let path = URL(fileURLWithPath: arguments[index + 1]).deletingPathExtension().path + "-markdown.png"
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
            // The other appearance while the document stays open: colors follow without a new render.
            let original = browser.window?.appearance
            let dark = content.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            browser.window?.appearance = NSAppearance(named: dark ? .aqua : .darkAqua)
            try await Task.sleep(for: .milliseconds(300))
            content.displayIfNeeded()
            if let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                content.cacheDisplay(in: content.bounds, to: bitmap)
                let path = URL(fileURLWithPath: arguments[index + 1]).deletingPathExtension().path + "-markdown-switched.png"
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
            browser.window?.appearance = original
            pane.scrollMarkdown(to: "fn-1")
            try await Task.sleep(for: .milliseconds(200))
            content.displayIfNeeded()
            if let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                content.cacheDisplay(in: content.bounds, to: bitmap)
                let path = URL(fileURLWithPath: arguments[index + 1]).deletingPathExtension().path + "-markdown-end.png"
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
        }
        guard pane.scrollMarkdown(to: "section-two"), pane.scrollMarkdown(to: "fn-1"), pane.scrollMarkdown(to: "fnref-1"),
              !pane.scrollMarkdown(to: "missing-anchor") else { throw SmokeFailure.failed("Markdown anchors") }
        guard case .web = pane.followMarkdownLink(titled: "Remote picture") ?? .refused else {
            throw SmokeFailure.failed("Remote image is not a link to the web")
        }

        // Source view, kept while the listing reads the folder again.
        pane.selectMarkdownMode(.source)
        guard pane.markdownDisplayMode == .source, pane.markdownText?.contains("**bold**") == true, pane.markdownText?.contains("| one  | 1     |") == true else {
            throw SmokeFailure.failed("Markdown source view")
        }
        browser.navigate(.reload)
        try await waitForListing(browser)
        try await Task.sleep(for: .milliseconds(300))
        guard pane.markdownDisplayMode == .source, pane.previewedURL?.lastPathComponent == "Guide.md" else { throw SmokeFailure.failed("Refresh lost the Markdown source view") }
        pane.selectMarkdownMode(.formatted)
        guard pane.markdownText?.contains("**bold**") == false else { throw SmokeFailure.failed("Markdown did not return to formatted") }

        // A link to a file next to it selects that file, whose preview follows.
        guard case .localFile? = pane.followMarkdownLink(titled: "the other file") else { throw SmokeFailure.failed("Local Markdown link") }
        try await waitForCondition("linked file selected") { pane.previewedURL?.lastPathComponent == "Other.md" && pane.markdownText?.contains("Other") == true }

        // The context menu keeps no item that would open a link around the view.
        guard let menuItems = pane.markdownContextMenuActions() else { throw SmokeFailure.failed("No Markdown context menu") }
        if let opener = menuItems.first(where: { $0.localizedCaseInsensitiveContains("link") && !$0.localizedCaseInsensitiveContains("copy") }) {
            throw SmokeFailure.failed("Markdown context menu still has \(opener)")
        }

        // Close to the limit: shown formatted, and laid out to its end on the main thread.
        let started = ContinuousClock.now
        try select("Large.md")
        // The longest the main thread went without answering while the document was read and installed.
        var longestStall = Duration.zero
        var last = ContinuousClock.now
        while !(pane.previewedURL?.lastPathComponent == "Large.md" && pane.markdownText != nil) {
            guard ContinuousClock.now - started < .seconds(20) else { throw SmokeFailure.failed("Large Markdown not shown") }
            try await Task.sleep(for: .milliseconds(5))
            let now = ContinuousClock.now
            longestStall = max(longestStall, now - last)
            last = now
        }
        let shown = ContinuousClock.now - started
        let layoutStart = ContinuousClock.now
        guard pane.scrollMarkdown(to: "large-end") else { throw SmokeFailure.failed("Large Markdown end anchor") }
        browser.window?.contentView?.displayIfNeeded()
        let layout = ContinuousClock.now - layoutStart
        print("MARKDOWN TIMING: 2 MiB document shown in \(shown), longest main-thread stall \(longestStall), laid out to its end in \(layout)")

        // Too large or not UTF-8: Quick Look, as before.
        for name in ["Big.md", "Latin.md"] {
            try select(name)
            try await waitForCondition("Quick Look for \(name)") { pane.previewedURL?.lastPathComponent == name && pane.showsQuickLook && pane.markdownText == nil }
        }
        browser.navigate(.visit(root))
        try await waitForListing(browser)
    }

    /// Code, JSON and HTML are read by the preview pane itself; the rest keeps its own way.
    private func testTextPreviews(root: URL, browser: ExplorerWindowController) async throws {
        let fm = FileManager.default
        let folder = root.appendingPathComponent("TextPreview", isDirectory: true)
        try? fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let server = try SmokeLoopbackListener()
        defer { server.stop() }
        try await waitForCondition("loopback listener") { server.port != nil }
        guard let port = server.port else { throw SmokeFailure.failed("No loopback port") }
        let remote = "http://127.0.0.1:\(port)"

        let minified = #"{"name":"Ana","tags":["a","b"],"ok":true,"price":1.50,"nested":{"empty":{}}}"#
        var large = "["
        var item = 0
        while large.utf8.count < 560 * 1024 {
            item += 1
            large += (item == 1 ? "" : ",") + #"{"id":\#(item),"name":"Item \#(item)","active":true,"ratio":0.25,"tags":["x","y"],"parent":null}"#
        }
        large += "]"
        var packets = Data(repeating: 0xFF, count: 188 * 8)
        for offset in stride(from: 0, to: packets.count, by: 188) { packets[offset] = 0x47 }
        let page = """
        <!DOCTYPE html>
        <html><head><title>Static title</title>
        <link rel="stylesheet" href="\(remote)/style.css"><link rel="stylesheet" href="Local.css">
        <meta http-equiv="refresh" content="1;url=\(remote)/refresh">
        <script src="\(remote)/script.js"></script></head>
        <body><h1>Hello</h1><img src="\(remote)/image.png"><iframe src="\(remote)/frame"></iframe>
        <div style="background:url(\(remote)/background.png);height:10px"></div>
        <script>document.title = 'Script ran'; new Image().src = '\(remote)/beacon'; fetch('\(remote)/fetch')</script>
        <a href="\(remote)/link">a link</a></body></html>
        """
        let texts: [(String, String)] = [
            ("Data.json", minified),
            ("Broken.json", "{\n  \"a\": 1,\n  \"b\": oops\n}\n"),
            ("Events.jsonl", "{\"id\":1}\n{\"id\":2}\n"),
            ("Config.yaml", "# settings\nname: demo\nenabled: true\n"),
            ("Main.go", "package main\n\n// entry point\nfunc main() { return }\n"),
            ("Dockerfile", "FROM scratch\n# a note\nCOPY . /app\n"),
            ("Source.ts", "export const answer: number = 42 // TypeScript\n"),
            ("tsconfig.json", "// Written by an editor\n{\n  \"compilerOptions\": { \"strict\": true, }, /* note */\n}\n"),
            ("Icon.svg", #"<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64"><rect width="64" height="64" fill="red"/></svg>"#),
            ("Large.json", large),
            ("Local.css", "h1 { color: green }\n"),
            ("Page.html", page)
        ]
        for (name, text) in texts { try text.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        try packets.write(to: folder.appendingPathComponent("Video.ts"))
        try Data([0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0xE1, 0x22, 0x7D]).write(to: folder.appendingPathComponent("Latin.json"))
        try Data(repeating: 0x20, count: MarkdownFile.byteLimit + 10).write(to: folder.appendingPathComponent("Big.json"))
        // Tables, archives and the other texts the pane reads.
        let csv = "name;city;note\n\"Silva; Ana\";São Paulo;\"two\nlines\"\nBob;Rio\n"
        let longCSV = "id,value\n" + (1...(DelimitedText.rowLimit + 250)).map { "\($0),v\($0)" }.joined(separator: "\n") + "\n"
        let patch = "--- a/x.txt\n+++ b/x.txt\n@@ -1,2 +1,2 @@\n same\n-old\n+new\n"
        let subtitles = "1\n00:00:01,000 --> 00:00:02,000\nOlá, mundo\n"
        let notebook = ##"{"nbformat":4,"metadata":{"language_info":{"name":"python"}},"cells":[{"cell_type":"markdown","source":["# Notebook title"]},{"cell_type":"code","source":"print(6 * 7)","outputs":[{"output_type":"stream","text":["42\n"]},{"output_type":"display_data","data":{"image/png":"AAAA"}}]}]}"##
        let more: [(String, String)] = [("Table.csv", csv), ("Tabs.tsv", "a,b\tc\n1\t2\n"), ("Long.csv", longCSV), ("Change.patch", patch),
                                        ("Movie.srt", subtitles), ("Notebook.ipynb", notebook), ("Fake.zip", "not an archive at all\n")]
        for (name, text) in more { try text.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        try PropertyListSerialization.data(fromPropertyList: ["Name": "Ana", "Count": 3], format: .binary, options: 0).write(to: folder.appendingPathComponent("Info.plist"))
        let packed = root.appendingPathComponent("TextPreviewPacked", isDirectory: true)
        try? fm.removeItem(at: packed)
        try fm.createDirectory(at: packed.appendingPathComponent("Docs/Sub"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: packed) }
        try Data(repeating: 0x41, count: 1_000).write(to: packed.appendingPathComponent("Docs/a.txt"))
        try Data(repeating: 0x42, count: 25).write(to: packed.appendingPathComponent("Docs/Sub/b.txt"))
        _ = try await ArchiveService().compress(urls: [packed.appendingPathComponent("Docs")], to: folder.appendingPathComponent("Packed.zip"))
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-czf", folder.appendingPathComponent("Packed.tar.gz").path, "-C", packed.path, "Docs"]
        try tar.run()
        tar.waitUntilExit()
        guard tar.terminationStatus == 0 else { throw SmokeFailure.failed("tar fixture") }
        let fixtureCount = texts.count + 3 + more.count + 3

        let pane = browser.previewPaneController
        func show(_ name: String) async throws {
            guard let index = (0..<browser.table.numberOfRows).first(where: { browser.tableView(browser.table, typeSelectStringFor: nil, row: $0) == name }) else {
                throw SmokeFailure.failed("Missing preview fixture \(name)")
            }
            browser.table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            try await waitForCondition("\(name) selected for preview") { pane.previewedURL?.lastPathComponent == name }
        }
        func colored() -> Bool {
            guard let storage = pane.markdownStorage else { return false }
            var found = false
            storage.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: storage.length)) { value, _, stop in
                if let color = value as? NSColor, color != .labelColor { found = true; stop.pointee = true }
            }
            return found
        }
        browser.navigate(.visit(folder))
        try await waitForListing(browser)
        try await waitForCondition("preview fixture listing") {
            browser.session.history.current.url.standardizedFileURL.path == folder.standardizedFileURL.path && browser.table.numberOfRows == fixtureCount
        }
        if !browser.previewPaneVisible { browser.previewButton.performClick(nil) }

        // JSON: laid out again, in color, with the text of the file one switch away.
        try await show("Data.json")
        try await waitForCondition("formatted JSON") { pane.shownTextKind == .json(lines: false) && pane.markdownText != nil }
        pane.selectMarkdownMode(.formatted)
        guard let formatted = pane.markdownText, pane.showsModeSwitch, pane.noticeText.isEmpty, !pane.showsQuickLook else { throw SmokeFailure.failed("JSON not shown by the pane") }
        for expected in ["{\n  \"name\": \"Ana\",", "\"tags\": [\n    \"a\",\n    \"b\"\n  ]", "\"price\": 1.50", "\"empty\": {}"] {
            guard formatted.contains(expected) else { throw SmokeFailure.failed("Formatted JSON is missing \(expected): \(formatted)") }
        }
        guard colored() else { throw SmokeFailure.failed("JSON not in color") }
        let arguments = ProcessInfo.processInfo.arguments
        let capture = arguments.firstIndex(of: "--preview").flatMap { arguments.indices.contains($0 + 1) ? URL(fileURLWithPath: arguments[$0 + 1]).deletingPathExtension().path : nil }
        func captureWindow(_ suffix: String) throws {
            guard let capture, let content = browser.window?.contentView else { return }
            content.layoutSubtreeIfNeeded(); content.displayIfNeeded()
            guard let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
            content.cacheDisplay(in: content.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: capture + suffix))
        }
        if capture != nil {
            browser.previewPaneWidth = 460
            try await Task.sleep(for: .milliseconds(400))
            try captureWindow("-json.png")
        }

        // Levels: a triangle in the margin for each object or array that spans lines. A click on
        // it collapses the level; a click on it again, or on the "…" left in its place, opens it.
        guard let folding = pane.jsonFolding, let window = browser.window else { throw SmokeFailure.failed("The JSON has no levels to collapse") }
        func click(_ point: NSPoint, in view: NSView) throws {
            let location = view.convert(point, to: nil)
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                    throw SmokeFailure.failed("No mouse event")
                }
                return event
            }
            // Should the click miss its mark and start a selection, the release ends it.
            NSApp.postEvent(try event(.leftMouseUp), atStart: false)
            window.sendEvent(try event(.leftMouseDown))
        }
        func clickMarker(_ location: Int) throws {
            guard let rect = folding.markerRect(forFoldAt: location) else { throw SmokeFailure.failed("No triangle for the level at \(location)") }
            folding.scrollToVisible(rect)
            try click(NSPoint(x: rect.midX, y: rect.midY), in: folding)
        }
        folding.layoutSubtreeIfNeeded()
        let tagsOpen = NSMaxRange((formatted as NSString).range(of: "\"tags\": [")) - 1
        let nestedOpen = NSMaxRange((formatted as NSString).range(of: "\"nested\": {")) - 1
        guard folding.foldLocations == [0, tagsOpen, nestedOpen], folding.collapsedCount == 0 else {
            throw SmokeFailure.failed("JSON levels: \(folding.foldLocations), expected \([0, tagsOpen, nestedOpen])")
        }
        try clickMarker(tagsOpen)
        guard pane.markdownText?.contains("\"tags\": [\(JSONFoldMarks.placeholder)],\n  \"ok\": true") == true, folding.collapsedCount == 1,
              folding.isCollapsed(at: tagsOpen), folding.fullText == formatted else {
            throw SmokeFailure.failed("A click on the triangle did not collapse the level: \(pane.markdownText ?? "")")
        }
        // A click in the text is not one on a triangle.
        if let line = folding.markerRect(forFoldAt: tagsOpen), folding.foldLocation(at: NSPoint(x: line.maxX + 12, y: line.midY)) != nil {
            throw SmokeFailure.failed("A click in the text collapses a level")
        }
        // What is copied is the document, not the mark.
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        folding.setSelectedRange(NSRange(location: 0, length: (folding.string as NSString).length))
        guard folding.writeSelection(to: board, types: [.string]), board.string(forType: .string) == formatted else {
            throw SmokeFailure.failed("Copying a collapsed JSON: \(board.string(forType: .string) ?? "nothing")")
        }
        folding.setSelectedRange(NSRange(location: 0, length: 0))
        if capture != nil {
            try await Task.sleep(for: .milliseconds(300))
            try captureWindow("-json-collapsed.png")
        }
        guard let layout = folding.layoutManager, let container = folding.textContainer else { throw SmokeFailure.failed("No layout for the JSON") }
        let mark = layout.boundingRect(forGlyphRange: layout.glyphRange(forCharacterRange: NSRange(location: tagsOpen + 1, length: 1), actualCharacterRange: nil), in: container)
        try click(NSPoint(x: mark.midX + folding.textContainerOrigin.x, y: mark.midY + folding.textContainerOrigin.y), in: folding)
        guard pane.markdownText == formatted, folding.collapsedCount == 0 else { throw SmokeFailure.failed("A click on the mark did not open the level: \(pane.markdownText ?? "")") }
        // A level collapsed inside another stays collapsed when the outer one is opened again.
        try clickMarker(tagsOpen)
        try clickMarker(0)
        guard pane.markdownText == "{\(JSONFoldMarks.placeholder)}", folding.foldLocations == [0], folding.fullText == formatted else {
            throw SmokeFailure.failed("Collapsing the whole JSON: \(pane.markdownText ?? "")")
        }
        try clickMarker(0)
        guard folding.collapsedCount == 1, folding.isCollapsed(at: tagsOpen), folding.fullText == formatted else {
            throw SmokeFailure.failed("Opening the JSON lost the level collapsed inside it: \(pane.markdownText ?? "")")
        }
        folding.collapseAll()
        let dots = JSONFoldMarks.placeholder
        guard pane.markdownText == "{\n  \"name\": \"Ana\",\n  \"tags\": [\(dots)],\n  \"ok\": true,\n  \"price\": 1.50,\n  \"nested\": {\(dots)}\n}" else {
            throw SmokeFailure.failed("Collapse All: \(pane.markdownText ?? "")")
        }
        guard let actions = pane.markdownContextMenuActions(), actions.contains("collapseAllLevels:"), actions.contains("expandAllLevels:") else {
            throw SmokeFailure.failed("The JSON's menu has no Collapse All and Expand All: \(pane.markdownContextMenuActions() ?? [])")
        }
        folding.expandAll()
        guard pane.markdownText == formatted, folding.collapsedCount == 0, folding.foldLocations == [0, tagsOpen, nestedOpen] else {
            throw SmokeFailure.failed("Expand All: \(pane.markdownText ?? "")")
        }
        pane.selectMarkdownMode(.source)
        guard pane.markdownDisplayMode == .source, pane.markdownText == minified else { throw SmokeFailure.failed("JSON source view") }
        browser.navigate(.reload)
        try await waitForListing(browser)
        try await Task.sleep(for: .milliseconds(300))
        guard pane.markdownDisplayMode == .source, pane.previewedURL?.lastPathComponent == "Data.json" else { throw SmokeFailure.failed("Refresh lost the JSON source view") }
        pane.selectMarkdownMode(.formatted)

        // Not JSON: as written, saying where it fails, with nothing to switch to.
        try await show("Broken.json")
        try await waitForCondition("invalid JSON") { pane.shownTextKind == .json(lines: false) && pane.markdownText != nil }
        guard pane.markdownText?.contains("\"b\": oops") == true, !pane.showsModeSwitch,
              pane.noticeText == L10n.format("preview.json.invalid", 3.formatted(.number.locale(L10n.current.locale))) else {
            throw SmokeFailure.failed("Invalid JSON: notice '\(pane.noticeText)', switch \(pane.showsModeSwitch)")
        }
        try await Task.sleep(for: .milliseconds(200))
        try captureWindow("-json-invalid.png")
        // JSON with comments, as editors write their settings: as written, and not called invalid.
        try await show("tsconfig.json")
        try await waitForCondition("JSON with comments") { pane.shownTextKind == .json(lines: false) && pane.markdownText?.contains("Written by an editor") == true }
        guard pane.noticeText.isEmpty, !pane.showsModeSwitch, colored() else {
            throw SmokeFailure.failed("JSON with comments: notice '\(pane.noticeText)', switch \(pane.showsModeSwitch)")
        }
        try await show("Events.jsonl")
        try await waitForCondition("JSON Lines") { pane.shownTextKind == .json(lines: true) && pane.markdownText != nil }
        guard pane.markdownText == "{\n  \"id\": 1\n}\n{\n  \"id\": 2\n}", pane.noticeText.isEmpty else { throw SmokeFailure.failed("JSON Lines: \(pane.markdownText ?? "")") }
        // Each line's value is a level of its own.
        pane.jsonFolding?.collapseAll()
        guard pane.markdownText == "{\(JSONFoldMarks.placeholder)}\n{\(JSONFoldMarks.placeholder)}", pane.jsonFolding?.fullText == "{\n  \"id\": 1\n}\n{\n  \"id\": 2\n}" else {
            throw SmokeFailure.failed("Collapsing JSON Lines: \(pane.markdownText ?? "")")
        }

        // Code and settings: as written, in color, no switch.
        for (name, language) in [("Config.yaml", "yaml"), ("Main.go", "go"), ("Dockerfile", "dockerfile"), ("Source.ts", "ts")] {
            try await show(name)
            try await waitForCondition("\(name) as code") { pane.shownTextKind == .code(language: language) && pane.markdownText != nil }
            guard pane.markdownText == texts.first(where: { $0.0 == name })?.1, colored(), !pane.showsModeSwitch, !pane.showsQuickLook, !pane.showsPlayer,
                  pane.noticeText.isEmpty else { throw SmokeFailure.failed("\(name) not shown as code") }
        }

        // A video with the extension of TypeScript is not read as text.
        try await show("Video.ts")
        try await waitForCondition("transport stream left to the player", timeout: .seconds(25)) {
            pane.showsQuickLook || pane.showsPlayer || pane.message == L10n.text("preview.unavailable")
        }
        guard pane.shownTextKind == nil, pane.markdownText == nil else { throw SmokeFailure.failed("A transport stream was read as text") }

        // An SVG, which the image decoder does not read, goes to Quick Look.
        try await show("Icon.svg")
        try await waitForCondition("SVG in Quick Look") { pane.showsQuickLook && pane.message.isEmpty }

        // Too large or not UTF-8: Quick Look, as before.
        for name in ["Big.json", "Latin.json"] {
            try await show(name)
            try await waitForCondition("Quick Look for \(name)") { pane.showsQuickLook && pane.shownTextKind == nil && pane.markdownText == nil }
        }

        // CSV: a table with the first record as its header, the delimiter found, a quoted field
        // kept whole, and the text of the file one switch away.
        pane.selectMarkdownMode(.formatted)
        try await show("Table.csv")
        try await waitForCondition("CSV table") { pane.tablePreview != nil }
        guard let table = pane.tablePreview, table.showsTable, table.headerIsShown, pane.showsModeSwitch, !pane.showsQuickLook, pane.noticeText.isEmpty,
              table.columnTitles == ["name", "city", "note"], table.rowCount == 2,
              table.cell(row: 0, column: 0) == "Silva; Ana", table.cell(row: 0, column: 1) == "São Paulo", table.cell(row: 0, column: 2) == "two lines",
              table.cell(row: 1, column: 1) == "Rio", table.cell(row: 1, column: 2) == "" else {
            throw SmokeFailure.failed("CSV table: titles \(pane.tablePreview?.columnTitles ?? []), rows \(pane.tablePreview?.rowCount ?? -1), notice '\(pane.noticeText)'")
        }
        guard table.copiedText(rows: IndexSet(integer: 1)) == "Bob\tRio" else { throw SmokeFailure.failed("Copying a row of the table") }
        try await Task.sleep(for: .milliseconds(300))
        try captureWindow("-csv.png")
        pane.selectMarkdownMode(.source)
        guard !table.showsTable, table.sourceText == csv else { throw SmokeFailure.failed("CSV source view") }
        pane.selectMarkdownMode(.formatted)
        guard table.showsTable else { throw SmokeFailure.failed("CSV did not return to the table") }
        try await show("Tabs.tsv")
        try await waitForCondition("TSV table") { pane.tablePreview?.columnTitles == ["a,b", "c"] }
        guard pane.tablePreview?.cell(row: 0, column: 1) == "2" else { throw SmokeFailure.failed("TSV cells") }
        let tableStarted = ContinuousClock.now
        try await show("Long.csv")
        try await waitForCondition("long CSV table") { pane.tablePreview?.rowCount == DelimitedText.rowLimit }
        let number: (Int) -> String = { $0.formatted(.number.locale(L10n.current.locale)) }
        guard pane.noticeText == L10n.format("preview.table.rows_limited", number(DelimitedText.rowLimit), number(DelimitedText.rowLimit + 250)),
              pane.tablePreview?.cell(row: DelimitedText.rowLimit - 1, column: 1) == "v\(DelimitedText.rowLimit)" else {
            throw SmokeFailure.failed("Long CSV: notice '\(pane.noticeText)'")
        }
        print("TABLE PREVIEW TIMING: \(DelimitedText.rowLimit + 250) rows shown in \(ContinuousClock.now - tableStarted)")

        // Archives: what they hold, read from the headers, with nothing to switch to.
        for name in ["Packed.zip", "Packed.tar.gz"] {
            try await show(name)
            try await waitForCondition("\(name) listed") { pane.tablePreview?.rowCount == 4 }
            guard let listing = pane.tablePreview, !pane.showsModeSwitch, !pane.showsQuickLook,
                  listing.columnTitles == [L10n.text("column.name"), L10n.text("column.size"), L10n.text("column.modified")],
                  (0..<4).map({ listing.cell(row: $0, column: 0) }) == ["Docs/", "Docs/a.txt", "Docs/Sub/", "Docs/Sub/b.txt"],
                  listing.cell(row: 1, column: 1) == L10n.current.bytes(1_000), listing.cell(row: 0, column: 1) == "",
                  listing.cell(row: 1, column: 2)?.isEmpty == false,
                  pane.noticeText == L10n.current.itemCount(4) + " · " + L10n.current.bytes(1_025) else {
                throw SmokeFailure.failed("\(name): rows \((0..<4).map { pane.tablePreview?.cell(row: $0, column: 0) ?? "-" }), notice '\(pane.noticeText)'")
            }
            if name == "Packed.zip" {
                try await Task.sleep(for: .milliseconds(300))
                try captureWindow("-zip.png")
            }
        }
        // Not an archive, whatever its name says: Quick Look, as before.
        try await show("Fake.zip")
        try await waitForCondition("Quick Look for a file that is not an archive") { pane.showsQuickLook && pane.tablePreview == nil }

        // A patch in color, subtitles as written, a binary property list as XML.
        try await show("Change.patch")
        try await waitForCondition("patch shown") { pane.shownTextKind == .diff && pane.markdownText != nil }
        guard pane.markdownText == patch, colored(), !pane.showsModeSwitch, let storage = pane.markdownStorage,
              let added = storage.attribute(.foregroundColor, at: (patch as NSString).range(of: "+new").location, effectiveRange: nil) as? NSColor,
              let removed = storage.attribute(.foregroundColor, at: (patch as NSString).range(of: "-old").location, effectiveRange: nil) as? NSColor,
              let context = storage.attribute(.foregroundColor, at: (patch as NSString).range(of: " same").location, effectiveRange: nil) as? NSColor,
              added != removed, context == .labelColor else { throw SmokeFailure.failed("Patch not shown in color") }
        try await show("Movie.srt")
        try await waitForCondition("subtitles shown") { pane.shownTextKind == .plain && pane.markdownText != nil }
        guard pane.markdownText == subtitles, !pane.showsModeSwitch, !pane.showsQuickLook, !pane.showsPlayer else { throw SmokeFailure.failed("Subtitles not shown as text") }
        try await show("Info.plist")
        try await waitForCondition("property list shown") { pane.shownTextKind == .propertyList && pane.markdownText != nil }
        guard pane.markdownText?.contains("<key>Name</key>") == true, pane.markdownText?.contains("<string>Ana</string>") == true, colored(),
              pane.noticeText == L10n.text("preview.plist.binary"), !pane.showsModeSwitch else {
            throw SmokeFailure.failed("Binary property list: notice '\(pane.noticeText)', text \(pane.markdownText ?? "-")")
        }

        // A notebook: its cells as a document, with the file's JSON as the source.
        try await show("Notebook.ipynb")
        try await waitForCondition("notebook shown") { pane.markdownText?.contains("Notebook title") == true }
        guard let cells = pane.markdownText, pane.showsModeSwitch, !pane.showsQuickLook, cells.contains("print(6 * 7)"), cells.contains("42"),
              cells.contains(L10n.text("preview.notebook.image")), !cells.contains("nbformat") else {
            throw SmokeFailure.failed("Notebook: \(pane.markdownText ?? "-")")
        }
        try await Task.sleep(for: .milliseconds(300))
        try captureWindow("-notebook.png")
        pane.selectMarkdownMode(.source)
        guard pane.markdownText == notebook else { throw SmokeFailure.failed("Notebook source view") }
        pane.selectMarkdownMode(.formatted)

        // Close to a megabyte: laid out again and colored without holding the main thread.
        let started = ContinuousClock.now
        var longestStall = Duration.zero
        var last = ContinuousClock.now
        try await show("Large.json")
        while !(pane.shownTextKind == .json(lines: false) && pane.markdownText != nil) {
            guard ContinuousClock.now - started < .seconds(30) else { throw SmokeFailure.failed("Large JSON not shown") }
            try await Task.sleep(for: .milliseconds(5))
            let now = ContinuousClock.now
            longestStall = max(longestStall, now - last)
            last = now
        }
        guard pane.showsModeSwitch, pane.markdownText?.hasSuffix("\n]") == true else { throw SmokeFailure.failed("Large JSON not laid out") }
        guard (pane.markdownText?.utf16.count ?? .max) <= CodeHighlighter.maximumFileLength, colored() else { throw SmokeFailure.failed("Large JSON not in color") }
        // Thousands of levels: collapsing and opening them all is one change to the text.
        guard let largeFolding = pane.jsonFolding, let laidOut = pane.markdownText, largeFolding.regions.count == item * 2 + 1 else {
            throw SmokeFailure.failed("Large JSON levels: \(pane.jsonFolding?.regions.count ?? 0), expected \(item * 2 + 1)")
        }
        var clock = ContinuousClock.now
        largeFolding.collapseAll()
        largeFolding.layoutManager?.ensureLayout(for: largeFolding.textContainer!)
        let collapseTime = ContinuousClock.now - clock
        guard largeFolding.collapsedCount == item, pane.markdownText?.hasPrefix("[\n  {\(JSONFoldMarks.placeholder)},\n  {\(JSONFoldMarks.placeholder)},") == true else {
            throw SmokeFailure.failed("Large JSON not collapsed: \(largeFolding.collapsedCount) of \(item)")
        }
        clock = ContinuousClock.now
        guard largeFolding.toggle(at: 4) else { throw SmokeFailure.failed("Large JSON: the first item did not open") }
        let toggleTime = ContinuousClock.now - clock
        guard largeFolding.collapsedCount == item - 1, pane.markdownText?.hasPrefix("[\n  {\n    \"id\": 1,") == true else { throw SmokeFailure.failed("Large JSON: first item") }
        clock = ContinuousClock.now
        largeFolding.expandAll()
        let expandTime = ContinuousClock.now - clock
        guard pane.markdownText == laidOut, colored() else { throw SmokeFailure.failed("Large JSON not opened again as it was") }
        clock = ContinuousClock.now
        guard largeFolding.toggle(at: 0), pane.markdownText == "[\(JSONFoldMarks.placeholder)]", largeFolding.toggle(at: 0), pane.markdownText == laidOut else {
            throw SmokeFailure.failed("Large JSON: collapsing the whole document")
        }
        let rootTime = ContinuousClock.now - clock
        print("JSON FOLD TIMING: \(largeFolding.regions.count) levels; collapse all \(collapseTime), open one \(toggleTime), expand all \(expandTime), collapse and open the whole \(rootTime)")
        guard collapseTime < .seconds(2), expandTime < .seconds(2), toggleTime < .milliseconds(500), rootTime < .seconds(2) else {
            throw SmokeFailure.failed("Collapsing a large JSON is too slow")
        }
        print("TEXT PREVIEW TIMING: \(large.utf8.count / 1024) KiB of JSON (\((pane.markdownText?.utf16.count ?? 0) / 1024) KiB laid out) shown in \(ContinuousClock.now - started), longest main-thread stall \(longestStall)")

        // An HTML file: the page, with its scripts not run and nothing asked of the network.
        try await show("Page.html")
        try await waitForCondition("HTML page shown", timeout: .seconds(30)) { pane.shownTextKind == .html && pane.htmlPreview?.pageFinished == true }
        guard let html = pane.htmlPreview, html.showsPage, !html.pageUnavailable, pane.showsModeSwitch, !pane.showsQuickLook else { throw SmokeFailure.failed("HTML page not shown by the pane") }
        // Long enough for the page's refresh (one second) and for anything it tried to fetch.
        try await Task.sleep(for: .seconds(3))
        guard html.pageTitle == "Static title" else { throw SmokeFailure.failed("The page's script ran: title '\(html.pageTitle ?? "")'") }
        guard server.connections == 0 else { throw SmokeFailure.failed("The HTML preview made \(server.connections) connection(s)") }
        guard pane.previewedURL?.lastPathComponent == "Page.html", html.showsPage else { throw SmokeFailure.failed("The page left its file") }
        // The listener does count: a request of the test's own reaches it.
        _ = try? await URLSession(configuration: .ephemeral).data(from: URL(string: remote + "/control")!)
        try await waitForCondition("control connection counted") { server.connections >= 1 }
        if let capture, let picture = await html.snapshotForSmoke(), let data = picture.tiffRepresentation,
           let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) {
            try png.write(to: URL(fileURLWithPath: capture + "-html.png"))
        }
        pane.selectMarkdownMode(.source)
        guard !html.showsPage, html.sourceText == page else { throw SmokeFailure.failed("HTML source view") }
        try await Task.sleep(for: .milliseconds(200))
        try captureWindow("-html-source.png")
        pane.selectMarkdownMode(.formatted)
        guard html.showsPage else { throw SmokeFailure.failed("HTML did not return to the page") }
        // A link of the page is opened only after its address is shown and accepted.
        let confirmation = html.linkConfirmation(for: URL(string: remote + "/somewhere?x=1")!)
        guard confirmation.buttons.map(\.title) == [L10n.text("command.open"), L10n.text("dialog.cancel")],
              confirmation.messageText == L10n.text("preview.html.open_link"), confirmation.informativeText == "127.0.0.1\n\n" + remote + "/somewhere?x=1",
              html.linkConfirmation(for: URL(string: "https://apple.com@example.net/" + String(repeating: "a", count: 900))!).informativeText
                  == "example.net\n\n" + String(("https://apple.com@example.net/" + String(repeating: "a", count: 900)).prefix(300)) + "…",
              html.linkConfirmation(for: URL(string: "mailto:someone@example.com")!).informativeText == "mailto:someone@example.com" else {
            throw SmokeFailure.failed("The link confirmation: \(confirmation.messageText) / \(confirmation.informativeText)")
        }
        print("HTML PREVIEW: navigations refused \(html.refusedNavigations)")
        // The frame and the refresh were refused by the page's delegate, not only by its rules.
        guard html.refusedNavigations >= 2 else { throw SmokeFailure.failed("The page's navigations were not refused: \(html.refusedNavigations)") }
        // The web view's menu keeps what copies and loses what downloads, opens or reloads.
        let webMenu = NSMenu()
        for identifier in ["WKMenuItemIdentifierOpenLinkInNewWindow", "WKMenuItemIdentifierDownloadLinkedFile", "WKMenuItemIdentifierCopyLink", "",
                           "WKMenuItemIdentifierDownloadImage", "WKMenuItemIdentifierCopy", "", "WKMenuItemIdentifierReload"] {
            let item = identifier.isEmpty ? NSMenuItem.separator() : NSMenuItem(title: identifier, action: nil, keyEquivalent: "")
            if !identifier.isEmpty { item.identifier = NSUserInterfaceItemIdentifier(identifier) }
            webMenu.addItem(item)
        }
        HTMLPreviewWebView.trim(webMenu)
        guard webMenu.items.map({ $0.isSeparatorItem ? "-" : $0.identifier?.rawValue ?? "?" }) == ["WKMenuItemIdentifierCopyLink", "-", "WKMenuItemIdentifierCopy"] else {
            throw SmokeFailure.failed("The page's menu: \(webMenu.items.map { $0.identifier?.rawValue ?? "-" })")
        }

        // A page that was put away, and is still alive, stays cut off from the network.
        let connections = server.connections
        browser.navigate(.visit(root))
        try await waitForListing(browser)
        try await waitForCondition("HTML preview put away") { pane.htmlPreview == nil }
        try await Task.sleep(for: .seconds(2))
        guard server.connections == connections else { throw SmokeFailure.failed("The HTML page reached the network after its preview closed") }
        _ = html
    }

    /// iCloud Drive and Dropbox in the tree, with stand-in folders inside the fixture home.
    private func testSyncedFolders(root: URL, browser: ExplorerWindowController) async throws {
        let tree = browser.tree, outline = tree.outline, manager = FileManager.default
        func node(_ title: String) -> FolderNode? {
            (0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? FolderNode }.first { outline.level(forItem: $0) == 0 && $0.title == title }
        }
        func comeBack() { NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp) }
        try await waitForListing(browser)
        guard node("iCloud Drive") == nil, node("Dropbox") == nil else { throw SmokeFailure.failed("Synced folders shown without their folders") }
        let library = root.appendingPathComponent("Library"), dropbox = root.appendingPathComponent("Dropbox")
        let drive = library.appendingPathComponent("Mobile Documents/com~apple~CloudDocs"), inside = dropbox.appendingPathComponent("Work/Plans")
        try manager.createDirectory(at: drive, withIntermediateDirectories: true)
        try manager.createDirectory(at: inside, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: library); try? manager.removeItem(at: dropbox) }
        let selected = (outline.item(atRow: outline.selectedRow) as? FolderNode)?.url
        comeBack()
        try await waitForCondition("synced folders in the tree") { node("iCloud Drive") != nil && node("Dropbox") != nil }
        guard let driveNode = node("iCloud Drive"), let dropboxNode = node("Dropbox"), let videos = node(L10n.text("tree.videos")), let computer = node(L10n.text("tree.computer")) else {
            throw SmokeFailure.failed("Missing places")
        }
        let rows = [videos, driveNode, dropboxNode, computer].map { outline.row(forItem: $0) }
        guard rows == rows.sorted(), (outline.item(atRow: outline.selectedRow) as? FolderNode)?.url == selected else {
            throw SmokeFailure.failed("Synced folders out of place, or the selection moved: \(rows)")
        }
        guard tree.isPlace(drive), tree.isPlace(dropbox) else { throw SmokeFailure.failed("Synced folders are not protected places") }

        // A click opens it, and its own name shows instead of the one on disk.
        outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: driveNode)), byExtendingSelection: false)
        try await waitForCondition("iCloud Drive opened") { browser.session.history.current.url.explorerIdentity == drive.explorerIdentity && !browser.session.isLoading }
        try await waitForCondition("iCloud Drive in the title") { browser.window?.title.contains("iCloud Drive") == true }
        guard (browser.breadcrumbs.arrangedSubviews.compactMap { $0 as? BreadcrumbButton }).last?.title == "iCloud Drive",
              browser.address.stringValue == drive.path else { throw SmokeFailure.failed("iCloud Drive's name in the trail, or its path in the address") }

        // Recent lists it by its name.
        let recents = try await FolderShortcutGroup.entries(for: [drive], missing: [])
        guard recents.map({ $0.displayName(showExtensions: false) }) == ["iCloud Drive"] else { throw SmokeFailure.failed("iCloud Drive's name in Recent") }

        // Dragged from the tree, the place itself is only copied; a folder inside it still moves.
        let board = NSPasteboard(name: NSPasteboard.Name("MyExplorer.SyncedFolders.\(UUID())"))
        defer { board.releaseGlobally() }
        for (folder, moves) in [(dropbox, false), (drive, false), (inside, true)] {
            board.clearContents()
            board.writeObjects([folder as NSURL])
            let drag = SmokeDraggingInfo(pasteboard: board, window: browser.window, source: outline)
            let operation = FileDrop.operation(for: FileDrop.readURLs(from: drag), to: root.appendingPathComponent("Downloads"),
                                               allowed: FileDrop.transferOperations(for: drag), modifiers: [])
            guard operation == (moves ? .move : .copy) else { throw SmokeFailure.failed("Dragging \(folder.lastPathComponent): \(operation)") }
        }

        // A branch open under Dropbox stays open when the other place goes away.
        outline.expandItem(dropboxNode)
        try await waitForCondition("Dropbox branch open") { outline.isItemExpanded(dropboxNode) && dropboxNode.children?.first?.title == "Work" }
        browser.navigate(.visit(dropbox))
        try await waitForCondition("Dropbox selected in the tree") { outline.item(atRow: outline.selectedRow) as? FolderNode === dropboxNode }
        try manager.removeItem(at: library)
        comeBack()
        try await waitForCondition("iCloud Drive gone from the tree") { node("iCloud Drive") == nil }
        // It comes back while the list is in it: the tree goes from the folder on the way to its row.
        try manager.createDirectory(at: drive, withIntermediateDirectories: true)
        browser.navigate(.visit(drive))
        try await waitForCondition("in iCloud Drive without a row") { browser.session.history.current.url.explorerIdentity == drive.explorerIdentity && !browser.session.isLoading }
        comeBack()
        try await waitForCondition("iCloud Drive selected when it turns up") {
            node("iCloud Drive").map { outline.item(atRow: outline.selectedRow) as? FolderNode === $0 } == true
        }
        browser.navigate(.visit(dropbox))
        try await waitForCondition("Dropbox selected again") { outline.item(atRow: outline.selectedRow) as? FolderNode === dropboxNode }
        try manager.removeItem(at: library)
        comeBack()
        try await waitForCondition("iCloud Drive gone again") { node("iCloud Drive") == nil }
        guard node("Dropbox") === dropboxNode, outline.isItemExpanded(dropboxNode), outline.item(atRow: outline.selectedRow) as? FolderNode === dropboxNode else {
            throw SmokeFailure.failed("Dropbox lost its branch or its selection")
        }
        browser.navigate(.visit(root))
        try await waitForCondition("back at the fixture") { browser.session.history.current.url.explorerIdentity == root.explorerIdentity && !browser.session.isLoading }
        try manager.removeItem(at: dropbox)
        comeBack()
        try await waitForCondition("Dropbox gone from the tree") { node("Dropbox") == nil }
    }

    private func testFolderShortcuts(root: URL, browser: ExplorerWindowController) async throws {
        let shortcuts = ExplorerStyle.folderShortcuts
        let tree = browser.tree, outline = tree.outline
        func same(_ a: URL?, _ b: URL) -> Bool { a?.resolvingSymlinksInPath().path == b.resolvingSymlinksInPath().path }
        func visit(_ url: URL) async throws {
            browser.navigate(.visit(url))
            try await waitForListing(browser)
            try await waitForCondition("listing of \(url.lastPathComponent) shown") { same(browser.session.history.current.url, url) && !browser.session.isLoading }
        }
        func shownRecents() -> [URL] { FolderTreeController.recentsAsShown ?? [] }
        let documents = root.appendingPathComponent("Documents"), downloads = root.appendingPathComponent("Downloads")
        let archive = root.appendingPathComponent("Archive"), projects = documents.appendingPathComponent("Projects")
        let trash = root.appendingPathComponent("Box/.Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)

        // Both groups on: the favorites group stays even empty; the recent one appears with its first folder.
        try await waitForListing(browser)
        guard outline.item(atRow: 0) as AnyObject? === tree.favoritesRoot else { throw SmokeFailure.failed("Favorites group not on top") }
        try await waitForCondition("first folder recorded") { same(shortcuts.visibleRecents().first, root) }
        try await waitForCondition("recent group shown") { outline.row(forItem: tree.recentsRoot) >= 0 }

        // As Quick access in Windows 11, each group is one row of the tree: its folders show in the list only.
        guard !outline.isExpandable(tree.favoritesRoot), !outline.isExpandable(tree.recentsRoot),
              outline.numberOfChildren(ofItem: tree.favoritesRoot) == 0, outline.numberOfChildren(ofItem: tree.recentsRoot) == 0 else {
            throw SmokeFailure.failed("A shortcut group shows folders under it in the tree")
        }

        // Visits go on top; a folder opened again keeps its place while the group is in use.
        try await visit(documents)
        try await visit(downloads)
        guard same(shortcuts.visibleRecents().first, downloads) else { throw SmokeFailure.failed("Last visit not first") }
        try await visit(documents)
        let order = shownRecents()
        guard order.count == 3, same(order[0], downloads), same(order[1], documents), same(order[2], root) else {
            throw SmokeFailure.failed("Recent rows moved while in use: \(order.map(\.lastPathComponent))")
        }

        // The list's context menu adds a folder; the Navigate menu adds the open one.
        try await visit(root)
        guard let menu = browser.table.menu else { throw SmokeFailure.failed("Missing list menu") }
        browser.rebuildContextMenu(menu, entries: [FileEntry(url: archive, name: "Archive", isDirectory: true)])
        let add = menu.indexOfItem(withTitle: L10n.text("favorites.add"))
        guard add >= 0 else { throw SmokeFailure.failed("Missing Add to favorites in the list menu") }
        menu.performActionForItem(at: add)
        try await visit(projects)
        browser.toggleCurrentFolderFavorite(nil)
        guard shortcuts.favorites.count == 2, same(shortcuts.favorites.first, archive), same(shortcuts.favorites.last, projects),
              outline.numberOfChildren(ofItem: tree.favoritesRoot) == 0 else { throw SmokeFailure.failed("Favorites not added in order: \(shortcuts.favorites.map(\.path)) archive \(archive.path) projects \(projects.path)") }

        // Control+1 opens the first favorite from the Navigate menu.
        let favoritesMenu = NSApp.mainMenu?.items.compactMap(\.submenu)
            .compactMap { $0.items.first { $0.title == L10n.text("menu.favorite_folders") }?.submenu }.first
        guard let first = favoritesMenu?.items.first, first.keyEquivalent == "1", first.keyEquivalentModifierMask == .control,
              let index = favoritesMenu?.index(of: first) else { throw SmokeFailure.failed("Missing Control+1 favorite") }
        favoritesMenu?.performActionForItem(at: index)
        try await waitForListing(browser)
        try await waitForCondition("first favorite opened") { same(browser.session.history.current.url, archive) }

        // The list's context menu takes a folder out of the favorites.
        try await visit(root)
        browser.rebuildContextMenu(menu, entries: [FileEntry(url: projects, name: "Projects", isDirectory: true)])
        let remove = menu.indexOfItem(withTitle: L10n.text("favorites.remove"))
        guard remove >= 0 else { throw SmokeFailure.failed("Missing Remove from favorites in the list menu") }
        menu.performActionForItem(at: remove)
        guard shortcuts.favorites.count == 1 else { throw SmokeFailure.failed("Favorite not removed") }

        // A Trash is never recorded.
        try await visit(trash)
        guard !shortcuts.visibleRecents().contains(where: { same($0, trash) }) else { throw SmokeFailure.failed("Trash recorded as recent") }

        // Favorites selected in the tree opens the group in the list, as Quick access in Windows:
        // the favorite folders in their order, a missing one faded, and the group's name in the
        // address and the title.
        let gone = root.appendingPathComponent("Gone")
        try FileManager.default.createDirectory(at: gone, withIntermediateDirectories: true)
        shortcuts.addFavorite(documents)
        shortcuts.addFavorite(gone)
        try FileManager.default.removeItem(at: gone)
        let favoritesTitle = L10n.text("tree.favorites"), recentsTitle = L10n.text("tree.recents")
        browser.window?.makeFirstResponder(outline)
        outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: tree.favoritesRoot)), byExtendingSelection: false)
        try await waitForCondition("favorites listed") {
            browser.session.history.current.url == FolderShortcutGroup.favorites.url && !browser.session.isLoading
                && browser.visibleEntries.count == shortcuts.favorites.count
        }
        let favoriteRows = browser.visibleEntries.map(\.url)
        guard shortcuts.favorites.count == 3, zip(favoriteRows, shortcuts.favorites).allSatisfy({ same($0, $1) }) else {
            throw SmokeFailure.failed("Favorites list not in the group's order: \(favoriteRows.map(\.lastPathComponent))")
        }
        guard outline.item(atRow: outline.selectedRow) as AnyObject? === tree.favoritesRoot,
              browser.address.stringValue == favoritesTitle, browser.window?.title.contains(favoritesTitle) == true,
              browser.table.sortDescriptors.isEmpty, browser.session.history.current.url.explorerIsRoot else {
            throw SmokeFailure.failed("Favorites location shown as \(browser.address.stringValue) / \(browser.window?.title ?? "")")
        }
        let name = browser.table.column(withIdentifier: NSUserInterfaceItemIdentifier("name"))
        try await waitForCondition("missing favorite faded") {
            (browser.table.view(atColumn: name, row: 2, makeIfNecessary: true)?.alphaValue ?? 1) < 1
                && (browser.table.view(atColumn: name, row: 0, makeIfNecessary: true)?.alphaValue ?? 0) == 1
        }
        guard let listMenu = browser.table.menu else { throw SmokeFailure.failed("Missing list menu") }
        browser.rebuildContextMenu(listMenu, entries: [browser.visibleEntries[2]])
        guard listMenu.numberOfItems == 1, listMenu.items.first?.title == L10n.text("favorites.remove") else {
            throw SmokeFailure.failed("Missing favorite menu: \(listMenu.items.map(\.title))")
        }
        // A favorite folder in the list has the commands it has elsewhere; nothing goes into the group itself.
        browser.window?.makeFirstResponder(browser.fileListView)
        browser.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        for action in [#selector(ExplorerWindowController.properties(_:)), #selector(ExplorerWindowController.copyPath(_:)),
                       #selector(ExplorerWindowController.openSelectedInNewTab(_:)), #selector(ExplorerWindowController.copyFiles(_:)),
                       #selector(ExplorerWindowController.renameFile(_:))] {
            guard browser.validateMenuItem(NSMenuItem(title: "", action: action, keyEquivalent: "")) else {
                throw SmokeFailure.failed("Favorite command disabled in the group: \(action)")
            }
        }
        // A place of the tree (Documents) is protected there as in the tree's groups.
        browser.table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        guard browser.validateMenuItem(NSMenuItem(title: "", action: #selector(ExplorerWindowController.copyFiles(_:)), keyEquivalent: "")),
              !browser.validateMenuItem(NSMenuItem(title: "", action: #selector(ExplorerWindowController.renameFile(_:)), keyEquivalent: "")),
              !browser.validateMenuItem(NSMenuItem(title: "", action: #selector(ExplorerWindowController.trashFiles(_:)), keyEquivalent: "")) else {
            throw SmokeFailure.failed("Place not protected in the favorites group")
        }
        browser.rebuildContextMenu(listMenu, entries: [])
        let newFolderItem = listMenu.items.first { $0.identifier?.rawValue == "explorer.context.new" }?.submenu?.items.first
        for item in [newFolderItem, listMenu.item(withTitle: L10n.text("command.paste_files"))] {
            let title = item?.title ?? "?"
            guard let item, !browser.validateMenuItem(item) else {
                throw SmokeFailure.failed("\(title) enabled in the favorites group")
            }
        }
        // Removing a favorite from the list's menu takes it out of the list at once.
        browser.rebuildContextMenu(listMenu, entries: [browser.visibleEntries[1]])
        let removeFromList = listMenu.indexOfItem(withTitle: L10n.text("favorites.remove"))
        guard removeFromList >= 0 else { throw SmokeFailure.failed("Missing Remove from favorites in the group's list") }
        listMenu.performActionForItem(at: removeFromList)
        try await waitForCondition("favorite removed from the list") {
            !browser.session.isLoading && browser.visibleEntries.count == 2 && !browser.visibleEntries.contains { same($0.url, documents) }
        }
        // Enter opens the folder; Back comes back to the group.
        browser.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        browser.openSelected(nil)
        try await waitForCondition("favorite opened from the list") { same(browser.session.history.current.url, archive) && !browser.session.isLoading }
        browser.goBack(nil)
        try await waitForCondition("back to the favorites") {
            browser.session.history.current.url == FolderShortcutGroup.favorites.url && !browser.session.isLoading && browser.visibleEntries.count == 2
        }
        shortcuts.removeFavorite(gone)

        // A column sorts the group, apart from the order of the folders; Default order brings the
        // group's own order back.
        shortcuts.addFavorite(downloads)
        try await waitForCondition("second favorite listed") { !browser.session.isLoading && browser.visibleEntries.count == 2 }
        guard let tab = browser.workspace.activeTab else { throw SmokeFailure.failed("Missing tab") }
        let folderSort = (tab.sortKey, tab.sortAscending)
        browser.table.sortDescriptors = [NSSortDescriptor(key: "name", ascending: false)]
        guard browser.visibleEntries.map(\.name) == ["Downloads", "Archive"], tab.groupSortKey == .name, !tab.groupSortAscending,
              tab.sortKey == folderSort.0, tab.sortAscending == folderSort.1 else {
            throw SmokeFailure.failed("Favorites not sorted by name: \(browser.visibleEntries.map(\.name))")
        }
        let groupOrder = NSMenuItem(title: "", action: #selector(ExplorerWindowController.sortInGroupOrder(_:)), keyEquivalent: "")
        guard browser.validateMenuItem(groupOrder), groupOrder.state == .off else { throw SmokeFailure.failed("Default order unavailable in the group") }
        // Sorted, the favorites cannot be put in order by dragging.
        let board = NSPasteboard(name: .init("MyExplorer.FavoritesDragSmoke.\(UUID())"))
        defer { board.releaseGlobally() }
        guard let writer = browser.tableView(browser.table, pasteboardWriterForRow: 0), board.writeObjects([writer]) else {
            throw SmokeFailure.failed("Missing favorite drag payload")
        }
        let drag = SmokeDraggingInfo(pasteboard: board, window: browser.window, source: browser.table)
        guard browser.tableView(browser.table, validateDrop: drag, proposedRow: 1, proposedDropOperation: .above).isEmpty else {
            throw SmokeFailure.failed("Sorted favorites accepted a reorder")
        }
        browser.sortInGroupOrder(nil)
        guard browser.table.sortDescriptors.isEmpty, tab.groupSortKey == nil, browser.validateMenuItem(groupOrder), groupOrder.state == .on,
              zip(browser.visibleEntries.map(\.url), shortcuts.favorites).allSatisfy({ same($0, $1) }) else {
            throw SmokeFailure.failed("Default order not back: \(browser.visibleEntries.map(\.name))")
        }
        // In the group's order, a favorite dragged above another one moves there, and not into it.
        guard browser.tableView(browser.table, validateDrop: drag, proposedRow: 0, proposedDropOperation: .on) == .move,
              browser.tableView(browser.table, acceptDrop: drag, row: 0, dropOperation: .above) else {
            throw SmokeFailure.failed("Favorite reorder refused in the list")
        }
        try await waitForCondition("favorites put in order in the list") {
            !browser.session.isLoading && same(shortcuts.favorites.first, downloads) && same(browser.visibleEntries.first?.url, downloads)
        }
        guard FileManager.default.fileExists(atPath: downloads.path), FileManager.default.fileExists(atPath: archive.path) else {
            throw SmokeFailure.failed("Reordering moved a folder")
        }
        // Outside a group, Default order is off.
        try await visit(root)
        guard !browser.validateMenuItem(groupOrder), tab.sortKey == folderSort.0 else { throw SmokeFailure.failed("Default order outside a group") }
        shortcuts.removeFavorite(downloads)

        // The recent folders, in the group's stable order.
        browser.window?.makeFirstResponder(outline)
        outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: tree.recentsRoot)), byExtendingSelection: false)
        try await waitForCondition("recent folders listed") {
            browser.session.history.current.url == FolderShortcutGroup.recents.url && !browser.session.isLoading
                && browser.visibleEntries.count == shownRecents().count
        }
        let recentRows = browser.visibleEntries.map(\.url), treeRows = shownRecents()
        guard !recentRows.isEmpty, zip(recentRows, treeRows).allSatisfy({ same($0, $1) }),
              outline.item(atRow: outline.selectedRow) as AnyObject? === tree.recentsRoot,
              browser.address.stringValue == recentsTitle, browser.window?.title.contains(recentsTitle) == true else {
            throw SmokeFailure.failed("Recent list \(recentRows.map(\.lastPathComponent)) vs tree \(treeRows.map(\.lastPathComponent))")
        }
        browser.window?.makeFirstResponder(browser.fileListView)

        // The options hide each group; clearing empties the recent folders, and their group goes.
        shortcuts.showRecents = false
        guard outline.row(forItem: tree.recentsRoot) < 0 else { throw SmokeFailure.failed("Recent group still shown") }
        shortcuts.showFavorites = false
        guard (outline.item(atRow: 0) as? FolderNode)?.symbol == "house" else { throw SmokeFailure.failed("Places not back on top") }
        shortcuts.showRecents = true
        guard outline.row(forItem: tree.recentsRoot) >= 0 else { throw SmokeFailure.failed("Recent group not shown again") }
        shortcuts.clearRecents()
        guard outline.row(forItem: tree.recentsRoot) < 0, shortcuts.visibleRecents().isEmpty else { throw SmokeFailure.failed("Recent folders not cleared") }

        guard let home = outline.item(atRow: 0) as? FolderNode,
              let direct = (0..<outline.numberOfRows).compactMap({ outline.item(atRow: $0) as? FolderNode })
                .first(where: { same($0.url, downloads) }) else { throw SmokeFailure.failed("Missing Downloads shortcut") }
        outline.expandItem(home)
        try await waitForCondition("Downloads visible under Home") {
            home.children?.contains { same($0.url, downloads) && outline.row(forItem: $0) >= 0 } == true
        }
        guard let nested = home.children?.first(where: { same($0.url, downloads) }) else { throw SmokeFailure.failed("Missing nested Downloads") }
        for expand in [true, false] {
            ExplorerStyle.browserPreferences.expandTreeToOpenFolder = expand
            for node in [nested, direct] {
                outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: node)), byExtendingSelection: false)
                try await waitForCondition("Downloads opened") { same(browser.session.history.current.url, downloads) && !browser.session.isLoading }
                browser.syncTreeToOpenFolder()
                guard outline.item(atRow: outline.selectedRow) as? FolderNode === node else {
                    throw SmokeFailure.failed("Downloads selection moved to its mirror")
                }
            }
        }
        ExplorerStyle.browserPreferences.expandTreeToOpenFolder = false
    }

    private func testInlineRename(root: URL, browser: ExplorerWindowController) async throws {
        let fm = FileManager.default
        let folder = root.appendingPathComponent("Inline rename " + UUID().uuidString)
        let child = folder.appendingPathComponent("Folder", isDirectory: true)
        try fm.createDirectory(at: child, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Original.txt")
        let renamed = folder.appendingPathComponent("Changed.txt")
        let contents = Data("rename fixture".utf8)
        try contents.write(to: file)
        browser.navigate(.visit(folder))
        try await waitForListing(browser)
        guard let window = browser.window else { throw SmokeFailure.failed("Missing browser") }
        window.makeKeyAndOrderFront(nil)
        let table = browser.table
        let column = table.column(withIdentifier: NSUserInterfaceItemIdentifier("name"))
        var debugClick = ""
        func click(_ name: String, count: Int = 1) throws {
            guard let row = (0..<table.numberOfRows).first(where: {
                (table.view(atColumn: column, row: $0, makeIfNecessary: true) as? FileNameCell)?.label.stringValue == name
            }), let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) as? FileNameCell else {
                throw SmokeFailure.failed("Missing rename fixture: " + name)
            }
            let point = cell.label.convert(NSPoint(x: 6, y: cell.label.bounds.midY), to: nil)
            let hit = window.contentView?.superview?.hitTest(point)
            debugClick = "point \(point) label \(cell.label.frame) cell \(cell.frame) row \(row) hit \(String(describing: hit.map { type(of: $0) })) tableRow \(table.row(at: table.convert(point, from: nil))) key \(window.isKeyWindow) sheet \(window.attachedSheet != nil)"
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                guard let e = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: count, pressure: 1) else { throw SmokeFailure.failed("Mouse event") }
                return e
            }
            NSApp.postEvent(try event(.leftMouseUp), atStart: true)
            window.sendEvent(try event(.leftMouseDown))
        }
        func settle() async throws { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.15)) }
        func editor() -> NSTextView? { window.firstResponder as? NSTextView }
        ExplorerStyle.preferences.setShowFileExtensions(false)
        try click("Original")
        try await settle()
        guard table.numberOfSelectedRows == 1, editor() == nil else { throw SmokeFailure.failed("First click must select: rows \(table.numberOfSelectedRows), responder \(type(of: window.firstResponder as Any)), editor \(editor()?.string ?? "-"), mode \(browser.viewMode), \(debugClick)") }
        try click("Original")
        try await settle()
        guard let first = editor(), first.string == "Original.txt", first.selectedRange().length == 8 else {
            throw SmokeFailure.failed("Second click must edit the basename with the real extension visible")
        }
        let editedRow = table.selectedRow
        func originalLabelIsHidden() -> Bool? {
            (table.view(atColumn: column, row: editedRow, makeIfNecessary: true) as? FileNameCell)?.label.isHidden
        }
        guard originalLabelIsHidden() == true else { throw SmokeFailure.failed("Original label overlaps the inline editor") }
        guard let sibling = table.view(atColumn: column, row: editedRow == 0 ? 1 : 0, makeIfNecessary: true) as? FileNameCell,
              !sibling.label.isHidden else { throw SmokeFailure.failed("Rename hid another row") }
        first.insertText("Cancelled", replacementRange: first.selectedRange())
        table.reloadData(forRowIndexes: IndexSet(integer: editedRow), columnIndexes: IndexSet(integer: column))
        guard originalLabelIsHidden() == true, editor() === first, first.string == "Cancelled.txt" else {
            throw SmokeFailure.failed("Refreshing the name cell lost the draft or exposed the original label")
        }
        try sendKey("\u{1b}", code: 53, flags: [], to: browser)
        guard editor() == nil, originalLabelIsHidden() == false, try Data(contentsOf: file) == contents else { throw SmokeFailure.failed("Escape changed file") }
        try click("Original")
        try await settle()
        guard let second = editor() else { throw SmokeFailure.failed("Missing inline editor") }
        second.insertText("Changed", replacementRange: second.selectedRange())
        try sendKey("\r", code: 36, flags: [], to: browser)
        try await waitForCondition("inline rename committed") { fm.fileExists(atPath: renamed.path) && !FileCommands.shared.isBusy }
        guard !fm.fileExists(atPath: file.path), try Data(contentsOf: renamed) == contents else { throw SmokeFailure.failed("Renamed contents") }
        try await waitForListing(browser)
        try click("Changed")
        window.makeFirstResponder(table)
        try sendKey("", code: 120, flags: [], to: browser)
        func cancelRenameDialog() throws {
            guard let sheet = window.attachedSheet, let content = sheet.contentView,
                  let cancel = descendants(of: content).compactMap({ $0 as? NSButton }).first(where: {
                      $0.title == L10n.text("dialog.cancel")
                  }) else { throw SmokeFailure.failed("Missing rename dialog") }
            cancel.performClick(nil)
        }
        // F2 renames in the row itself, like the second click; the dialog is left to the context menu.
        guard window.attachedSheet == nil, let third = editor(), third.string == "Changed.txt" else {
            throw SmokeFailure.failed("F2 must edit the name in the row")
        }
        try sendKey("\u{1b}", code: 53, flags: [], to: browser)
        guard editor() == nil, fm.fileExists(atPath: renamed.path) else { throw SmokeFailure.failed("Escape after F2 changed the file") }
        guard let menu = table.menu else { throw SmokeFailure.failed("Missing context menu") }
        browser.rebuildContextMenu(menu, entries: [FileEntry(url: renamed, name: renamed.lastPathComponent, isDirectory: false)])
        let index = menu.indexOfItem(withTitle: L10n.text("command.rename"))
        guard index >= 0 else { throw SmokeFailure.failed("Missing rename menu item") }
        menu.performActionForItem(at: index)
        try cancelRenameDialog()
        try await waitForCondition("context sheet dismissed") { window.attachedSheet == nil }
        try click("Folder")
        try await settle()
        try click("Folder")
        try click("Folder", count: 2)
        try await waitForListing(browser)
        try await settle()
        guard browser.session.history.current.url.explorerIdentity == child.explorerIdentity, editor() == nil else {
            throw SmokeFailure.failed("Double-click must open selected folder")
        }
    }

    private func testMacros(root: URL, browser: ExplorerWindowController) async throws {
        let macros = MacroCommands.shared
        let suite = "MyExplorer.Smoke.Macros.\(UUID().uuidString)"
        guard let store = UserDefaults(suiteName: suite) else { throw SmokeFailure.failed("No macro defaults") }
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        macros.use(KeyMacroLibrary(defaults: store))
        let folder = root.appendingPathComponent("Macro fixture")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for name in ["A.txt", "B.txt", "C.txt", "D.txt"] { try Data("macro".utf8).write(to: folder.appendingPathComponent(name)) }
        browser.navigate(.visit(folder))
        try await waitForListing(browser)
        func row(_ name: String) -> Int? {
            (0..<browser.table.numberOfRows).first { browser.tableView(browser.table, typeSelectStringFor: nil, row: $0) == name }
        }
        func selectedName() -> String? {
            browser.table.selectedRowIndexes.count == 1 ? browser.tableView(browser.table, typeSelectStringFor: nil, row: browser.table.selectedRow) : nil
        }
        func select(_ name: String) throws {
            guard let index = row(name) else { throw SmokeFailure.failed("Missing \(name) in the macro fixture") }
            browser.window?.makeKeyAndOrderFront(nil)
            browser.window?.makeFirstResponder(browser.table)
            browser.table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        }
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) }

        try select("A.txt")
        macros.toggleRecording(in: browser.window)
        guard macros.isRecording, browser.macroRecordButton.toolTip == L10n.text("macro.stop_recording") else {
            throw SmokeFailure.failed("Record did not start the recording")
        }
        try sendKey("\u{f701}", code: 125, flags: [], to: browser)
        try await waitForCondition("Down during the recording") { selectedName() == "B.txt" }
        try sendKey("\u{f705}", code: 120, flags: [], to: browser)
        try await waitForCondition("F2 during the recording") { browser.window?.firstResponder is NSTextView }
        try sendKey("\u{f702}", code: 123, flags: [], to: browser)
        try sendKey("z", code: 6, flags: [], to: browser)
        try sendKey("\r", code: 36, flags: [], to: browser)
        try await waitForCondition("Rename during the recording") { exists("zB.txt") && !exists("B.txt") }
        guard let macro = macros.finishRecording(named: "Smoke"), macro.strokes.count == 5,
              macros.library.macros.map(\.name) == ["Smoke"] else {
            throw SmokeFailure.failed("The recording did not keep the five keys")
        }
        try await waitForListing(browser)
        try select("A.txt")
        // A click on the icon of Run plays the chosen macro: the newest, just recorded.
        guard macros.library.current?.id == macro.id, browser.macroRunButton.toolTip == L10n.format("macro.run_named", "Smoke"),
              macros.runCurrent(), macros.playingID == macro.id, !browser.macroRecordButton.isEnabled,
              browser.macroRunButton.toolTip == L10n.format("macro.stop_playing", "Smoke") else {
            throw SmokeFailure.failed("Run did not start the chosen macro")
        }
        try await waitForCondition("Macro played", timeout: .seconds(30)) { macros.playingID == nil }
        try await waitForCondition("Macro renamed the next item") { exists("zC.txt") && !exists("C.txt") }
        guard exists("A.txt"), exists("D.txt"), browser.macroRecordButton.isEnabled, store.data(forKey: "macros.library") != nil else {
            throw SmokeFailure.failed("The macro changed more than the next item")
        }
        macros.library.remove(macro.id)

        // Options › Record the pauses between keys, off: the keys are kept without pauses.
        ExplorerStyle.browserPreferences.recordMacroTiming = false
        defer { ExplorerStyle.browserPreferences.recordMacroTiming = true }
        try select("A.txt")
        macros.toggleRecording(in: browser.window)
        try sendKey("\u{f701}", code: 125, flags: [], to: browser)
        try await Task.sleep(for: .milliseconds(300))
        try sendKey("\u{f700}", code: 126, flags: [], to: browser)
        guard let quick = macros.finishRecording(named: "Quick"), quick.strokes.count == 2,
              quick.strokes.allSatisfy({ $0.delay == 0 }) else {
            throw SmokeFailure.failed("With the pauses off, the recording kept them")
        }
        macros.library.remove(quick.id)

        // Shift and a number key run the macro of that number on the selection.
        func down(_ count: Int) -> [KeyStroke] {
            Array(repeating: KeyStroke(keyCode: 125, characters: "\u{f701}", charactersIgnoringModifiers: "\u{f701}", modifiers: 0, delay: 0), count: count)
        }
        let one = macros.library.add(KeyMacro(name: "Desce", strokes: down(1)))
        let two = macros.library.add(KeyMacro(name: "Desce dois", strokes: down(2)))
        defer { macros.library.remove(one.id); macros.library.remove(two.id) }
        let names = (0..<browser.table.numberOfRows).compactMap { browser.tableView(browser.table, typeSelectStringFor: nil, row: $0) }
        guard let start = names.firstIndex(of: "A.txt"), names.count > start + 2 else { throw SmokeFailure.failed("Macro fixture rows: \(names)") }
        // Numbered in the Run menu, with the key beside them.
        let menu = NSMenu()
        macros.fill(menu)
        guard menu.items.first?.title == L10n.format("macro.numbered", L10n.current.number(1), "Desce") + "    ⇧1",
              menu.items.dropFirst().first?.title == L10n.format("macro.numbered", L10n.current.number(2), "Desce dois") + "    ⇧2",
              menu.items.allSatisfy({ $0.keyEquivalent.isEmpty }) else {
            throw SmokeFailure.failed("Numbered macros: \(menu.items.map(\.title))")
        }
        func shiftNumber(_ digit: Character, code: UInt16, symbol: String) throws {
            guard let window = browser.window, let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .shift,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: symbol, charactersIgnoringModifiers: String(digit), isARepeat: false, keyCode: code) else {
                throw SmokeFailure.failed("No Shift+\(digit) event")
            }
            NSApp.sendEvent(event)
        }
        try select("A.txt")
        try shiftNumber("2", code: 19, symbol: "@")
        try await waitForCondition("Shift+2 played the second macro", timeout: .seconds(10)) { macros.playingID == nil && selectedName() == names[start + 2] }
        // Nothing selected: nothing runs.
        browser.table.deselectAll(nil)
        try shiftNumber("1", code: 18, symbol: "!")
        try await Task.sleep(for: .milliseconds(400))
        guard macros.playingID == nil, browser.table.selectedRowIndexes.isEmpty else { throw SmokeFailure.failed("Shift+1 ran a macro with nothing selected") }
        // Right after letters typed to find a name, Shift+1 belongs to the name.
        try select("A.txt")
        try sendKey("d", code: 2, flags: [], to: browser)
        try shiftNumber("1", code: 18, symbol: "!")
        try await Task.sleep(for: .milliseconds(400))
        guard macros.playingID == nil else { throw SmokeFailure.failed("Shift+1 ran a macro while a name was typed") }
        try await Task.sleep(for: .milliseconds(1_200))
        // In a text field, the symbol is typed.
        browser.window?.makeFirstResponder(browser.filter)
        try shiftNumber("1", code: 18, symbol: "!")
        try await Task.sleep(for: .milliseconds(300))
        guard macros.playingID == nil, browser.filter.stringValue == "!" else { throw SmokeFailure.failed("Shift+1 in the filter: \(browser.filter.stringValue)") }
        // Cleared as typing would: the list shows everything again.
        browser.filter.stringValue = ""
        browser.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: browser.filter))
        try await waitForCondition("filter cleared") { browser.visibleEntries.contains { $0.name == "A.txt" } }
        // Recording: the key is recorded, nothing runs; played back, it never starts another macro.
        try select("A.txt")
        macros.toggleRecording(in: browser.window)
        try shiftNumber("1", code: 18, symbol: "!")
        try await Task.sleep(for: .milliseconds(400))
        guard macros.isRecording, selectedName() == "A.txt", let recorded = macros.finishRecording(named: "Com Shift+1"), recorded.strokes.count == 1 else {
            throw SmokeFailure.failed("Shift+1 while recording")
        }
        defer { macros.library.remove(recorded.id) }
        try select("A.txt")
        macros.play(recorded.id)
        try await waitForCondition("macro with Shift+1 played", timeout: .seconds(10)) { macros.playingID == nil }
        try await Task.sleep(for: .milliseconds(400))
        guard selectedName() == "A.txt", macros.playingID == nil else { throw SmokeFailure.failed("A played Shift+1 started the first macro") }
    }

    private func testDeletionPreference(root: URL, browser: ExplorerWindowController) async throws {
        let folder = root.appendingPathComponent("Delete preference")
        let target = folder.appendingPathComponent("MyExplorer-smoke-" + UUID().uuidString)
        let sibling = folder.appendingPathComponent("Keep")
        let bytes = Data("Disposable deletion fixture".utf8)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try bytes.write(to: target)
        try bytes.write(to: sibling)
        browser.navigate(.visit(folder))
        try await waitForListing(browser)
        let commands = FileCommands.shared
        func pressDelete() throws {
            guard let row = (0..<browser.table.numberOfRows).first(where: {
                browser.tableView(browser.table, typeSelectStringFor: nil, row: $0) == target.lastPathComponent
            }) else { throw SmokeFailure.failed("Missing disposable deletion target") }
            browser.window?.makeKeyAndOrderFront(nil)
            browser.window?.makeFirstResponder(browser.table)
            browser.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            try sendKey("", code: 117, flags: [], to: browser)
        }

        showOptions(nil)
        guard let options = optionsSettings, options.confirmDeletion.state == .on else {
            throw SmokeFailure.failed("Delete confirmation must default to enabled")
        }
        options.close()
        try pressDelete()
        try await waitForCondition("Delete confirmation") { commands.hasPendingDecision }
        guard let sheet = NSApp.windows.first(where: { $0.sheetParent is NSPanel }),
              let content = sheet.contentView, let cancel = descendants(of: content).compactMap({ $0 as? NSButton })
                .first(where: { $0.title == L10n.text("dialog.cancel") }) else {
            commands.cancel(nil)
            throw SmokeFailure.failed("Missing Cancel button on Delete confirmation")
        }
        cancel.performClick(nil)
        try await waitForCondition("Cancelled deletion") { !commands.isBusy }
        guard try Data(contentsOf: target) == bytes else { throw SmokeFailure.failed("Cancel changed the selection") }

        showOptions(nil)
        options.confirmDeletion.performClick(nil)
        options.close()
        try await waitForListing(browser)
        try pressDelete()
        try await waitForCondition("Delete with confirmation off") { !commands.isBusy || commands.hasPendingDecision }
        guard !commands.hasPendingDecision, !FileManager.default.fileExists(atPath: target.path),
              try Data(contentsOf: sibling) == bytes else {
            commands.cancel(nil)
            throw SmokeFailure.failed("Unchecked Delete must trash only the selected file without prompting")
        }

        // Options › Select the next item after deleting: Delete again and again takes the files in
        // turn, each new one while the one before may still be going; at the end, the one above.
        guard options.selectNextAfterDeletion.state == .on else {
            throw SmokeFailure.failed("Selecting the next item after deleting must default to enabled")
        }
        let series = (1...3).map { folder.appendingPathComponent("Series \($0).txt") }
        for file in series { try bytes.write(to: file) }
        browser.navigate(.reload)
        try await waitForListing(browser)
        func selectedName() -> String? {
            browser.table.selectedRowIndexes.count == 1
                ? browser.tableView(browser.table, typeSelectStringFor: nil, row: browser.table.selectedRow) : nil
        }
        guard let first = (0..<browser.table.numberOfRows).first(where: {
            browser.tableView(browser.table, typeSelectStringFor: nil, row: $0) == series[0].lastPathComponent
        }) else { throw SmokeFailure.failed("Missing the first file of the series") }
        browser.window?.makeFirstResponder(browser.table)
        browser.table.selectRowIndexes(IndexSet(integer: first), byExtendingSelection: false)
        try sendKey("", code: 117, flags: [], to: browser)
        try await waitForCondition("Second file selected after Delete") { selectedName() == series[1].lastPathComponent }
        try sendKey("", code: 117, flags: [], to: browser)
        try await waitForCondition("Third file selected after Delete") { selectedName() == series[2].lastPathComponent }
        try await waitForCondition("Two deletions in turn") { !commands.isBusy }
        try sendKey("", code: 117, flags: [], to: browser)
        try await waitForCondition("The file above selected after deleting the last one") { selectedName() == sibling.lastPathComponent }
        try await waitForCondition("Last deletion of the series") { !commands.isBusy }
        guard series.allSatisfy({ !FileManager.default.fileExists(atPath: $0.path) }), try Data(contentsOf: sibling) == bytes,
              selectedName() == sibling.lastPathComponent else {
            throw SmokeFailure.failed("Delete with the next item selected must trash the series and keep the rest")
        }
    }

    private func testLocalClipboard(root: URL) async throws {
        let commands = FileCommands.shared
        let previousBoard = commands.pasteboard
        let board = NSPasteboard(name: .init("MyExplorer.LocalClipboardSmoke.\(UUID())"))
        commands.pasteboard = board
        defer {
            commands.pasteboard = previousBoard
            board.releaseGlobally()
        }
        let area = root.appendingPathComponent("Local-clipboard-tests")
        let source = area.appendingPathComponent("Source"), destination = area.appendingPathComponent("Destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: area) }
        await AppAutomation.files.clearLocalTransferHistory()
        let file = source.appendingPathComponent("Ação 日本語.txt")
        let target = destination.appendingPathComponent(file.lastPathComponent)
        let payload = Data("original clipboard fixture".utf8)
        try payload.write(to: file)
        let quarantine = Data("0083;665ede12;Safari;6C89D750-A56D-4B8F-A7CD-92ED627F7B3F".utf8)
        guard quarantine.withUnsafeBytes({ setxattr(file.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, 0) }) == 0 else {
            throw SmokeFailure.failed("Could not mark the disposable download")
        }
        let entry = FileEntry(url: file, name: file.lastPathComponent, isDirectory: false)
        func finish() async throws {
            guard let task = commands.task else { throw SmokeFailure.failed("Local clipboard job did not start") }
            await task.value
            if let controller { try await waitForListing(controller) }
        }
        await commands.copy([entry], cut: false)?.value
        commands.paste(into: destination)
        try await finish()
        guard try Data(contentsOf: target) == payload, getxattr(target.path, "com.apple.quarantine", nil, 0, 0, 0) > 0, commands.undoKind == .copy else { throw SmokeFailure.failed("Local paste or Undo history failed") }
        controller?.window?.makeKeyAndOrderFront(nil)
        controller?.window?.makeFirstResponder(controller?.table)
        guard let current = controller else { throw SmokeFailure.failed("Missing undo window") }
        try sendKey("z", code: 6, flags: .command, to: current)
        try await finish()
        guard !FileManager.default.fileExists(atPath: target.path), try Data(contentsOf: file) == payload else { throw SmokeFailure.failed("Command-Z did not undo copy") }
        // Pasting into the same directory creates an independent, uniquely named sibling.
        commands.paste(into: source)
        try await finish()
        let siblings = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil).filter { !$0.lastPathComponent.hasPrefix(".my-explorer") }
        guard siblings.count == 2, siblings.allSatisfy({ (try? Data(contentsOf: $0)) == payload }) else { throw SmokeFailure.failed("Same-folder paste did not duplicate") }
        commands.undo(); try await finish()
        // A URL-only clipboard produced by another macOS app can be moved with Command-Option-V.
        board.clearContents(); board.writeObjects([file as NSURL])
        current.navigate(.visit(destination)); try await waitForListing(current)
        current.window?.makeKeyAndOrderFront(nil); current.window?.makeFirstResponder(current.table)
        try sendKey("v", code: 9, flags: [.command, .option], to: current)
        try await finish()
        guard !FileManager.default.fileExists(atPath: file.path), try Data(contentsOf: target) == payload else { throw SmokeFailure.failed("Move Here failed with an external file URL") }
        commands.undo(); try await finish()
        guard try Data(contentsOf: file) == payload, !FileManager.default.fileExists(atPath: target.path) else { throw SmokeFailure.failed("Undo Move failed") }
        // Replacement keeps the previous destination recoverable via Undo.
        try Data("previous target".utf8).write(to: target)
        await commands.copy([entry], cut: false)?.value
        commands.paste(into: destination)
        var replaced = false
        for _ in 0..<500 {
            if let sheet = NSApp.windows.first(where: { $0.sheetParent is NSPanel }), let content = sheet.contentView,
               let button = descendants(of: content).first(where: { ($0 as? NSButton)?.title == L10n.text("cloud.conflict.replace") }) as? NSButton {
                button.performClick(nil); replaced = true; break
            }
            if !commands.isBusy { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard replaced else { commands.cancel(nil); throw SmokeFailure.failed("Local replace confirmation missing") }
        try await finish()
        guard try Data(contentsOf: target) == payload else { throw SmokeFailure.failed("Replacement did not publish source") }
        commands.undo(); try await finish()
        guard try Data(contentsOf: target) == Data("previous target".utf8) else { throw SmokeFailure.failed("Undo did not restore overwritten file") }
        try FileManager.default.removeItem(at: target)
        // Pausing before the worker starts must be cancellable without publishing a partial file.
        commands.onIdle = {}
        commands.paste(into: destination)
        commands.togglePause(nil)
        try await Task.sleep(for: .milliseconds(70))
        guard commands.isBusy, !FileManager.default.fileExists(atPath: target.path) else { throw SmokeFailure.failed("Local pause did not hold the transfer") }
        commands.cancel(nil); try await finish()
        guard !FileManager.default.fileExists(atPath: target.path), try Data(contentsOf: file) == payload else { throw SmokeFailure.failed("Cancelled copy published a partial file") }
        // Drop delegates consume normal file URLs without using the general clipboard.
        let dragBoard = NSPasteboard(name: .init("MyExplorer.DragSmoke.\(UUID())"))
        defer { dragBoard.releaseGlobally() }
        dragBoard.writeObjects([file as NSURL])
        let info = SmokeDraggingInfo(pasteboard: dragBoard, window: current.window)
        guard FileDrop.allowedOperations(for: info) == .copy,
              current.tableView(current.table, validateDrop: info, proposedRow: -1, proposedDropOperation: .on) == .copy,
              current.tableView(current.table, acceptDrop: info, row: -1, dropOperation: .on) else { throw SmokeFailure.failed("Native file drop rejected") }
        try await finish()
        guard try Data(contentsOf: target) == payload else { throw SmokeFailure.failed("File drop did not copy content") }
        commands.undo(); try await finish()
        // Moving B by internal drag must not consume an unrelated pending Cut of A.
        let other = source.appendingPathComponent("Other.txt"), otherTarget = destination.appendingPathComponent("Other.txt")
        try payload.write(to: other)
        await commands.copy([entry], cut: true)?.value
        let cutCount = board.changeCount
        dragBoard.clearContents(); dragBoard.writeObjects([other as NSURL])
        let internalInfo = SmokeDraggingInfo(pasteboard: dragBoard, window: current.window, source: current.table)
        guard current.tableView(current.table, acceptDrop: internalInfo, row: -1, dropOperation: .on) else { throw SmokeFailure.failed("Internal drag rejected") }
        try await finish()
        guard !FileManager.default.fileExists(atPath: other.path), try Data(contentsOf: otherTarget) == payload,
              board.changeCount == cutCount, FileClipboard.readURLs(from: board) == [file] else {
            throw SmokeFailure.failed("Dragging another file consumed the pending Cut clipboard")
        }
        commands.undo(); try await finish()
        guard FileDrop.operation(for: [file], to: destination, allowed: [.copy, .move], modifiers: []) == .move,
              FileDrop.operation(for: [file], to: destination, allowed: [.copy, .move], modifiers: .option) == .copy,
              FileDrop.operation(for: [source], to: source, allowed: [.copy, .move], modifiers: []) == [] else {
            throw SmokeFailure.failed("Drag operation selection is inconsistent")
        }
        current.navigate(.visit(root)); try await waitForListing(current)
        await AppAutomation.files.clearLocalTransferHistory()
    }

    private func testArchiveCommands(root: URL) async throws {
        guard let controller else { throw SmokeFailure.failed("Missing command window") }
        func select(_ name: String) throws {
            controller.window?.makeFirstResponder(controller.table)
            guard let row = (0..<controller.table.numberOfRows).first(where: {
                controller.tableView(controller.table, typeSelectStringFor: nil, row: $0) == name
            }) else { throw SmokeFailure.failed("Missing command fixture \(name)") }
            controller.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        try select("Notes.txt")
        controller.compressFiles(nil)
        try await waitForCondition("ZIP command") { !FileCommands.shared.isBusy && !controller.session.isLoading }
        let archive = root.appendingPathComponent("Notes.zip")
        guard FileManager.default.fileExists(atPath: archive.path) else { throw SmokeFailure.failed("ZIP command did not create archive") }
        // A file of the same name with another extension joins the same ZIP.
        let sibling = root.appendingPathComponent("Notes.smoke")
        try Data("Sibling\n".utf8).write(to: sibling)
        controller.refresh(nil)
        try await waitForListing(controller)
        try select("Notes.smoke")
        controller.compressFiles(nil)
        try await waitForCondition("ZIP addition") { !FileCommands.shared.isBusy && !controller.session.isLoading }
        guard !FileManager.default.fileExists(atPath: root.appendingPathComponent("Notes (2).zip").path) else {
            throw SmokeFailure.failed("A file of the same name went to another ZIP")
        }
        try select("Notes.zip")
        controller.extractFile(nil)
        try await waitForCondition("extract command") { !FileCommands.shared.isBusy && !controller.session.isLoading }
        let extracted = root.appendingPathComponent("Notes")
        let data = try Data(contentsOf: extracted.appendingPathComponent("Notes.txt"))
        guard data == Data("Plain text fixture\n".utf8),
              try Data(contentsOf: extracted.appendingPathComponent("Notes.smoke")) == Data("Sibling\n".utf8), FileManager.default.fileExists(atPath: root.appendingPathComponent("Notes.txt").path) else {
            throw SmokeFailure.failed("ZIP command round trip changed source or payload")
        }
        try FileManager.default.removeItem(at: archive)
        try FileManager.default.removeItem(at: extracted)
        try FileManager.default.removeItem(at: sibling)
        controller.refresh(nil)
        try await waitForListing(controller)
    }

    private func testFileUpdates(root: URL) async throws {
        guard let controller, let original = controller.workspace.activeTab,
              let background = controller.workspace.tabs.first(where: { $0.id != original.id }),
              let treeRoot = controller.tree.outline.item(atRow: 0) as? FolderNode else {
            throw SmokeFailure.failed("Missing observation fixture")
        }
        let manager = FileManager.default
        let liveFile = root.appendingPathComponent("Live-File.txt")
        controller.filter.stringValue = "Live"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: controller.filter))
        controller.table.sortDescriptors = [NSSortDescriptor(key: "size", ascending: false)]
        try Data("first".utf8).write(to: liveFile)
        try await waitForCondition("file creation") {
            !controller.session.isLoading && controller.table.numberOfRows == 1 && controller.session.entries.contains { $0.url.path == liveFile.path }
        }
        controller.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.window?.makeFirstResponder(controller.filter)
        try Data(repeating: 65, count: 2048).write(to: liveFile)
        try await waitForCondition("file metadata") {
            !controller.session.isLoading && controller.session.entries.first(where: { $0.url.path == liveFile.path })?.size == 2048
        }
        guard controller.table.selectedRow == 0, controller.filter.stringValue == "Live",
              controller.table.sortDescriptors.first?.key == "size", controller.table.sortDescriptors.first?.ascending == false,
              (controller.window?.firstResponder as? NSTextView)?.delegate as? NSTextField === controller.filter else {
            throw SmokeFailure.failed("Automatic refresh lost active view state: row=\(controller.table.selectedRow), filter=\(controller.filter.stringValue), sort=\(controller.table.sortDescriptors), responder=\(String(describing: controller.window?.firstResponder)), delegate=\(String(describing: (controller.window?.firstResponder as? NSTextView)?.delegate))")
        }
        try Data(repeating: 66, count: 4096).write(to: liveFile)
        try await waitForCondition("repeated file metadata") {
            !controller.session.isLoading && controller.session.entries.first(where: { $0.url.path == liveFile.path })?.size == 4096
        }
        let backgroundFile = background.session.history.current.url.appendingPathComponent("Background-Update.txt")
        try Data("background".utf8).write(to: backgroundFile)
        try await waitForCondition("background tab update") {
            background.session.entries.contains { $0.url.path == backgroundFile.path }
        }
        guard controller.workspace.activeID == original.id, controller.filter.stringValue == "Live", controller.table.selectedRow == 0 else {
            throw SmokeFailure.failed("Background update changed active tab")
        }
        controller.tree.outline.expandItem(treeRoot)
        try await waitForCondition("tree expanded") { controller.tree.outline.isItemExpanded(treeRoot) }
        controller.focusAddress(nil)
        let draftAddress = root.appendingPathComponent("not-submitted").path
        controller.address.stringValue = draftAddress
        let folder = root.appendingPathComponent("Live-Folder")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try await waitForCondition("tree creation") { treeRoot.children?.contains { $0.url.path == folder.path } == true }
        try await waitForCondition("listing creation while editing address") { !controller.session.isLoading && controller.session.entries.contains { $0.url.path == folder.path } }
        guard controller.address.stringValue == draftAddress else { throw SmokeFailure.failed("Refresh replaced address draft") }
        controller.address.stringValue = root.path
        controller.window?.makeFirstResponder(controller.table)
        guard let child = treeRoot.children?.first(where: { $0.url.path == folder.path }) else { throw SmokeFailure.failed("Missing live node") }
        controller.tree.outline.expandItem(child)
        try await waitForCondition("empty folder expansion") { controller.tree.outline.isItemExpanded(child) }
        try manager.createDirectory(at: folder.appendingPathComponent("Nested"), withIntermediateDirectories: true)
        try await waitForCondition("empty folder receives child") { child.children?.contains { $0.title == "Nested" } == true }
        controller.tree.outline.collapseItem(treeRoot)
        controller.tree.outline.expandItem(treeRoot)
        try await waitForCondition("descendant expansion restored") {
            !treeRoot.loading && controller.tree.outline.isItemExpanded(child) && child.watcher != nil
        }
        try manager.createDirectory(at: folder.appendingPathComponent("Nested-After-Reopen"), withIntermediateDirectories: true)
        try await waitForCondition("descendant observer restored") { child.children?.contains { $0.title == "Nested-After-Reopen" } == true }
        let renamed = root.appendingPathComponent("Live-Renamed")
        try manager.moveItem(at: folder, to: renamed)
        try await waitForCondition("tree rename") {
            treeRoot.children?.contains { $0.url.path == renamed.path } == true && treeRoot.children?.contains { $0.url.path == folder.path } == false
        }
        try manager.removeItem(at: liveFile)
        try await waitForCondition("selected file removal") {
            !controller.session.isLoading && !controller.session.entries.contains { $0.url.path == liveFile.path }
        }
        guard controller.table.selectedRowIndexes.isEmpty, controller.session.history.current.selectedPaths.isEmpty else {
            throw SmokeFailure.failed("Removed selection survived refresh")
        }
        controller.filter.stringValue = ""
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: controller.filter))
        controller.table.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        let long = controller.addTab(at: root.appendingPathComponent("LongList"))
        try await waitForListing(controller)
        controller.table.selectRowIndexes(IndexSet(integer: 80), byExtendingSelection: false)
        controller.table.scrollRowToVisible(80)
        let offset = controller.fileScroll.contentView.bounds.minY
        let extra = root.appendingPathComponent("LongList/Z-External.txt")
        try Data("scroll".utf8).write(to: extra)
        try await waitForCondition("scroll refresh") { !controller.session.isLoading && controller.table.numberOfRows == 121 }
        guard controller.table.selectedRow == 80, abs(controller.fileScroll.contentView.bounds.minY - offset) < 1 else {
            throw SmokeFailure.failed("Automatic refresh lost scroll or selection")
        }
        controller.closeTab(id: long.id)
        controller.selectTab(id: original.id)
        let removed = root.appendingPathComponent("Live-Removed")
        try manager.createDirectory(at: removed, withIntermediateDirectories: true)
        let missingTab = controller.addTab(at: removed)
        try await waitForListing(controller)
        try manager.removeItem(at: removed)
        try await waitForCondition("open directory removed") { controller.session.failure != nil }
        guard !controller.errorLabel.isHidden else { throw SmokeFailure.failed("Missing deletion error") }
        try manager.createDirectory(at: removed, withIntermediateDirectories: true)
        try Data("recovered".utf8).write(to: removed.appendingPathComponent("Recovered.txt"))
        try await waitForCondition("directory recreated") { !controller.session.isLoading && controller.session.failure == nil && controller.table.numberOfRows == 1 }
        controller.closeTab(id: missingTab.id)
        controller.selectTab(id: original.id)
        for url in [renamed, removed, extra, backgroundFile] { try manager.removeItem(at: url) }
        controller.refresh(nil)
        try await waitForListing(controller)
        try await waitForCondition("tree refresh preserves expansion") {
            !treeRoot.loading && controller.tree.outline.isItemExpanded(treeRoot) && treeRoot.children?.contains { $0.url.path == renamed.path } == false
        }
    }

    /// A list that fills the window keeps an empty band below the last row, where a click finds no
    /// item (so the folder's own menu, with New ›, opens there); the tree's menu has New › too,
    /// creating in the folder clicked there: the list goes to it, and the new folder is selected
    /// with its name open, as in the list.
    private func testNewInTreeAndEmptyBand(root: URL, browser: ExplorerWindowController) async throws {
        let fm = FileManager.default
        let folder = root.appendingPathComponent("TreeNew")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 1...120 { try Data().write(to: folder.appendingPathComponent(String(format: "file%03d.txt", index))) }
        defer { try? fm.removeItem(at: folder) }
        guard let window = browser.window else { throw SmokeFailure.failed("Missing browser") }
        browser.navigate(.visit(folder)); try await waitForListing(browser)
        browser.table.layoutSubtreeIfNeeded()
        let table = browser.table, clip = browser.fileScroll.contentView
        guard table.lastRowBottom > clip.bounds.height else { throw SmokeFailure.failed("The list does not fill the window") }
        guard table.frame.height >= table.lastRowBottom + 2 * table.rowHeight - 0.5,
              table.row(at: NSPoint(x: 10, y: table.lastRowBottom + table.rowHeight)) == -1 else {
            throw SmokeFailure.failed("No empty band below the last row")
        }
        // The end of the list still shows the last row whole.
        table.scrollRowToVisible(table.numberOfRows - 1)
        guard clip.documentVisibleRect.contains(table.rect(ofRow: table.numberOfRows - 1)) else {
            throw SmokeFailure.failed("The last row is not shown whole at the end of the list")
        }
        // The tree's menu: New › with the folder first, made in the folder clicked in the tree.
        browser.navigate(.visit(root)); try await waitForListing(browser)
        let outline = browser.tree.outline
        func row(of url: URL) -> Int? {
            (0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? FolderNode)?.url.explorerIdentity == url.explorerIdentity }
        }
        try await waitForCondition("smoke folder in the tree") { row(of: root) != nil }
        outline.expandItem(outline.item(atRow: row(of: root)!))
        try await waitForCondition("folder in the tree") {
            (0..<outline.numberOfRows).contains { (outline.item(atRow: $0) as? FolderNode)?.url.explorerIdentity == folder.explorerIdentity }
        }
        guard let node = (0..<outline.numberOfRows).compactMap({ outline.item(atRow: $0) as? FolderNode })
                .first(where: { $0.url.explorerIdentity == folder.explorerIdentity }),
              let menu = browser.tree.contextMenuForSmoke(node),
              let new = menu.items.first(where: { $0.identifier?.rawValue == "explorer.tree.new" }), let submenu = new.submenu,
              let item = submenu.items.first, item.identifier?.rawValue == "explorer.new.folder", let action = item.action,
              submenu.items.count == 1 + NewFileTemplate.allCases.count,
              submenu.items.allSatisfy({ browser.validateMenuItem($0) }) else {
            throw SmokeFailure.failed("Incorrect New submenu in the tree's menu")
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.sendAction(action, to: item.target, from: item)
        let name = L10n.text("folder.default")
        try await waitForCondition("new folder made from the tree, selected and named in the list") {
            guard !FileCommands.shared.isBusy, !browser.session.isLoading,
                  browser.session.history.current.url.explorerIdentity == folder.explorerIdentity,
                  fm.fileExists(atPath: folder.appendingPathComponent(name).path),
                  browser.table.numberOfSelectedRows == 1, browser.entry(atRow: browser.table.selectedRow)?.name == name,
                  let field = window.firstResponder as? NSTextView else { return false }
            return field.string == name
        }
        try sendKey("\u{1b}", code: 53, flags: [], to: browser)
        try await waitForCondition("Escape cancelled the folder made from the tree") {
            !fm.fileExists(atPath: folder.appendingPathComponent(name).path) && !FileCommands.shared.isBusy
        }
    }

    private func testFileCommands(root: URL, browser: ExplorerWindowController) async throws {
        let fm = FileManager.default
        let folder = root.appendingPathComponent("FileCommands")
        let box = folder.appendingPathComponent("Pasta")
        try fm.createDirectory(at: box, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: folder.appendingPathComponent("a.txt"))
        try Data("in".utf8).write(to: box.appendingPathComponent("inside.txt"))
        defer { try? fm.removeItem(at: folder) }
        browser.navigate(.visit(folder)); try await waitForListing(browser)
        browser.window?.makeFirstResponder(browser.table)
        func select(_ names: [String]) throws {
            let items = IndexSet(names.compactMap { name in browser.visibleEntries.firstIndex { $0.name == name } })
            guard items.count == names.count else { throw SmokeFailure.failed("Missing \(names) in the list") }
            browser.window?.makeFirstResponder(browser.table)
            browser.selectEntries(items)
        }
        func selectedNames() -> Set<String> { Set(browser.selectedListEntries.map(\.name)) }
        func exists(_ name: String) -> Bool { fm.fileExists(atPath: folder.appendingPathComponent(name).path) }
        func isAlias(_ name: String) -> Bool { (try? folder.appendingPathComponent(name).resourceValues(forKeys: [.isAliasFileKey]).isAliasFile) == true }
        // Finished, and the folder read again: the watcher reads it again a moment after a change,
        // and a selection made before that reading ends would give way to the remembered one.
        func idle() async throws {
            try await waitForCondition("file command finished") { !FileCommands.shared.isBusy && !browser.session.isLoading }
            try await Task.sleep(for: .milliseconds(600))
            try await waitForCondition("folder settled") { !browser.session.isLoading }
        }
        // The menu bar items, with their shortcuts, follow the selection.
        let items = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items) ?? []
        guard let duplicate = items.first(where: { $0.action == #selector(ExplorerWindowController.duplicateFiles(_:)) }),
              let alias = items.first(where: { $0.action == #selector(ExplorerWindowController.makeAliases(_:)) }),
              duplicate.keyEquivalent == "d", duplicate.keyEquivalentModifierMask == .command,
              alias.keyEquivalent == "a", alias.keyEquivalentModifierMask == [.control, .command] else {
            throw SmokeFailure.failed("File menu lacks Duplicate (Command+D) or Make Shortcut (Control+Command+A)")
        }
        browser.table.deselectAll(nil)
        guard !browser.validateMenuItem(duplicate), !browser.validateMenuItem(alias) else { throw SmokeFailure.failed("Duplicate or Make Shortcut enabled with nothing selected") }
        // Duplicate a file and a folder: numbered copies, selected, and Undo takes them back.
        try select(["a.txt", "Pasta"])
        guard browser.validateMenuItem(duplicate), browser.validateMenuItem(alias) else { throw SmokeFailure.failed("Duplicate or Make Shortcut disabled with a selection") }
        browser.duplicateFiles(duplicate)
        try await idle()
        try await waitForCondition("copies selected") { exists("a (2).txt") && exists("Pasta (2)/inside.txt") && selectedNames() == ["a (2).txt", "Pasta (2)"] }
        browser.undoFileOperation(nil)
        try await idle()
        try await waitForCondition("duplicates undone") { !exists("a (2).txt") && !exists("Pasta (2)") }
        // Make Shortcut beside the original, for a file and for a folder.
        try await idle()
        try select(["a.txt", "Pasta"])
        browser.makeAliases(alias)
        try await idle()
        let fileShortcut = L10n.text("alias.name_format").replacingOccurrences(of: "%@", with: "a") + ".txt"
        let folderShortcut = L10n.text("alias.name_format").replacingOccurrences(of: "%@", with: "Pasta")
        try await waitForCondition("shortcuts made") { isAlias(fileShortcut) && isAlias(folderShortcut) && browser.visibleEntries.contains { $0.name == folderShortcut } }
        guard case .file(let original) = FileAlias.resolve(folder.appendingPathComponent(fileShortcut)),
              original.resolvingSymlinksInPath().path == folder.appendingPathComponent("a.txt").resolvingSymlinksInPath().path else {
            throw SmokeFailure.failed("The file shortcut does not lead to a.txt")
        }
        // A folder shortcut opens the folder in the list.
        try select([folderShortcut])
        browser.openSelected(nil)
        try await waitForCondition("folder shortcut opened") {
            browser.session.history.current.url.resolvingSymlinksInPath().path == box.resolvingSymlinksInPath().path && !browser.session.isLoading
        }
        browser.navigate(.back); try await waitForListing(browser)
        // A shortcut whose original is gone says so and opens nothing.
        let gone = folder.appendingPathComponent("gone.txt")
        try Data().write(to: gone)
        let broken = try FileAlias.makeAlias(of: gone, format: L10n.text("alias.name_format"))
        try fm.removeItem(at: gone)
        try await waitForCondition("broken shortcut listed") { browser.visibleEntries.contains { $0.name == broken.lastPathComponent } }
        try select([broken.lastPathComponent])
        browser.openSelected(nil)
        try await waitForCondition("broken shortcut reported") {
            !browser.errorLabel.isHidden && browser.errorLabel.stringValue == L10n.format("error.alias_broken", broken.lastPathComponent)
        }
        guard browser.session.history.current.url.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path else {
            throw SmokeFailure.failed("A broken shortcut moved the list")
        }
        try await testBatchRename(folder: folder, browser: browser, select: select, selectedNames: selectedNames, exists: exists, idle: idle)
        try await testLockedAndComments(folder: folder, browser: browser, select: select, idle: idle)
        try await testLockedTrash(folder: folder, browser: browser, select: select, idle: idle)
        try await testOpenWith(folder: folder, browser: browser, idle: idle)
    }

    /// Open With: the submenu filled when it opens (default first, the others in order, this app
    /// left out), what a mixed selection, a shortcut and a folder get, and "Change the Default"
    /// changing the default in memory only, opening nothing, and saying when it is refused.
    private func testOpenWith(folder: URL, browser: ExplorerWindowController, idle: () async throws -> Void) async throws {
        let fm = FileManager.default
        try Data("t".utf8).write(to: folder.appendingPathComponent("ow.txt"))
        try Data("m".utf8).write(to: folder.appendingPathComponent("ow.md"))
        let shortcut = try FileAlias.makeAlias(of: folder.appendingPathComponent("ow.txt"), format: L10n.text("alias.name_format"))
        defer { for name in ["ow.txt", "ow.md"] { try? fm.removeItem(at: folder.appendingPathComponent(name)) }; try? fm.removeItem(at: shortcut) }
        let memory = InMemoryDefaultApplications()
        OpenWithMenu.setting = memory
        FileCommands.shared.openCountForSmoke = 0
        defer {
            OpenWithMenu.setting = SystemDefaultApplications()
            FileCommands.shared.openCountForSmoke = nil; FileCommands.shared.openWithChoiceForSmoke = nil
        }
        try await idle()
        try await waitForCondition("Open With samples listed") {
            ["ow.txt", "ow.md", shortcut.lastPathComponent].allSatisfy { name in browser.visibleEntries.contains { $0.name == name } }
        }
        func entries(_ names: [String]) -> [FileEntry] { names.compactMap { name in browser.visibleEntries.first { $0.name == name } } }
        func submenu(_ names: [String]) -> NSMenu? {
            let menu = NSMenu()
            browser.rebuildContextMenu(menu, entries: entries(names))
            guard let sub = menu.items.compactMap(\.submenu).first(where: { $0.identifier == OpenWithMenu.identifier }) else { return nil }
            browser.menuNeedsUpdate(sub)
            return sub
        }
        let other = L10n.text("open_with.other"), change = L10n.format("open_with.change_default", "txt")
        guard let text = submenu(["ow.txt"]) else { throw SmokeFailure.failed("No Open With submenu for a text file") }
        let apps = text.items.filter { $0.representedObject is URL }
        let file = folder.appendingPathComponent("ow.txt")
        if let standard = NSWorkspace.shared.urlForApplication(toOpen: file), standard.standardizedFileURL != Bundle.main.bundleURL.standardizedFileURL {
            guard apps.first?.title == L10n.format("open_with.default", OpenWithMenu.app(standard).name) else {
                throw SmokeFailure.failed("Open With does not start with the default app: \(apps.first?.title ?? "none")")
            }
        }
        let rest = apps.dropFirst().map(\.title)
        guard rest == rest.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) || rest.count < 2,
              !apps.contains(where: { ($0.representedObject as? URL).flatMap { Bundle(url: $0)?.bundleIdentifier } == Bundle.main.bundleIdentifier }),
              text.items.contains(where: { $0.title == other }), text.items.contains(where: { $0.title == change }) else {
            throw SmokeFailure.failed("Open With for a text file: \(text.items.map(\.title))")
        }
        print("Open With filled in \(OpenWithMenu.lastFillDuration) for one file")
        guard let mixed = submenu(["ow.txt", "ow.md"]), !mixed.items.contains(where: { $0.action == #selector(ExplorerWindowController.changeDefaultApplication(_:)) }) else {
            throw SmokeFailure.failed("A .txt and a .md offer to change a default")
        }
        guard let viaShortcut = submenu([shortcut.lastPathComponent]), viaShortcut.items.map(\.title) == [other] else {
            throw SmokeFailure.failed("A shortcut gets more than Other…")
        }
        guard submenu(["Pasta"]) == nil else { throw SmokeFailure.failed("A folder offers Open With") }
        // "Change the Default": the panel answers with TextEdit; only the default changes.
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        FileCommands.shared.openWithChoiceForSmoke = textEdit
        func changeDefault() async throws {
            guard let menu = submenu(["ow.txt"]), let item = menu.items.first(where: { $0.title == change }) else { throw SmokeFailure.failed("No Change the Default item") }
            browser.changeDefaultApplication(item)
            try await waitForCondition("Change the Default panel") { FileCommands.shared.openWithPanel != nil }
            guard FileCommands.shared.openWithAlways == nil, let panel = FileCommands.shared.openWithPanel else { throw SmokeFailure.failed("Change the Default shows the Always box") }
            browser.window?.endSheet(panel, returnCode: .OK)
            try await waitForCondition("Change the Default panel closed") { FileCommands.shared.openWithPanel == nil }
        }
        try await changeDefault()
        guard let txt = OpenWithChoices.sharedContentType([file]) else { throw SmokeFailure.failed("No type for ow.txt") }
        try await waitForCondition("default changed in memory") { memory.changes.count == 1 }
        guard memory.changes[0].type == txt, memory.changes[0].application.standardizedFileURL == textEdit.standardizedFileURL,
              FileCommands.shared.openCountForSmoke == 0 else {
            throw SmokeFailure.failed("Change the Default changed \(memory.changes) or opened files")
        }
        // Refused: the message names the app and the extension.
        memory.refusal = CocoaError(.featureUnsupported)
        try await changeDefault()
        let refusal = L10n.format("open_with.change_failed", OpenWithMenu.app(textEdit).name, "txt")
        try await waitForCondition("refusal reported") { Self.sheetText(browser.window?.attachedSheet).contains(refusal) }
        if let sheet = browser.window?.attachedSheet { browser.window?.endSheet(sheet) }
        try await waitForCondition("refusal closed") { browser.window?.attachedSheet == nil }
        guard memory.changes.count == 1, FileCommands.shared.openCountForSmoke == 0 else { throw SmokeFailure.failed("A refused change was kept or opened files") }
        // Declined in the system's confirmation: nothing to report.
        memory.refusal = CocoaError(.userCancelled)
        try await changeDefault()
        try await Task.sleep(for: .milliseconds(500))
        guard browser.window?.attachedSheet == nil, memory.changes.count == 1 else { throw SmokeFailure.failed("A declined change was reported or kept") }
        // Other…: the Always box only for one kind of document.
        func otherPanel(_ names: [String]) async throws -> Bool {
            guard let menu = submenu(names), let item = menu.items.first(where: { $0.title == other }) else { throw SmokeFailure.failed("No Other… item") }
            browser.openWith(item)
            try await waitForCondition("Other… panel") { FileCommands.shared.openWithPanel != nil }
            let hasBox = FileCommands.shared.openWithAlways.map { $0.state == .off && $0.title == L10n.format("open_with.always", "txt") }
            if let panel = FileCommands.shared.openWithPanel { browser.window?.endSheet(panel, returnCode: .cancel) }
            try await waitForCondition("Other… panel closed") { FileCommands.shared.openWithPanel == nil }
            return hasBox ?? false
        }
        guard try await otherPanel(["ow.txt"]), try await !otherPanel(["ow.txt", "ow.md"]) else {
            throw SmokeFailure.failed("The Always box is not shown, unticked, only for one kind of document")
        }
        guard FileCommands.shared.openCountForSmoke == 0 else { throw SmokeFailure.failed("Other… cancelled opened files") }
    }

    /// A real mount, from a WebDAV server the test runs on this Mac (scripts/webdav-smoke.sh).
    private func testWebDAV(_ browser: ExplorerWindowController, root: URL, server: String, share: URL) async throws {
        let fm = FileManager.default
        let tabsBefore = Set(browser.workspace.tabs.map(\.id))
        SystemVolumeController.guestForSmoke = true
        defer { SystemVolumeController.guestForSmoke = false }
        browser.systemVolumes.connect(server)
        try await waitForCondition("WebDAV mounted and opened in a tab", timeout: .seconds(60)) {
            browser.workspace.tabs.contains { !tabsBefore.contains($0.id) && $0.session.history.current.url.path.hasPrefix("/Volumes/") }
        }
        guard let tab = browser.workspace.tabs.first(where: { !tabsBefore.contains($0.id) }) else { throw SmokeFailure.failed("No tab for the mount") }
        browser.selectTab(id: tab.id)
        let mount = tab.session.history.current.url
        print("WebDAV mounted at \(mount.path)")
        let started = ContinuousClock.now
        try await waitForCondition("remote file listed", timeout: .seconds(60)) {
            !browser.session.isLoading && browser.visibleEntries.contains { $0.name == "remoto.txt" }
        }
        print("WebDAV listed in \(ContinuousClock.now - started)")
        // In, by the app's copy.
        let local = root.appendingPathComponent("enviado pelo app.txt")
        try Data("do Mac para o servidor".utf8).write(to: local)
        FileCommands.shared.claim(browser)
        guard FileCommands.shared.transfer([local], to: mount, move: false) else { throw SmokeFailure.failed("Copy to the mount refused") }
        try await waitForCondition("copied to the server", timeout: .seconds(30)) {
            !FileCommands.shared.isBusy && (try? String(contentsOf: share.appendingPathComponent("enviado pelo app.txt"), encoding: .utf8)) == "do Mac para o servidor"
        }
        // Out, by the app's copy.
        let back = root.appendingPathComponent("Recebido")
        try fm.createDirectory(at: back, withIntermediateDirectories: true)
        guard FileCommands.shared.transfer([mount.appendingPathComponent("remoto.txt")], to: back, move: false) else { throw SmokeFailure.failed("Copy from the mount refused") }
        try await waitForCondition("copied from the server", timeout: .seconds(30)) {
            !FileCommands.shared.isBusy && (try? String(contentsOf: back.appendingPathComponent("remoto.txt"), encoding: .utf8)) == "de dentro do servidor\n"
        }
        // Ejected.
        let volume = try VolumeMount.identify(at: mount)
        guard volume.removal != nil else { throw SmokeFailure.failed("The WebDAV mount cannot be ejected: \(volume)") }
        browser.systemVolumes.remove(volume)
        try await waitForCondition("ejected", timeout: .seconds(30)) { !fm.fileExists(atPath: mount.path) }
    }

    /// The tree's Network group, fed by hand (a smoke run never browses), and the hint for a
    /// network volume that keeps loading.
    private func testNetworkGroup(_ browser: ExplorerWindowController, root: URL) async throws {
        var mounted: [URL] = []
        SystemVolumeController.mountForSmoke = { mounted.append($0) }
        defer { SystemVolumeController.mountForSmoke = nil }
        let tree = browser.tree
        // Opening the group starts no real browsing here.
        tree.outline.expandItem(tree.networkGroupForSmoke)
        guard !tree.networkBrowser.isRunning else { throw SmokeFailure.failed("A smoke run browsed the network") }
        func lines() -> [String] { tree.networkForSmoke.map(\.title) }
        tree.showNetwork([], state: .searching)
        guard lines() == [L10n.text("network.searching")] else { throw SmokeFailure.failed("Searching line: \(lines())") }
        tree.showNetwork([], state: .denied)
        guard lines() == [L10n.text("network.denied")], tree.networkForSmoke.first?.isVirtual == true else { throw SmokeFailure.failed("Denied line: \(lines())") }
        tree.showNetwork([], state: .ready)
        guard lines() == [L10n.text("network.none")] else { throw SmokeFailure.failed("Nothing found line: \(lines())") }
        var discovery = NetworkDiscovery()
        discovery.add(.init(name: "NAS", service: .smb, host: "nas.local.", port: 445))
        discovery.add(.init(name: "NAS", service: .webdav, host: "nas.local.", port: 8080, path: "/dav"))
        discovery.add(.init(name: "Estúdio", service: .nfs, host: "studio.local", port: 2049))
        tree.showNetwork(discovery.servers, state: .ready)
        guard lines() == ["Estúdio", "NAS"], tree.networkForSmoke.allSatisfy(\.isVirtual) else { throw SmokeFailure.failed("Servers: \(lines())") }
        // A click connects with the preferred service; the menu offers each one.
        let nas = tree.networkForSmoke[1]
        tree.activateNetworkForSmoke(nas)
        guard mounted.map(\.absoluteString) == ["smb://nas.local"] else { throw SmokeFailure.failed("Click mounted \(mounted)") }
        guard let menu = tree.networkMenuForSmoke(nas), menu.items.map(\.title) == [L10n.format("network.connect_with", "SMB"), L10n.format("network.connect_with", "WebDAV")],
              tree.networkMenuForSmoke(tree.networkForSmoke[0]) == nil else {
            throw SmokeFailure.failed("Server menu: \(tree.networkMenuForSmoke(nas)?.items.map(\.title) ?? [])")
        }
        mounted.removeAll()
        _ = (menu.items[1].target as? NSObject)?.perform(menu.items[1].action, with: menu.items[1])
        guard mounted.map(\.absoluteString) == ["http://nas.local:8080/dav"] else { throw SmokeFailure.failed("Menu mounted \(mounted)") }
        // A server that goes away leaves the group.
        discovery.remove(name: "NAS", service: .smb); discovery.remove(name: "NAS", service: .webdav)
        tree.showNetwork(discovery.servers, state: .ready)
        guard lines() == ["Estúdio"] else { throw SmokeFailure.failed("After a server left: \(lines())") }
        tree.outline.collapseItem(tree.networkGroupForSmoke)
        // A click on the Cloud storage group opens the overview and keeps the group selected.
        let cloudRow = tree.outline.row(forItem: tree.cloudGroupForSmoke)
        guard cloudRow >= 0 else { throw SmokeFailure.failed("No Cloud storage group in the tree") }
        tree.outline.selectRowIndexes(IndexSet(integer: cloudRow), byExtendingSelection: false)
        try await waitForCondition("cloud overview open") {
            browser.session.history.current.url.scheme == RemoteLocation.scheme && !browser.session.isLoading
        }
        try await Task.sleep(for: .milliseconds(300))
        guard tree.outline.item(atRow: tree.outline.selectedRow) as AnyObject? === tree.cloudGroupForSmoke else {
            throw SmokeFailure.failed("The Cloud storage group lost its selection (row \(tree.outline.selectedRow))")
        }
        // The hint: a folder counted as on the network shows it while it loads, and not after.
        ExplorerWindowController.networkHintDelay = 0
        let large = root.appendingPathComponent("LargeListing")
        ExplorerWindowController.networkVolumeForSmoke = { $0.standardizedFileURL.path == large.standardizedFileURL.path }
        defer { ExplorerWindowController.networkHintDelay = 3; ExplorerWindowController.networkVolumeForSmoke = nil }
        let shownBefore = browser.networkHintShownForSmoke
        browser.navigate(.visit(large))
        try await waitForListing(browser)
        guard browser.networkHintShownForSmoke > shownBefore, !browser.networkHintVisible else {
            throw SmokeFailure.failed("Network hint: shown \(browser.networkHintShownForSmoke - shownBefore) times, visible after loading \(browser.networkHintVisible)")
        }
        // A folder that is not on the network never shows it.
        let other = browser.networkHintShownForSmoke
        browser.navigate(.visit(root)); try await waitForListing(browser)
        try await Task.sleep(for: .milliseconds(200))
        guard browser.networkHintShownForSmoke == other, !browser.networkHintVisible else { throw SmokeFailure.failed("Hint on a local folder") }
        // The real check of this Mac's mounts: the startup disk is local.
        guard !ExplorerWindowController.isOnNetworkVolume(URL(fileURLWithPath: "/")) || ExplorerWindowController.networkVolumeForSmoke != nil else {
            throw SmokeFailure.failed("The startup disk counted as a network volume")
        }
    }

    /// Connect to Server, with the system's mount replaced by a record of what it would get.
    /// Against the throwaway sshd of scripts/sftp-test-server.sh: the connection settings, the
    /// question about the server's key, a changed key, Forget, and saving with the Keychain.
    private func testSFTPConnection(host: String, port: Int, user: String, key: URL, script: URL, root: String,
                                    browser: ExplorerWindowController) async throws {
        let service = "io.github.leoars.myexplorer.cloud.smoke-sftp"
        let suite = "MyExplorer.Smoke.SFTP.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let accounts = CloudAccounts(defaults: defaults, useKeychain: true, keychainService: service)
        let previous = CloudAccounts.shared
        CloudAccounts.shared = accounts
        let known = SFTPKnownHosts.shared
        SFTPTrust.answerForSmoke = true
        SFTPTrust.shownForSmoke = []
        defer {
            for connection in accounts.connections { try? accounts.remove(connection.id) }
            CloudAccounts.shared = previous
            defaults.removePersistentDomain(forName: suite)
            SFTPTrust.answerForSmoke = nil
            try? known.removeAll()
        }
        showCloudSettings(nil)
        guard let settings = cloudSettings else { throw SmokeFailure.failed("No connection settings") }
        let keyText = try String(contentsOf: key, encoding: .utf8)
        try settings.fillSFTPForSmoke(host: host, port: port, user: user, start: root, keyText: keyText)
        func run(_ action: () -> Void) async throws -> String {
            action()
            try await waitForCondition("SFTP finished") { !settings.isBusyForSmoke }
            return settings.statusForSmoke
        }
        // The first time: asked about the key, which is then kept.
        var said = try await run { settings.testSFTPForSmoke() }
        guard said == L10n.text("cloud.sftp.connected"), SFTPTrust.shownForSmoke.count == 1,
              SFTPTrust.shownForSmoke[0].hasPrefix("trust \(host):\(port) SHA256:"),
              let first = known.entry(host: host, port: port) else {
            throw SmokeFailure.failed("First test: \(said), shown \(SFTPTrust.shownForSmoke)")
        }
        // A picture of the settings, for a person to look at the layout (only when asked for).
        if let capture = ProcessInfo.processInfo.environment["SFTP_SMOKE_CAPTURE"], let view = settings.window?.contentView,
           let picture = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: picture)
            try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: capture))
        }
        // Again: not asked.
        said = try await run { settings.testSFTPForSmoke() }
        guard said == L10n.text("cloud.sftp.connected"), SFTPTrust.shownForSmoke.count == 1 else {
            throw SmokeFailure.failed("Second test: \(said), shown \(SFTPTrust.shownForSmoke)")
        }
        // The server gets another key: refused, with the alert, without connecting.
        let rekey = Process(), output = Pipe()
        rekey.executableURL = URL(fileURLWithPath: "/bin/bash")
        rekey.arguments = [script.path, "rekey"]
        rekey.standardOutput = output
        try rekey.run(); rekey.waitUntilExit()
        let newFingerprint = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard rekey.terminationStatus == 0, newFingerprint.hasPrefix("SHA256:"), newFingerprint != first.fingerprint else {
            throw SmokeFailure.failed("The server's key was not replaced")
        }
        said = try await run { settings.testSFTPForSmoke() }
        guard said == L10n.text("sftp.error.changed"), SFTPTrust.shownForSmoke.count == 2,
              SFTPTrust.shownForSmoke[1] == "changed \(host):\(port) \(first.fingerprint) \(newFingerprint)",
              known.entry(host: host, port: port) == first else {
            throw SmokeFailure.failed("Changed key: \(said), shown \(SFTPTrust.shownForSmoke)")
        }
        // Forget: asked again, and the new key is kept.
        settings.forgetServerKeyForSmoke()
        guard settings.statusForSmoke == L10n.text("cloud.sftp.forgotten"), known.entry(host: host, port: port) == nil else {
            throw SmokeFailure.failed("Forget: \(settings.statusForSmoke)")
        }
        said = try await run { settings.testSFTPForSmoke() }
        guard said == L10n.text("cloud.sftp.connected"), SFTPTrust.shownForSmoke.count == 3,
              known.entry(host: host, port: port)?.fingerprint == newFingerprint else {
            throw SmokeFailure.failed("After Forget: \(said), shown \(SFTPTrust.shownForSmoke)")
        }
        // Connect: saved, the key in the Keychain only.
        var opened: URL?
        let onConnected = settings.onConnected
        settings.onConnected = { opened = $0 }
        defer { settings.onConnected = onConnected }
        settings.connectSFTPForSmoke()
        try await waitForCondition("SFTP connection saved") { opened != nil }
        guard let saved = accounts.connections.first, accounts.connections.count == 1, saved.provider == .sftp,
              saved.host == host, saved.sftpPort == port, saved.username == user,
              opened == RemoteLocation.url(connectionID: saved.id) else {
            throw SmokeFailure.failed("Saved: \(accounts.connections)")
        }
        let stored = try await accounts.credentials(for: saved.id)
        let preferences = defaults.dictionaryRepresentation().description + String(decoding: defaults.data(forKey: "cloudConnections") ?? Data(), as: UTF8.self)
        let keyBody = keyText.components(separatedBy: .newlines).filter { !$0.hasPrefix("-----") && !$0.isEmpty }.prefix(2).joined()
        guard stored.privateKey == keyText, stored.password == nil, !preferences.contains(keyBody), !preferences.contains("PRIVATE KEY") else {
            throw SmokeFailure.failed("The key is not only in the Keychain")
        }
        let rootText = root.split(separator: "/").joined(separator: "/")
        guard accounts.address(for: RemoteLocation.url(connectionID: saved.id, key: "a b/")) == "sftp://\(user)@\(host):\(port)/\(rootText)/a b/" else {
            throw SmokeFailure.failed("Address \(accounts.address(for: RemoteLocation.url(connectionID: saved.id)))")
        }
        settings.close()
        try await testSFTPBrowsing(connection: saved, root: root, script: script, browser: browser)
        // Removing it removes the credentials.
        try accounts.remove(saved.id)
        do { _ = try await accounts.credentials(for: saved.id); throw SmokeFailure.failed("Credentials left in the Keychain") }
        catch let failure as CloudFailure where failure.reason == .authenticationRequired {}
    }

    /// Browsing the saved connection in the window (7C.3), against the same throwaway sshd.
    private func testSFTPBrowsing(connection: CloudConnection, root: String, script: URL, browser: ExplorerWindowController) async throws {
        let fm = FileManager.default
        let folder = URL(fileURLWithPath: root).appendingPathComponent("Pasta ação", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("日本語 e acentuação".utf8).write(to: folder.appendingPathComponent("日本.txt"))
        try Data("olá sftp\n".utf8).write(to: URL(fileURLWithPath: root).appendingPathComponent("leia.txt"))
        try Data(count: 4096).write(to: URL(fileURLWithPath: root).appendingPathComponent("grande.bin"))
        try Data("x".utf8).write(to: URL(fileURLWithPath: root).appendingPathComponent(".oculto"))
        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: URL(fileURLWithPath: root).appendingPathComponent("leia.txt").path)
        func shell(_ argument: String) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [script.path, argument]
            process.standardOutput = FileHandle.nullDevice
            try process.run(); process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw SmokeFailure.failed("sftp-test-server.sh \(argument)") }
        }
        func names() -> [String] { browser.visibleEntries.map(\.name) }
        let top = RemoteLocation.url(connectionID: connection.id)
        let sheetsBefore = SFTPTrust.shownForSmoke.count
        if browser.session.showHidden { browser.toggleHidden(nil); try await waitForListing(browser) }

        // Listed in the window; the key was trusted in the settings, so nothing is asked.
        browser.navigate(.visit(top))
        try await waitForListing(browser)
        guard Set(names()) == ["leia.txt", "grande.bin", "Pasta ação"], SFTPTrust.shownForSmoke.count == sheetsBefore else {
            throw SmokeFailure.failed("SFTP listing: \(names()) \(browser.session.errorMessage ?? "")")
        }
        // Hidden items follow Show Hidden.
        browser.toggleHidden(nil); try await waitForListing(browser)
        guard names().contains(".oculto") else { throw SmokeFailure.failed("SFTP hidden: \(names())") }
        browser.toggleHidden(nil); try await waitForListing(browser)
        // Sorted by size and grouped by kind, as any folder.
        // Folders stay first; by size, smallest first, the small file comes before the big one
        // (by name it would come after).
        browser.table.sortDescriptors = [NSSortDescriptor(key: "size", ascending: true)]
        try await waitForCondition("SFTP sorted by size") { browser.visibleEntries.filter { !$0.isDirectory }.map(\.name) == ["leia.txt", "grande.bin"] }
        browser.setGrouping(.kind)
        try await waitForCondition("SFTP grouped") { browser.folderGrouping == .kind && browser.listRows.contains { if case .header = $0 { true } else { false } } }
        browser.setGrouping(.none)
        browser.table.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        // Into the Unicode folder and back.
        guard let inner = browser.visibleEntries.first(where: { $0.name == "Pasta ação" }) else { throw SmokeFailure.failed("No folder") }
        browser.navigate(.visit(inner.url)); try await waitForListing(browser)
        guard names() == ["日本.txt"], CloudAccounts.shared.address(for: browser.session.history.current.url).hasSuffix("/Pasta ação/") else {
            throw SmokeFailure.failed("SFTP inner: \(names())")
        }
        browser.navigate(.back); try await waitForListing(browser)
        guard browser.session.history.current.url == top else { throw SmokeFailure.failed("SFTP back") }

        // A file's copy is downloaded and opened (intercepted: no app opens).
        var opened: URL?
        FileCommands.shared.openedCopyForSmoke = { opened = $0 }
        defer { FileCommands.shared.openedCopyForSmoke = nil }
        guard let file = browser.visibleEntries.first(where: { $0.name == "leia.txt" }) else { throw SmokeFailure.failed("No file") }
        FileCommands.shared.claim(browser)
        FileCommands.shared.openRemote(file)
        try await waitForCondition("SFTP copy opened") { opened != nil }
        guard let copy = opened, (try? String(contentsOf: copy, encoding: .utf8)) == "olá sftp\n" else { throw SmokeFailure.failed("SFTP copy content") }
        try? fm.removeItem(at: copy.deletingLastPathComponent())

        // Properties, with the permissions.
        FileCommands.shared.properties(file)
        try await waitForCondition("SFTP permissions") { FileCommands.shared.propertiesTextForSmoke.contains("rw-r-----") }
        FileCommands.shared.propertiesWindow?.finish(.alertFirstButtonReturn)
        guard FileCommands.shared.propertiesTextForSmoke.contains("sftp://") else { throw SmokeFailure.failed("SFTP properties address") }

        try await testSFTPWriting(top: top, inner: inner.url, root: root, browser: browser)

        // An SFTP folder kept as a favorite shows in the group and opens.
        let shortcuts = ExplorerStyle.folderShortcuts
        _ = shortcuts.addFavorite(inner.url)
        defer { shortcuts.removeFavorite(inner.url) }
        guard shortcuts.isFavorite(inner.url) else { throw SmokeFailure.failed("SFTP favorite not kept") }
        browser.navigate(.visit(inner.url)); try await waitForListing(browser)
        guard names().contains("日本.txt") else { throw SmokeFailure.failed("SFTP favorite did not open") }

        // The server down: the message and Try Again; back up, Try Again lists.
        try shell("pause")
        browser.refresh(nil)
        try await waitForCondition("SFTP failure shown") { !browser.session.isLoading && browser.session.failure != nil }
        guard !browser.errorLabel.isHidden, browser.errorLabel.stringValue.contains(L10n.text("sftp.error.unreachable")),
              !browser.retryButton.isHidden else {
            throw SmokeFailure.failed("SFTP failure: \(browser.errorLabel.stringValue)")
        }
        try shell("resume")
        browser.retryButton.performClick(nil)
        try await waitForListing(browser)
        guard names().contains("日本.txt"), browser.retryButton.isHidden else { throw SmokeFailure.failed("SFTP Try Again: \(names())") }

        // A key never seen: the tree (in the background) never asks; two tabs together ask once.
        try SFTPKnownHosts.shared.forget(host: connection.host ?? "", port: connection.sftpPort)
        await SFTPBrowsing.sessions.forget(connection.id)
        let shown = SFTPTrust.shownForSmoke.count
        do {
            _ = try await ApplicationDirectoryReader(purpose: .background).entries(at: top, showHidden: false)
            throw SmokeFailure.failed("The tree connected to a key never seen")
        } catch let failure as SFTPFailure {
            guard SFTPTrust.shownForSmoke.count == shown else { throw SmokeFailure.failed("The tree asked: \(failure)") }
        }
        await SFTPBrowsing.sessions.forget(connection.id)
        let tabs = browser.workspace.tabs.count
        _ = browser.addTab(at: top)
        _ = browser.addTab(at: top)
        try await waitForCondition("Two SFTP tabs listed", timeout: .seconds(30)) {
            browser.workspace.tabs.suffix(2).allSatisfy { !$0.session.isLoading && $0.session.failure == nil && !$0.session.entries.isEmpty }
        }
        guard browser.workspace.tabs.count == tabs + 2, SFTPTrust.shownForSmoke.count == shown + 1 else {
            throw SmokeFailure.failed("Two tabs asked \(SFTPTrust.shownForSmoke.count - shown) times")
        }
        for tab in browser.workspace.tabs.suffix(2) { browser.closeTab(id: tab.id) }
        browser.navigate(.visit(URL(fileURLWithPath: NSTemporaryDirectory()))); try await waitForListing(browser)
        await SFTPBrowsing.sessions.forget(connection.id)
    }

    /// Writing on the server (7C.4): paste in, a conflict kept as "(2)", back to this Mac, moved
    /// within, New Folder discarded, rename onto a name in use, delete asked for good, a big upload
    /// stopped, and the commands of this Mac only staying off.
    private func testSFTPWriting(top: URL, inner: URL, root: String, browser: ExplorerWindowController) async throws {
        let fm = FileManager.default, commands = FileCommands.shared
        let here = fm.temporaryDirectory.appendingPathComponent("sftp-smoke-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try fm.createDirectory(at: here.appendingPathComponent("Pasta local/sub"), withIntermediateDirectories: true)
        try Data("de cá".utf8).write(to: here.appendingPathComponent("enviado.txt"))
        try Data("fundo".utf8).write(to: here.appendingPathComponent("Pasta local/sub/fundo.txt"))
        commands.errorsForSmoke = []
        var answers: [NSApplication.ModalResponse] = []
        commands.answerForSmoke = { _ in answers.isEmpty ? .alertFirstButtonReturn : answers.removeFirst() }
        commands.askedForSmoke = []
        defer {
            commands.answerForSmoke = nil; commands.errorsForSmoke = nil
            try? fm.removeItem(at: here)
        }
        let server = URL(fileURLWithPath: root)
        func idle() async throws { try await waitForCondition("SFTP operation", timeout: .seconds(30)) { !commands.isBusy } }
        func onServer(_ path: String) -> Bool { fm.fileExists(atPath: server.appendingPathComponent(path).path) }
        commands.claim(browser)

        // Paste a file and a folder in.
        guard commands.canTransfer([here.appendingPathComponent("enviado.txt")], to: top, move: false) else { throw SmokeFailure.failed("SFTP paste refused") }
        commands.transfer([here.appendingPathComponent("enviado.txt"), here.appendingPathComponent("Pasta local")], to: top, move: false)
        try await idle()
        guard (try? String(contentsOf: server.appendingPathComponent("enviado.txt"), encoding: .utf8)) == "de cá",
              onServer("Pasta local/sub/fundo.txt"), commands.errorsForSmoke == [] else {
            throw SmokeFailure.failed("SFTP paste: \(commands.errorsForSmoke ?? [])")
        }
        // Again: the conflict is asked, kept both as "(2)".
        answers = [.alertSecondButtonReturn]
        commands.transfer([here.appendingPathComponent("enviado.txt")], to: top, move: false)
        try await idle()
        guard onServer("enviado (2).txt"), commands.askedForSmoke.contains(where: { $0.hasPrefix(L10n.text("cloud.conflict.title")) }) else {
            throw SmokeFailure.failed("SFTP keep both: \(commands.askedForSmoke)")
        }
        // Back to this Mac (what a drag to a local list does), with an SFTP row draggable.
        browser.navigate(.reload); try await waitForListing(browser)
        guard let row = browser.visibleEntries.firstIndex(where: { $0.name == "enviado.txt" }).flatMap({ browser.row(forEntry: $0) }),
              browser.tableView(browser.table, pasteboardWriterForRow: row) != nil else { throw SmokeFailure.failed("SFTP row not draggable") }
        let back = here.appendingPathComponent("volta", isDirectory: true)
        try fm.createDirectory(at: back, withIntermediateDirectories: true)
        commands.transfer([RemoteLocation.url(connectionID: RemoteLocation.parse(top)!.connectionID, key: "Pasta local/")], to: back, move: false)
        try await idle()
        guard (try? String(contentsOf: back.appendingPathComponent("Pasta local/sub/fundo.txt"), encoding: .utf8)) == "fundo" else {
            throw SmokeFailure.failed("SFTP download: \(commands.errorsForSmoke ?? [])")
        }
        // Cut and paste within the server: a rename, nothing copied.
        let id = RemoteLocation.parse(top)!.connectionID
        let moving = FileEntry(url: RemoteLocation.url(connectionID: id, key: "enviado (2).txt"), name: "enviado (2).txt", isDirectory: false)
        guard commands.canCut([moving]), commands.canTransfer([moving.url], to: inner, move: true),
              !commands.canTransfer([moving.url], to: back, move: true) else { throw SmokeFailure.failed("SFTP cut rules") }
        commands.transfer([moving.url], to: inner, move: true)
        try await idle()
        guard onServer("Pasta ação/enviado (2).txt"), !onServer("enviado (2).txt") else { throw SmokeFailure.failed("SFTP move") }
        // New Folder, made at once; Escape takes it away while empty.
        guard commands.canCreateFolder(in: top) else { throw SmokeFailure.failed("SFTP New Folder off") }
        commands.newFolder(in: top)
        try await idle()
        let made = L10n.text("folder.default")
        guard onServer(made) else { throw SmokeFailure.failed("SFTP New Folder: \(commands.errorsForSmoke ?? [])") }
        commands.discardNewFolder(RemoteLocation.url(connectionID: id, key: made + "/"))
        try await idle()
        guard !onServer(made) else { throw SmokeFailure.failed("SFTP New Folder not discarded") }
        // Rename onto a name in use: refused, nothing replaced.
        let renaming = FileEntry(url: RemoteLocation.url(connectionID: id, key: "enviado.txt"), name: "enviado.txt", isDirectory: false)
        commands.rename(renaming, to: "leia.txt")
        try await idle()
        guard onServer("enviado.txt"), (try? String(contentsOf: server.appendingPathComponent("leia.txt"), encoding: .utf8)) == "olá sftp\n",
              commands.errorsForSmoke?.last == L10n.text("error.conflict") else {
            throw SmokeFailure.failed("SFTP rename conflict: \(commands.errorsForSmoke ?? [])")
        }
        commands.rename(renaming, to: "renomeado.txt")
        try await idle()
        guard onServer("renomeado.txt"), !onServer("enviado.txt") else { throw SmokeFailure.failed("SFTP rename") }
        // Delete: always asked, saying it is for good; Cancel changes nothing, Delete deletes.
        let savedConfirm = ExplorerStyle.browserPreferences.confirmDeletion
        ExplorerStyle.browserPreferences.confirmDeletion = false
        defer { ExplorerStyle.browserPreferences.confirmDeletion = savedConfirm }
        let doomed = FileEntry(url: RemoteLocation.url(connectionID: id, key: "Pasta local/"), name: "Pasta local", isDirectory: true)
        commands.askedForSmoke = []
        answers = [.alertFirstButtonReturn]
        commands.trash([doomed])
        try await idle()
        guard onServer("Pasta local/sub/fundo.txt"), commands.askedForSmoke.last?.contains(L10n.text("sftp.delete.final")) == true else {
            throw SmokeFailure.failed("SFTP delete not asked: \(commands.askedForSmoke)")
        }
        answers = [.alertSecondButtonReturn]
        commands.trash([doomed])
        try await idle()
        guard !onServer("Pasta local") else { throw SmokeFailure.failed("SFTP delete: \(commands.errorsForSmoke ?? [])") }
        // A big upload stopped: nothing half-written left.
        let big = here.appendingPathComponent("grande-envio.bin")
        try Data(count: 128 * 1024 * 1024).write(to: big)
        commands.transfer([big], to: top, move: false)
        try await waitForCondition("SFTP upload under way") {
            ((try? fm.contentsOfDirectory(atPath: root)) ?? []).contains { $0.hasPrefix(".grande-envio.bin.") }
        }
        commands.cancelAllForSmoke()
        try await idle()
        let leftovers = ((try? fm.contentsOfDirectory(atPath: root)) ?? []).filter { $0.contains("grande-envio") }
        guard leftovers.isEmpty else { throw SmokeFailure.failed("SFTP stopped upload left \(leftovers)") }
        // The commands of this Mac only stay off for an item on the server.
        browser.navigate(.reload); try await waitForListing(browser)
        guard let index = browser.visibleEntries.firstIndex(where: { $0.name == "renomeado.txt" }) else { throw SmokeFailure.failed("No renamed file") }
        browser.selectEntries(IndexSet(integer: index))
        let localOnly: [Selector] = [#selector(ExplorerWindowController.duplicateFiles(_:)), #selector(ExplorerWindowController.makeAliases(_:)),
                                     #selector(ExplorerWindowController.compressFiles(_:)), #selector(ExplorerWindowController.openWith(_:)),
                                     #selector(ExplorerWindowController.extractFile(_:))]
        for action in localOnly {
            let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
            item.target = browser
            browser.table.menu?.addItem(item)
            defer { browser.table.menu?.removeItem(item) }
            guard !browser.validateMenuItem(item) else { throw SmokeFailure.failed("\(action) on for an SFTP item") }
        }
    }

    private func testNetwork(_ browser: ExplorerWindowController) async throws {
        var mounted: [URL] = []
        SystemVolumeController.mountForSmoke = { mounted.append($0) }
        defer { SystemVolumeController.mountForSmoke = nil; SystemVolumeController.ftpAnswerForSmoke = nil }
        let volumes = browser.systemVolumes
        for (input, expected) in [("SMB://NAS/Fotos/", "smb://nas/Fotos"), ("nfs://server.local/exports/data", "nfs://server.local/exports/data"),
                                  ("https://cloud.example.com/dav/files", "https://cloud.example.com/dav/files"), ("http://127.0.0.1:8088/dav", "http://127.0.0.1:8088/dav")] {
            mounted.removeAll()
            volumes.connect(input)
            guard mounted.map(\.absoluteString) == [expected] else { throw SmokeFailure.failed("\(input) mounted \(mounted)") }
        }
        // SFTP: the app's own connection, its settings filled in from the address; nothing mounted.
        mounted.removeAll()
        volumes.connect("sftp://ana@Files.Example.org:2222/srv/dados")
        guard mounted.isEmpty, volumes.lastMessageForSmoke == "sftp:files.example.org",
              let settings = cloudSettings, settings.window?.isVisible == true,
              settings.sftpFieldsForSmoke == ["files.example.org", "2222", "ana", "/srv/dados"] else {
            throw SmokeFailure.failed("sftp:// did not open the settings filled in: \(cloudSettings?.sftpFieldsForSmoke ?? [])")
        }
        settings.close()
        // AFP: explained, nothing mounted; an identity in the address is refused.
        for (input, key) in [("afp://old-mac/Share", "server.afp"), ("smb://me:secret@nas/Share", "server.address")] {
            mounted.removeAll()
            volumes.connect(input)
            guard mounted.isEmpty, volumes.lastMessageForSmoke == L10n.text(key) else {
                throw SmokeFailure.failed("\(input): mounted \(mounted), said \(volumes.lastMessageForSmoke ?? "nothing")")
            }
        }
        // FTP: asked about the first time; refused, nothing is mounted; accepted, it is, and not asked again.
        SystemVolumeController.ftpAnswerForSmoke = false
        mounted.removeAll()
        volumes.connect("ftp://ftp.example.org/pub")
        guard mounted.isEmpty, volumes.lastMessageForSmoke == L10n.format("server.ftp_warning", "ftp.example.org") else { throw SmokeFailure.failed("FTP not asked about") }
        SystemVolumeController.ftpAnswerForSmoke = true
        volumes.connect("ftp://ftp.example.org/pub")
        guard mounted.map(\.absoluteString) == ["ftp://ftp.example.org/pub"] else { throw SmokeFailure.failed("FTP accepted but not mounted") }
        SystemVolumeController.ftpAnswerForSmoke = false
        mounted.removeAll()
        volumes.connect("ftp://ftp.example.org/pub")
        guard mounted.count == 1 else { throw SmokeFailure.failed("FTP asked again for a recent server") }
        // The recent servers, newest first, with every protocol, in the smoke test's own preferences.
        let recent = SystemVolumeController.defaults.stringArray(forKey: "network.recentServers") ?? []
        guard recent.first == "ftp://ftp.example.org/pub", recent.contains("smb://nas/Fotos"), recent.contains("nfs://server.local/exports/data"),
              SystemVolumeController.defaults !== UserDefaults.standard else {
            throw SmokeFailure.failed("Recent servers: \(recent)")
        }
    }

    /// Grouping, with the date groups made against a clock given here.
    private func testGrouping(root: URL, browser: ExplorerWindowController) async throws {
        let fm = FileManager.default
        let folder = root.appendingPathComponent("Grouping")
        try fm.createDirectory(at: folder.appendingPathComponent("Pasta"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        var calendar = Calendar.current
        calendar.locale = L10n.current.locale
        let today = calendar.date(from: DateComponents(year: 2026, month: 11, day: 18, hour: 12))!
        ExplorerWindowController.groupingClockForSmoke = { today }
        defer { ExplorerWindowController.groupingClockForSmoke = nil }
        func make(_ name: String, size: Int, daysAgo: Double) throws {
            let url = folder.appendingPathComponent(name)
            if !fm.fileExists(atPath: url.path) { try Data(repeating: 1, count: size).write(to: url) }
            try fm.setAttributes([.modificationDate: today.addingTimeInterval(-daysAgo * 86_400 - 3_600)], ofItemAtPath: url.path)
        }
        try make("today.txt", size: 10, daysAgo: 0)
        try make("empty.txt", size: 0, daysAgo: 0)
        try make("yesterday.txt", size: 20 * 1024, daysAgo: 1)
        try make("big.bin", size: 2 * 1024 * 1024, daysAgo: 1)
        try make("Pasta", size: 0, daysAgo: 1)
        try make("old.txt", size: 5, daysAgo: 2_000)
        browser.setViewMode(.details)
        browser.navigate(.visit(folder)); try await waitForListing(browser)
        guard browser.folderGrouping == .none, browser.listGroups.isEmpty else { throw SmokeFailure.failed("A new folder started grouped") }
        func groups() -> [String] { browser.listGroups.map(\.id) }
        func id(_ name: String) -> String { folder.appendingPathComponent(name).explorerIdentity }
        func row(_ name: String) -> Int? { browser.row(forID: id(name)) }
        func idle() async throws { try await Task.sleep(for: .milliseconds(300)); try await waitForListing(browser) }
        // From View > Group By, as a menu item.
        let items = ExplorerWindowController.groupItems(target: browser)
        guard let byDate = items.first(where: { $0.title == L10n.text("group.by.modified") }), browser.validateMenuItem(byDate) else {
            throw SmokeFailure.failed("Group By > Date modified missing or disabled in Details")
        }
        browser.groupBy(byDate)
        guard groups() == ["modified.today", "modified.yesterday", "modified.longAgo"], browser.listGroups.map(\.count) == [2, 3, 1],
              browser.validateMenuItem(byDate), byDate.state == .on else {
            throw SmokeFailure.failed("Date groups: \(groups()) \(browser.listGroups.map(\.count))")
        }
        guard browser.tableView(browser.table, isGroupRow: 0), !browser.tableView(browser.table, isGroupRow: 1),
              !browser.tableView(browser.table, shouldSelectRow: 0), browser.table.numberOfRows == 9,
              let header = browser.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? GroupHeaderView,
              header.title.stringValue == L10n.text("group.modified.today") + " (" + L10n.current.number(2) + ")" else {
            throw SmokeFailure.failed("Header rows: \(browser.table.numberOfRows) rows, \(String(describing: browser.table.view(atColumn: 0, row: 0, makeIfNecessary: true)))")
        }
        // Select All and the arrows pass over the headers.
        browser.window?.makeFirstResponder(browser.table)
        browser.table.selectAll(nil)
        let headers = IndexSet([0, 3, 7])
        guard browser.selectedEntryIndexes.count == 6, browser.table.selectedRowIndexes.isDisjoint(with: headers) else {
            throw SmokeFailure.failed("Select All took \(Array(browser.table.selectedRowIndexes))")
        }
        func arrow(_ code: UInt16) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: 0,
                                         windowNumber: browser.window?.windowNumber ?? 0, context: nil,
                                         characters: String(UnicodeScalar(code == 125 ? NSDownArrowFunctionKey : NSUpArrowFunctionKey)!),
                                         charactersIgnoringModifiers: String(UnicodeScalar(code == 125 ? NSDownArrowFunctionKey : NSUpArrowFunctionKey)!),
                                         isARepeat: false, keyCode: code)!
            browser.table.keyDown(with: event)
        }
        browser.table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        arrow(125)
        guard browser.table.selectedRow == 4 else { throw SmokeFailure.failed("Down from the end of a group went to row \(browser.table.selectedRow)") }
        arrow(126)
        guard browser.table.selectedRow == 2 else { throw SmokeFailure.failed("Up into the group above went to row \(browser.table.selectedRow)") }
        // Collapsed: its items are not rows, nor selected; expanded again.
        browser.table.selectRowIndexes(IndexSet([1, 4]), byExtendingSelection: false)
        browser.toggleGroup("modified.yesterday")
        guard browser.table.numberOfRows == 6, row("yesterday.txt") == nil, browser.selectedListEntries.count == 1 else {
            throw SmokeFailure.failed("Collapsing left \(browser.table.numberOfRows) rows, \(browser.selectedListEntries.map(\.name)) selected")
        }
        browser.toggleGroup("modified.yesterday")
        guard browser.table.numberOfRows == 9, row("yesterday.txt") != nil else { throw SmokeFailure.failed("Expanding again") }
        // A drop on a header goes into the folder shown.
        let board = NSPasteboard(name: .init("MyExplorer.GroupingSmoke.\(UUID())"))
        defer { board.releaseGlobally() }
        let source = root.appendingPathComponent("grouping-drop.txt")
        try Data("d".utf8).write(to: source)
        defer { try? fm.removeItem(at: source) }
        board.clearContents(); board.writeObjects([source as NSURL])
        let info = SmokeDraggingInfo(pasteboard: board, window: browser.window)
        guard !browser.tableView(browser.table, validateDrop: info, proposedRow: 3, proposedDropOperation: .on).isEmpty else {
            throw SmokeFailure.failed("A drop on a header was refused")
        }
        // A collapsed group stays collapsed through a new reading of the folder.
        browser.toggleGroup("modified.longAgo")
        try make("new.txt", size: 1, daysAgo: 0)
        try await waitForCondition("new item listed in its group") { row("new.txt") != nil && browser.listGroups.first?.count == 3 }
        guard row("old.txt") == nil, groups().contains("modified.longAgo") else { throw SmokeFailure.failed("A new reading expanded the collapsed group") }
        browser.toggleGroup("modified.longAgo")
        // After a deletion, the next item in the order shown, across a header.
        browser.table.deselectAll(nil)
        let lastToday = browser.listGroups[0].indexes.last.map { browser.visibleEntries[$0] }
        let firstYesterday = browser.listGroups[1].indexes.first.map { browser.visibleEntries[$0] }
        let beforeLast = browser.listGroups[0].indexes.dropLast().last.map { browser.visibleEntries[$0] }
        guard let lastToday, let firstYesterday, let beforeLast else { throw SmokeFailure.failed("Groups too small for the deletion check") }
        browser.itemsRemoved([lastToday.id])
        guard let anchor = browser.deletionAnchorForSmoke, anchor.below == firstYesterday.id, anchor.above == beforeLast.id else {
            throw SmokeFailure.failed("After a deletion: \(String(describing: browser.deletionAnchorForSmoke)), wanted \(firstYesterday.name) below and \(beforeLast.name) above")
        }
        browser.navigate(.reload); try await waitForListing(browser)
        // Size, kind and tag.
        browser.setGrouping(.size)
        guard groups() == ["size.empty", "size.tiny", "size.small", "size.medium", "size.unspecified"] else { throw SmokeFailure.failed("Size groups: \(groups())") }
        browser.setGrouping(.kind)
        guard groups().first == "kind.folder" else { throw SmokeFailure.failed("Kind groups: \(groups())") }
        for (name, tag) in [("today.txt", "Projeto\n4"), ("old.txt", "Casa\n6")] {
            let data = try PropertyListSerialization.data(fromPropertyList: [tag], format: .binary, options: 0)
            _ = data.withUnsafeBytes { setxattr(folder.appendingPathComponent(name).path, FinderTags.attribute, $0.baseAddress, data.count, 0, XATTR_NOFOLLOW) }
        }
        try await idle()
        browser.setGrouping(.tags)
        try await waitForCondition("tag groups") { groups() == ["tags.casa", "tags.projeto", "tags.none"] }
        // Kept for the folder: away and back.
        browser.setGrouping(.modified)
        browser.navigate(.visit(root)); try await waitForListing(browser)
        guard browser.listGroups.isEmpty else { throw SmokeFailure.failed("The grouping leaked into another folder") }
        browser.navigate(.visit(folder)); try await waitForListing(browser)
        guard browser.folderGrouping == .modified, groups().first == "modified.today" else { throw SmokeFailure.failed("The grouping was not kept for the folder") }
        // The icon views that fill rows: the same groups, with headers over their rows.
        for mode in [FileViewMode.largeIcons, .smallIcons] {
            browser.table.deselectAll(nil)
            browser.setViewMode(mode)
            browser.grid.settle()
            let geometry = browser.grid.currentGeometry
            let headers = browser.grid.headerViewsForSmoke
            guard groups().first == "modified.today", headers.count == browser.listGroups.count,
                  headers.first?.frame == geometry.headerFrame(at: 0), geometry.headerFrame(at: 0).minY == GridGeometry.defaultInset,
                  geometry.frame(at: 0).minY == GridGeometry.defaultInset + FileGridView.headerHeight,
                  headers.first?.title.stringValue == L10n.text("group.modified.today") + " (" + L10n.current.number(browser.listGroups[0].count) + ")",
                  browser.validateMenuItem(byDate) else {
                throw SmokeFailure.failed("\(mode) groups: \(groups()), \(headers.count) headers at \(headers.first?.frame ?? .zero)")
            }
            // Select All takes the items only; the arrows cross into the next group.
            browser.window?.makeFirstResponder(browser.grid)
            browser.grid.selectAll(nil)
            guard browser.selectedEntryIndexes.count == browser.visibleEntries.count else { throw SmokeFailure.failed("\(mode): Select All took \(browser.selectedEntryIndexes.count)") }
            let lastOfFirst = browser.listGroups[0].indexes.last!
            browser.selectEntries(IndexSet(integer: lastOfFirst))
            let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: 0,
                                        windowNumber: browser.window?.windowNumber ?? 0, context: nil,
                                        characters: String(UnicodeScalar(NSDownArrowFunctionKey)!), charactersIgnoringModifiers: String(UnicodeScalar(NSDownArrowFunctionKey)!),
                                        isARepeat: false, keyCode: 125)!
            browser.grid.keyDown(with: down)
            guard let moved = browser.selectedEntryIndexes.first, browser.listGroups[1].indexes.contains(moved) else {
                throw SmokeFailure.failed("\(mode): down from the first group went to \(browser.selectedListEntries.map(\.name))")
            }
            // A click on a header collapses its group; again expands it.
            let shownBefore = browser.gridItems.count
            headers[1].onToggle?()
            guard browser.gridItems.count == shownBefore - browser.listGroups[1].count, browser.grid.headerViewsForSmoke[1].disclosure.state == .off else {
                throw SmokeFailure.failed("\(mode): collapsing from the header")
            }
            browser.grid.headerViewsForSmoke[1].onToggle?()
            guard browser.gridItems.count == shownBefore else { throw SmokeFailure.failed("\(mode): expanding from the header") }
            // A drop on a header goes into the folder shown.
            browser.grid.settle()
            let headerFrame = browser.grid.currentGeometry.headerFrame(at: 1)
            var gridInfo = SmokeDraggingInfo(pasteboard: board, window: browser.window)
            gridInfo.draggingLocation = browser.grid.convert(NSPoint(x: headerFrame.midX, y: headerFrame.midY), to: nil)
            var path = NSIndexPath(forItem: 0, inSection: 0)
            var operation = NSCollectionView.DropOperation.on
            let accepted = withUnsafeMutablePointer(to: &path) { pointer in
                browser.collectionView(browser.grid, validateDrop: gridInfo, proposedIndexPath: AutoreleasingUnsafeMutablePointer(pointer), dropOperation: &operation)
            }
            guard !accepted.isEmpty, browser.grid.headerIndex(at: NSPoint(x: headerFrame.midX, y: headerFrame.midY)) == 1 else {
                throw SmokeFailure.failed("\(mode): a drop on a header was refused")
            }
            _ = gridInfo
        }
        // Between the icons and Details: the groups, the collapsed ones and the selection stay.
        browser.toggleGroup("modified.longAgo")
        let kept = browser.listGroups[1].indexes.first!
        browser.selectEntries(IndexSet(integer: kept))
        let keptName = browser.visibleEntries[kept].name
        browser.setViewMode(.details)
        guard groups().first == "modified.today", row("old.txt") == nil, browser.selectedListEntries.map(\.name) == [keptName] else {
            throw SmokeFailure.failed("Back in Details: \(groups()), old.txt row \(String(describing: row("old.txt"))), selected \(browser.selectedListEntries.map(\.name))")
        }
        browser.setViewMode(.largeIcons)
        guard browser.grid.headerViewsForSmoke.last?.disclosure.state == .off, browser.selectedListEntries.map(\.name) == [keptName] else {
            throw SmokeFailure.failed("Back in the icons: the collapsed group or the selection was lost")
        }
        browser.toggleGroup("modified.longAgo")
        // List fills columns: no groups there, and the menu says where they are.
        browser.setViewMode(.list)
        guard browser.listGroups.isEmpty, browser.table.numberOfRows == browser.visibleEntries.count, !browser.validateMenuItem(byDate),
              byDate.toolTip == L10n.text("group.unavailable_mode") else {
            throw SmokeFailure.failed("List grouped or the menu enabled there")
        }
        browser.setViewMode(.details)
        guard groups().first == "modified.today" else { throw SmokeFailure.failed("Details lost its groups after List") }
        browser.setGrouping(.none)
        guard browser.listGroups.isEmpty, ExplorerStyle.folderGroupings.grouping(for: folder.explorerIdentity) == .none else { throw SmokeFailure.failed("Grouping not cleared") }
    }

    /// Tags: the attribute written here directly, as the Finder writes it.
    private func testTags(root: URL, browser: ExplorerWindowController) async throws {
        let fm = FileManager.default
        let folder = root.appendingPathComponent("Tags")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        func write(_ name: String, _ strings: [String]) throws {
            let url = folder.appendingPathComponent(name)
            if !fm.fileExists(atPath: url.path) { try Data().write(to: url) }
            let data = try PropertyListSerialization.data(fromPropertyList: strings, format: .binary, options: 0)
            guard data.withUnsafeBytes({ setxattr(url.path, FinderTags.attribute, $0.baseAddress, data.count, 0, XATTR_NOFOLLOW) }) == 0 else {
                throw SmokeFailure.failed("Could not tag \(name)")
            }
        }
        let red = L10n.text("tag.color.red"), green = L10n.text("tag.color.green")
        try write("red.txt", [red + "\n6"])
        try write("custom.txt", ["Projeto\n4"])
        try write("plain.txt", ["SemCor\n0"])
        try write("four.txt", ["a\n6", "b\n7", "c\n2", "d\n4"])
        try Data().write(to: folder.appendingPathComponent("none.txt"))
        browser.setViewMode(.details)
        browser.navigate(.visit(folder)); try await waitForListing(browser)
        func id(_ name: String) -> String { folder.appendingPathComponent(name).explorerIdentity }
        func cell(_ name: String) -> FileNameCell? {
            guard let row = browser.row(forID: id(name)) else { return nil }
            let column = browser.table.column(withIdentifier: NSUserInterfaceItemIdentifier("name"))
            return browser.table.view(atColumn: column, row: row, makeIfNecessary: true) as? FileNameCell
        }
        func colors(_ name: String) -> [NSColor] { cell(name)?.tagDots.colors ?? [] }
        try await waitForCondition("tags read") {
            !browser.tagReadingPending && browser.tagsShown(for: id("four.txt")).count == 4 && colors("red.txt") == [.systemRed]
        }
        print("Tags read: \(browser.lastTagBatch.count) items in \(browser.lastTagBatch.duration)")
        guard colors("custom.txt") == [.systemBlue], colors("plain.txt").isEmpty, colors("none.txt").isEmpty,
              colors("four.txt") == [.systemRed, .systemOrange, .systemGreen],
              cell("plain.txt")?.tagDots.accessibilityLabel() == L10n.format("tag.accessibility", "SemCor"),
              cell("four.txt")?.tagDots.accessibilityLabel() == L10n.format("tag.accessibility", "a, b, c, d"),
              cell("none.txt")?.tagDots.isAccessibilityElement() == false else {
            throw SmokeFailure.failed("Tag dots: custom \(colors("custom.txt")), plain \(colors("plain.txt")), four \(colors("four.txt")), label \(cell("plain.txt")?.tagDots.accessibilityLabel() ?? "nil")")
        }
        // Seen tags: the custom ones, not the system colour names.
        let seen = FinderTagStyle.seen.tags.map(\.name)
        guard seen.contains("Projeto"), seen.contains("SemCor"), !seen.contains(red) else { throw SmokeFailure.failed("Seen tags: \(seen)") }
        // Added through the gate, as the tag editor does: the colour of its system name, the others kept.
        let custom = folder.appendingPathComponent("custom.txt")
        let color = FinderTagStyle.color(forNew: green)
        try await AppAutomation.commands.changeTag(green, add: true, color: color, at: custom)
        NotificationCenter.default.post(name: SearchTagEditor.tagsChanged, object: nil, userInfo: ["urls": [custom]])
        try await waitForCondition("new tag shown") { colors("custom.txt") == [.systemBlue, .systemGreen] }
        guard try FinderTags.readDetailed(custom) == [FinderTag(name: "Projeto", color: .blue), FinderTag(name: green, color: .green)] else {
            throw SmokeFailure.failed("Adding a tag changed the others: \(try FinderTags.readDetailed(custom))")
        }
        // Changed outside the app (only the attribute): the folder is read again and the dots follow.
        try write("plain.txt", ["Azul\n4"])
        try await waitForCondition("outside change shown") { colors("plain.txt") == [.systemBlue] }
        // The grid.
        browser.setViewMode(.largeIcons)
        try await waitForCondition("grid dots") {
            browser.grid.visibleItems().contains { item in
                guard let item = item as? FileGridItem, item.entryID == id("four.txt") else { return false }
                return item.cell.tagDots.colors == [.systemRed, .systemOrange, .systemGreen]
            }
        }
        browser.setViewMode(.details)
        // The tree's Tags section: the seven colours in the Finder's order, then the tags seen.
        try await waitForCondition("Tags section with the seen tags") { browser.tree.tagsForSmoke.contains { $0.tag.name == "Projeto" } }
        let section = browser.tree.tagsForSmoke
        let colours = section.filter { !$0.seen }.map(\.tag)
        let expected = FinderTagStyle.systemColors.map { FinderTag(name: FinderTagStyle.name($0), color: $0) }
        let seenNames = section.filter(\.seen).map(\.tag.name)
        guard colours == expected, seenNames == seenNames.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }),
              section.contains(where: { $0.seen && $0.tag == FinderTag(name: "Projeto", color: .blue) }),
              !seenNames.contains(where: { name in expected.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame } }) else {
            throw SmokeFailure.failed("Tags section: \(section.map { "\($0.tag.name)/\($0.tag.color)/\($0.seen)" })")
        }
        // Only a seen tag has a menu; removing it takes it out of the section.
        guard browser.tree.tagMenuForSmoke(red) == nil, let menu = browser.tree.tagMenuForSmoke("SemCor"),
              let remove = menu.items.first, remove.title == L10n.text("tags.remove") else { throw SmokeFailure.failed("Tag menus") }
        _ = (remove.target as? NSObject)?.perform(remove.action, with: remove)
        try await waitForCondition("seen tag removed") {
            !browser.tree.tagsForSmoke.contains { $0.tag.name == "SemCor" } && !FinderTagStyle.seen.tags.contains { $0.name == "SemCor" }
        }
        // A click searches the Mac for the tag, keeping no search.
        let original = browser.tree.onSavedSearch
        defer { browser.tree.onSavedSearch = original }
        var opened: ExplorerSavedSearch?
        browser.tree.onSavedSearch = { opened = $0 }
        let kept = ExplorerSearchLibrary().searches.count
        browser.tree.openTagForSmoke(red)
        guard let spec = opened?.spec, spec.scope == .computer, spec.tag == red, spec.name.isEmpty, spec.content.isEmpty,
              ExplorerSearchLibrary().searches.count == kept else {
            throw SmokeFailure.failed("A tag click opened \(String(describing: opened?.spec))")
        }
    }

    /// Spring-loaded folders, with the setting and the clock given here (nothing written to the
    /// system's preferences) and the drag simulated through validateDrop and acceptDrop.
    private func testSpringLoading(root: URL, browser: ExplorerWindowController) async throws {
        let fm = FileManager.default
        let folder = root.appendingPathComponent("Spring")
        let source = root.appendingPathComponent("SpringSource")
        for path in ["A/B", "Other"] { try fm.createDirectory(at: folder.appendingPathComponent(path), withIntermediateDirectories: true) }
        for index in 0..<60 { try Data().write(to: folder.appendingPathComponent(String(format: "f%02d.txt", index))) }
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        let item = source.appendingPathComponent("dropped.txt")
        try Data("d".utf8).write(to: item)
        defer { try? fm.removeItem(at: folder); try? fm.removeItem(at: source) }
        var now = Date(timeIntervalSinceReferenceDate: 0)
        ExplorerWindowController.springClockForSmoke = { now }
        ExplorerWindowController.springSettingsForSmoke = SpringLoadingSettings(enabled: true, delay: 0.5)
        defer { ExplorerWindowController.springClockForSmoke = nil; ExplorerWindowController.springSettingsForSmoke = nil }
        browser.setViewMode(.details)
        // A history with a Forward entry, to see it kept.
        browser.navigate(.visit(folder.appendingPathComponent("Other"))); try await waitForListing(browser)
        browser.navigate(.visit(folder)); try await waitForListing(browser)
        browser.navigate(.back); try await waitForListing(browser)
        browser.navigate(.visit(folder)); try await waitForListing(browser)
        browser.navigate(.visit(folder.appendingPathComponent("Other"))); try await waitForListing(browser)
        browser.navigate(.back); try await waitForListing(browser)
        func here() -> String { browser.session.history.current.url.standardizedFileURL.path }
        /// The item's index, as the grid counts.
        func itemIndex(_ name: String) throws -> Int {
            guard let index = browser.visibleEntries.firstIndex(where: { $0.name == name }) else { throw SmokeFailure.failed("Missing \(name) in \(here())") }
            return index
        }
        /// The item's row in the list.
        func row(_ name: String) throws -> Int {
            guard let row = browser.row(forEntry: try itemIndex(name)) else { throw SmokeFailure.failed("\(name) has no row in \(here())") }
            return row
        }
        let board = NSPasteboard(name: .init("MyExplorer.SpringSmoke.\(UUID())"))
        defer { board.releaseGlobally() }
        board.clearContents()
        guard board.writeObjects([item as NSURL]) else { throw SmokeFailure.failed("No drag payload") }
        let info = SmokeDraggingInfo(pasteboard: board, window: browser.window)
        @discardableResult
        func hover(_ name: String?, after seconds: TimeInterval) throws -> NSDragOperation {
            now = now.addingTimeInterval(seconds)
            let target = try name.map(row) ?? -1
            return browser.tableView(browser.table, validateDrop: info, proposedRow: target, proposedDropOperation: target < 0 ? .above : .on)
        }
        func settle() async throws { try await Task.sleep(for: .milliseconds(150)); try await waitForListing(browser) }
        let start = folder.standardizedFileURL.path
        // On a file, nothing opens.
        try hover("f00.txt", after: 0); try hover("f00.txt", after: 2); try await settle()
        guard here() == start else { throw SmokeFailure.failed("A file opened by spring loading") }
        // Moving to another folder before the delay starts over.
        guard try !hover("A", after: 0).isEmpty else { throw SmokeFailure.failed("Folder A refuses the drop") }
        try hover("Other", after: 0.4); try hover("Other", after: 0.4); try await settle()
        guard here() == start else { throw SmokeFailure.failed("A folder opened before the delay") }
        browser.endSpringLoading(dropped: false); try await settle()
        // Turned off: never.
        ExplorerWindowController.springSettingsForSmoke = SpringLoadingSettings(enabled: false)
        try hover("A", after: 0); try hover("A", after: 5); try await settle()
        guard here() == start else { throw SmokeFailure.failed("Spring loading opened a folder while turned off") }
        browser.endSpringLoading(dropped: false)
        ExplorerWindowController.springSettingsForSmoke = SpringLoadingSettings(enabled: true, delay: 0.5)
        // Two folders opened, then cancelled: back with the selection, scroll and history.
        browser.table.selectRowIndexes(IndexSet(integer: try row("f40.txt")), byExtendingSelection: false)
        browser.table.scrollRowToVisible(try row("f59.txt"))
        try await Task.sleep(for: .milliseconds(200))
        let before = browser.session.history
        let offset = browser.listOffset
        func jump(_ name: String, into path: String) async throws {
            try hover(name, after: 0); try hover(name, after: 0.6)
            try await waitForCondition("opened \(name)") { here() == path && !browser.session.isLoading }
        }
        try await jump("A", into: start + "/A")
        try await jump("B", into: start + "/A/B")
        browser.endSpringLoading(dropped: false)
        try await waitForCondition("back where the drag began") { here() == start && !browser.session.isLoading }
        try await Task.sleep(for: .milliseconds(300))
        let after = browser.session.history
        guard after.back.map(\.url) == before.back.map(\.url), after.forward.map(\.url) == before.forward.map(\.url),
              after.current.selectedPaths == [folder.appendingPathComponent("f40.txt").explorerIdentity],
              abs(browser.listOffset - offset) < 2, offset > 0 else {
            throw SmokeFailure.failed("Cancel did not restore: back \(after.back.count)/\(before.back.count), forward \(after.forward.count)/\(before.forward.count), selection \(after.current.selectedPaths), offset \(browser.listOffset)/\(offset)")
        }
        // Opened twice, then dropped: it stays, the copy lands there, and Back retraces.
        try await jump("A", into: start + "/A")
        try await jump("B", into: start + "/A/B")
        guard browser.tableView(browser.table, acceptDrop: info, row: -1, dropOperation: .on) else { throw SmokeFailure.failed("Drop refused after spring loading") }
        browser.endSpringLoading(dropped: true)
        try await waitForCondition("dropped into B") {
            !FileCommands.shared.isBusy && fm.fileExists(atPath: folder.appendingPathComponent("A/B/dropped.txt").path)
        }
        guard here() == start + "/A/B" else { throw SmokeFailure.failed("The window left the folder of the drop") }
        browser.navigate(.back); try await waitForListing(browser)
        guard here() == start + "/A" else { throw SmokeFailure.failed("Back after the drop went to \(here())") }
        browser.navigate(.back); try await waitForListing(browser)
        guard here() == start else { throw SmokeFailure.failed("Second Back went to \(here())") }
        try await Task.sleep(for: .milliseconds(300)); try await waitForListing(browser)
        // A drag from the list itself: the folder opens, the cancel comes back, the item untouched.
        let own = NSPasteboard(name: .init("MyExplorer.SpringSmoke.Own.\(UUID())"))
        defer { own.releaseGlobally() }
        guard let writer = browser.tableView(browser.table, pasteboardWriterForRow: try row("f10.txt")), own.writeObjects([writer]) else {
            throw SmokeFailure.failed("No payload from the list")
        }
        let internalInfo = SmokeDraggingInfo(pasteboard: own, window: browser.window, source: browser.table)
        now = now.addingTimeInterval(1)
        _ = browser.tableView(browser.table, validateDrop: internalInfo, proposedRow: try row("A"), proposedDropOperation: .on)
        now = now.addingTimeInterval(0.6)
        _ = browser.tableView(browser.table, validateDrop: internalInfo, proposedRow: try row("A"), proposedDropOperation: .on)
        try await waitForCondition("own drag opened A") { here() == start + "/A" && !browser.session.isLoading }
        browser.endSpringLoading(dropped: false)
        try await waitForCondition("own drag back") { here() == start && !browser.session.isLoading }
        guard fm.fileExists(atPath: folder.appendingPathComponent("f10.txt").path), !fm.fileExists(atPath: folder.appendingPathComponent("A/f10.txt").path) else {
            throw SmokeFailure.failed("A cancelled drag from the list moved its item")
        }
        // The grid: the same, by the pointer's place over the icon.
        browser.setViewMode(.largeIcons)
        try await Task.sleep(for: .milliseconds(400))
        var gridInfo = SmokeDraggingInfo(pasteboard: board, window: browser.window)
        func gridHover(_ name: String, after seconds: TimeInterval) throws {
            now = now.addingTimeInterval(seconds)
            let frame = browser.grid.currentGeometry.frame(at: try itemIndex(name))
            gridInfo.draggingLocation = browser.grid.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
            var path = NSIndexPath(forItem: 0, inSection: 0)
            var operation = NSCollectionView.DropOperation.on
            _ = withUnsafeMutablePointer(to: &path) { pointer in
                browser.collectionView(browser.grid, validateDrop: gridInfo, proposedIndexPath: AutoreleasingUnsafeMutablePointer(pointer), dropOperation: &operation)
            }
        }
        try gridHover("A", after: 0); try gridHover("A", after: 0.6)
        try await waitForCondition("grid opened A") { here() == start + "/A" && !browser.session.isLoading }
        browser.endSpringLoading(dropped: false)
        try await waitForCondition("grid back") { here() == start && !browser.session.isLoading }
        _ = gridInfo
        browser.setViewMode(.details)
        try await waitForListing(browser)
        // Tabs: resting on another tab switches to it; folders opened there and then a cancel
        // come back to the first tab, the other one as it was; a drop stays in the new tab.
        guard let first = browser.workspace.activeID else { throw SmokeFailure.failed("No active tab") }
        let second = browser.addTab(at: folder)
        try await waitForCondition("second tab read") { !second.session.isLoading }
        browser.selectTab(id: first)
        try await waitForListing(browser)
        func tabHover(_ id: UUID, after seconds: TimeInterval) { now = now.addingTimeInterval(seconds); browser.springHoverTab(id) }
        tabHover(first, after: 1); tabHover(first, after: 2)
        guard browser.workspace.activeID == first, here() == start else { throw SmokeFailure.failed("The active tab sprang") }
        tabHover(second.id, after: 0); tabHover(second.id, after: 0.3)
        guard browser.workspace.activeID == first else { throw SmokeFailure.failed("A tab opened before the delay") }
        tabHover(second.id, after: 0.3)
        try await waitForCondition("switched to the second tab") { browser.workspace.activeID == second.id }
        try await waitForListing(browser)
        try await jump("A", into: start + "/A")
        browser.endSpringLoading(dropped: false)
        try await waitForCondition("back to the first tab") { browser.workspace.activeID == first && !browser.session.isLoading }
        try await waitForCondition("second tab as it was") { !second.session.isLoading && second.session.history.current.url.standardizedFileURL.path == start }
        guard here() == start, second.session.history.forward.isEmpty else { throw SmokeFailure.failed("Tabs not put back: \(here()), second \(second.session.history.current.url.path)") }
        tabHover(second.id, after: 1); tabHover(second.id, after: 0.6)
        try await waitForCondition("switched again") { browser.workspace.activeID == second.id }
        browser.endSpringLoading(dropped: true)
        try await Task.sleep(for: .milliseconds(300))
        guard browser.workspace.activeID == second.id else { throw SmokeFailure.failed("A drop after a tab switch went back") }
        browser.closeTab(id: second.id)
        try await waitForCondition("second tab closed") { browser.workspace.activeID == first }
    }

    /// A locked item to the Trash: asked after the confirmation; Stop keeps it, Continue moves it,
    /// Undo brings it back locked.
    private func testLockedTrash(folder: URL, browser: ExplorerWindowController, select: ([String]) throws -> Void,
                                 idle: () async throws -> Void) async throws {
        let item = folder.appendingPathComponent("locked trash.txt")
        try Data("t".utf8).write(to: item)
        try FinderMetadata.setLocked(true, item)
        defer { try? FinderMetadata.setLocked(false, item) }
        try await idle()
        try await waitForCondition("locked item listed") { browser.visibleEntries.contains { $0.name == "locked trash.txt" } }
        // The operations' questions are sheets on the operations panel.
        func question(_ title: String) -> NSWindow? {
            NSApp.windows.first { $0.sheetParent is NSPanel && Self.sheetText($0).contains(title) }
        }
        func answer(_ title: String, _ code: NSApplication.ModalResponse) async throws {
            try await waitForCondition("question: \(title)") { question(title) != nil }
            guard let sheet = question(title) else { return }
            sheet.sheetParent?.endSheet(sheet, returnCode: code)
            try await waitForCondition("question answered: \(title)") { question(title) == nil }
        }
        let question = L10n.format("deletion.locked.one", "locked trash.txt")
        try select(["locked trash.txt"])
        browser.trashFiles(nil)
        if ExplorerStyle.browserPreferences.confirmDeletion { try await answer(L10n.text("deletion.confirm"), .alertSecondButtonReturn) }
        try await answer(question, .alertSecondButtonReturn)
        try await idle()
        guard FileManager.default.fileExists(atPath: item.path), FinderMetadata.isLocked(item) else { throw SmokeFailure.failed("Stop moved or unlocked the locked item") }
        // Continue, then a stop after the unlock (as a cancel): the item stays, locked again.
        FileCommands.stopAfterUnlockForSmoke = true
        defer { FileCommands.stopAfterUnlockForSmoke = false }
        try select(["locked trash.txt"])
        browser.trashFiles(nil)
        if ExplorerStyle.browserPreferences.confirmDeletion { try await answer(L10n.text("deletion.confirm"), .alertSecondButtonReturn) }
        try await answer(question, .alertFirstButtonReturn)
        try await idle()
        guard FileManager.default.fileExists(atPath: item.path), FinderMetadata.isLocked(item) else { throw SmokeFailure.failed("A stop after the unlock left the item unlocked") }
        FileCommands.stopAfterUnlockForSmoke = false
        try select(["locked trash.txt"])
        browser.trashFiles(nil)
        if ExplorerStyle.browserPreferences.confirmDeletion { try await answer(L10n.text("deletion.confirm"), .alertSecondButtonReturn) }
        try await answer(question, .alertFirstButtonReturn)
        try await idle()
        try await waitForCondition("locked item in the Trash") { !FileManager.default.fileExists(atPath: item.path) }
        browser.undoFileOperation(nil)
        try await idle()
        try await waitForCondition("locked item back, locked") { FileManager.default.fileExists(atPath: item.path) && FinderMetadata.isLocked(item) }
    }

    private static func sheetText(_ sheet: NSWindow?) -> String {
        func texts(_ view: NSView) -> [String] { ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(texts) }
        return sheet?.contentView.map(texts)?.joined(separator: "\n") ?? ""
    }

    /// Properties: Locked and Comments written to the item, shown again, taken off, and Cancel
    /// writing nothing.
    private func testLockedAndComments(folder: URL, browser: ExplorerWindowController, select: ([String]) throws -> Void,
                                       idle: () async throws -> Void) async throws {
        let item = folder.appendingPathComponent("meta.txt")
        try Data("m".utf8).write(to: item)
        defer { try? FinderMetadata.setLocked(false, item) }
        try await idle()
        try await waitForCondition("meta.txt listed") { browser.visibleEntries.contains { $0.name == "meta.txt" } }
        func open() async throws -> PropertiesFinderFields {
            try select(["meta.txt"])
            browser.properties(nil)
            try await waitForCondition("properties with Locked and Comments") {
                FileCommands.shared.propertiesWindow?.window?.isVisible == true && FileCommands.shared.propertiesFields?.loaded != nil
            }
            return FileCommands.shared.propertiesFields!
        }
        func close(_ code: Int) async throws {
            guard let properties = FileCommands.shared.propertiesWindow else { throw SmokeFailure.failed("No Properties window") }
            properties.finish(NSApplication.ModalResponse(code))
            try await waitForCondition("properties closed") { FileCommands.shared.propertiesWindow == nil && properties.window?.isVisible != true }
            try await idle()
        }
        let ok = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        let cancel = NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1
        var fields = try await open()
        guard fields.locked.isEnabled, fields.locked.state == .off, fields.comment.string.isEmpty, fields.locked.toolTip == L10n.text("properties.locked_help") else {
            throw SmokeFailure.failed("Properties did not start unlocked and without a comment")
        }
        // A window of its own that can be moved, not a sheet, showing what it knows about the item.
        guard let properties = FileCommands.shared.propertiesWindow, let panel = properties.window, browser.window?.attachedSheet == nil,
              panel.isMovable, panel.styleMask.contains(.titled), panel.title.hasPrefix("meta.txt"), NSApp.modalWindow == nil else {
            throw SmokeFailure.failed("Properties is not a movable window of its own")
        }
        panel.layoutIfNeeded()
        let details = properties.details
        guard let scroll = details.enclosingScrollView, scroll.frame.width >= 400, scroll.frame.height >= 200,
              details.frame.width >= 380, details.frame.height >= 60, !details.isHiddenOrHasHiddenAncestor,
              details.string.contains(L10n.text("properties.path")), details.string.contains("meta.txt"),
              let manager = details.layoutManager, let container = details.textContainer,
              manager.usedRect(for: container).height >= 60, details.textColor == .labelColor else {
            throw SmokeFailure.failed("Properties does not show the item's details: \(details.frame) in \(details.enclosingScrollView?.frame ?? .zero)")
        }
        let moved = NSPoint(x: panel.frame.minX + 60, y: panel.frame.minY - 40)
        panel.setFrameOrigin(moved)
        guard panel.frame.origin == moved else { throw SmokeFailure.failed("The Properties window did not move") }
        // For looking at the window after a run: PROPERTIES_SMOKE_PICTURE=<file.png> scripts/smoke-test.sh file-commands.
        if let picture = ProcessInfo.processInfo.environment["PROPERTIES_SMOKE_PICTURE"],
           let view = panel.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            // The window's own background is not the view's: painted first, or light text is lost.
            panel.effectiveAppearance.performAsCurrentDrawingAppearance {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
                NSColor.windowBackgroundColor.setFill()
                NSRect(origin: .zero, size: bitmap.size).fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: picture))
        }
        fields.locked.state = .on; fields.comment.string = "Relatório 報告"
        try await close(ok)
        try await waitForCondition("locked and commented") { FinderMetadata.isLocked(item) && FinderMetadata.comment(item) == "Relatório 報告" }
        fields = try await open()
        guard fields.locked.state == .on, fields.comment.string == "Relatório 報告" else { throw SmokeFailure.failed("Properties did not show the saved values") }
        // Cancel writes nothing, even on a locked item.
        fields.locked.state = .off; fields.comment.string = "changed"
        try await close(cancel)
        guard FinderMetadata.isLocked(item), FinderMetadata.comment(item) == "Relatório 報告" else { throw SmokeFailure.failed("Cancel wrote the changes") }
        // A comment changed on a locked item, with the lock kept.
        fields = try await open()
        fields.comment.string = "outra nota"
        try await close(ok)
        try await waitForCondition("comment on a locked item") { FinderMetadata.isLocked(item) && FinderMetadata.comment(item) == "outra nota" }
        fields = try await open()
        fields.locked.state = .off; fields.comment.string = ""
        try await close(ok)
        try await waitForCondition("unlocked and without comment") { !FinderMetadata.isLocked(item) && FinderMetadata.comment(item).isEmpty }
    }

    private func testBatchRename(folder: URL, browser: ExplorerWindowController, select: ([String]) throws -> Void,
                                 selectedNames: () -> Set<String>, exists: (String) -> Bool, idle: () async throws -> Void) async throws {
        for name in ["p1.txt", "p2.txt", "p3.txt"] { try Data(name.utf8).write(to: folder.appendingPathComponent(name)) }
        try await idle()
        try await waitForCondition("batch fixtures listed") { browser.visibleEntries.contains { $0.name == "p3.txt" } }
        try select(["p1.txt", "p2.txt", "p3.txt"])
        guard let rename = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).first(where: { $0.action == #selector(ExplorerWindowController.renameInList(_:)) }),
              browser.validateMenuItem(rename) else { throw SmokeFailure.failed("Rename is not enabled for several items") }
        func sheet() async throws -> BatchRenameDialog {
            browser.renameInList(nil)
            try await waitForCondition("batch rename sheet") { browser.window?.attachedSheet != nil && FileCommands.shared.batchRenameDialog != nil }
            return FileCommands.shared.batchRenameDialog!
        }
        func end(_ dialog: BatchRenameDialog, _ code: NSApplication.ModalResponse) async throws {
            browser.window?.endSheet(dialog.alert.window, returnCode: code)
            try await waitForCondition("sheet closed") { browser.window?.attachedSheet !== dialog.alert.window }
        }
        // Format: "Photo (1)"... in list order, the button counts the items.
        var dialog = try await sheet()
        dialog.mode.selectItem(at: 2); dialog.base.stringValue = "Foto"; dialog.start.stringValue = "1"; dialog.update()
        let language = L10n.current
        guard dialog.confirmButton.isEnabled, dialog.confirmButton.title == language.text("batch.rename.button.other", language.number(3)),
              dialog.preview.stringValue.contains("p1.txt  →  Foto (1).txt") else { throw SmokeFailure.failed("Batch preview: \(dialog.preview.stringValue)") }
        // A name already in the folder turns the button off and says why.
        dialog.mode.selectItem(at: 0); dialog.find.stringValue = "p1"; dialog.replacement.stringValue = "a"; dialog.update()
        guard !dialog.confirmButton.isEnabled, dialog.preview.stringValue.contains(L10n.text("batch.rename.problem.exists")) else {
            throw SmokeFailure.failed("A name in use did not stop the batch: \(dialog.preview.stringValue)")
        }
        dialog.mode.selectItem(at: 2); dialog.update()
        try await end(dialog, .alertFirstButtonReturn)
        try await idle()
        try await waitForCondition("batch renamed and selected") {
            exists("Foto (1).txt") && exists("Foto (2).txt") && exists("Foto (3).txt") && !exists("p1.txt")
                && selectedNames() == ["Foto (1).txt", "Foto (2).txt", "Foto (3).txt"]
        }
        guard (try? String(contentsOf: folder.appendingPathComponent("Foto (1).txt"), encoding: .utf8)) == "p1.txt" else { throw SmokeFailure.failed("Batch rename lost the order") }
        // Names that would become hidden are asked about; cancelling leaves everything as it was.
        try select(["Foto (1).txt", "Foto (2).txt"])
        dialog = try await sheet()
        // Replacing the whole name of the first leaves ".txt": a warning beside it, the button still on.
        dialog.mode.selectItem(at: 0); dialog.find.stringValue = "Foto (1)"; dialog.replacement.stringValue = ""; dialog.update()
        guard dialog.confirmButton.isEnabled, dialog.plan.warnings == [.becomesHidden(".txt")],
              dialog.preview.stringValue.contains(L10n.text("batch.rename.warning.hidden")) else {
            throw SmokeFailure.failed("Hidden name not flagged: \(dialog.preview.stringValue)")
        }
        try await end(dialog, .alertFirstButtonReturn)
        try await waitForCondition("hidden name question") { browser.window?.attachedSheet != nil }
        if let question = browser.window?.attachedSheet { browser.window?.endSheet(question, returnCode: .alertSecondButtonReturn) }
        try await Task.sleep(for: .milliseconds(400))
        guard exists("Foto (1).txt"), exists("Foto (2).txt"), !exists(".txt") else { throw SmokeFailure.failed("Cancelling the hidden name question renamed items") }
    }

    private func testQuickLook(root: URL, browser: ExplorerWindowController) async throws {
        let fm = FileManager.default
        let folder = root.appendingPathComponent("QuickLook")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["a.txt", "b.txt", "c.txt"] { try Data("quick look \(name)".utf8).write(to: folder.appendingPathComponent(name)) }
        defer { try? fm.removeItem(at: folder) }
        // The panel finds its controller through the key window: the app has to be in front, which
        // macOS refuses while someone works in another app. Run this mode with the Mac free.
        NSApp.activate(ignoringOtherApps: true)
        browser.window?.makeKeyAndOrderFront(nil)
        do { try await waitForCondition("app in front", timeout: .seconds(5)) { NSApp.isActive && NSApp.keyWindow === browser.window } }
        catch { throw SmokeFailure.failed("Quick Look needs the app in front: macOS kept it in the background (the Mac is in use); run this mode with the Mac free") }
        browser.navigate(.visit(folder)); try await waitForListing(browser)
        func key(_ code: UInt16, _ text: String) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: browser.window?.windowNumber ?? 0,
                             context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
        }
        func row(_ name: String) -> Int? { browser.visibleEntries.firstIndex { $0.name == name }.flatMap { browser.row(forEntry: $0) } }
        func panelOpen() -> Bool {
            QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
                && (QLPreviewPanel.shared().currentController as AnyObject?) === browser
        }
        func shows(_ name: String) -> Bool { panelOpen() && browser.quickLookItems.map(\.lastPathComponent) == [name] }
        // Nothing selected: space only beeps.
        browser.table.deselectAll(nil)
        browser.window?.makeFirstResponder(browser.table)
        browser.table.keyDown(with: key(49, " "))
        try await Task.sleep(for: .milliseconds(300))
        guard !panelOpen() else { throw SmokeFailure.failed("Quick Look opened with nothing selected") }
        guard let a = row("a.txt") else { throw SmokeFailure.failed("Missing Quick Look fixture") }
        browser.table.selectRowIndexes([a], byExtendingSelection: false)
        browser.table.keyDown(with: key(49, " "))
        try await waitForCondition("Quick Look on a.txt") { shows("a.txt") }
        // A space right after letters is part of a name being typed, not Quick Look.
        QLPreviewPanel.shared().orderOut(nil)
        try await waitForCondition("Quick Look closed for typing") { !QLPreviewPanel.shared().isVisible }
        browser.table.keyDown(with: key(0, "a"))
        browser.table.keyDown(with: key(49, " "))
        try await Task.sleep(for: .milliseconds(300))
        guard !panelOpen() else { throw SmokeFailure.failed("A space typed in a name opened Quick Look") }
        try await Task.sleep(for: .milliseconds(1100))
        browser.table.selectRowIndexes([a], byExtendingSelection: false)
        browser.table.keyDown(with: key(49, " "))
        try await waitForCondition("Quick Look on a.txt again") { shows("a.txt") }
        // Arrows pressed with the panel in front move in the list, and the panel follows.
        let down = String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))
        _ = browser.previewPanel(QLPreviewPanel.shared(), handle: key(125, down))
        try await waitForCondition("Quick Look follows to b.txt") { shows("b.txt") }
        _ = browser.previewPanel(QLPreviewPanel.shared(), handle: key(49, " "))
        try await waitForCondition("Quick Look closed by space") { !QLPreviewPanel.shared().isVisible }
        // View › Quick Look does the same, and an emptied selection closes the panel.
        let item = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).first { $0.action == #selector(ExplorerWindowController.toggleQuickLook(_:)) }
        guard let item, item.keyEquivalent == "y", item.title == L10n.text("command.quick_look"), browser.validateMenuItem(item) else { throw SmokeFailure.failed("View menu lacks Quick Look (Command+Y)") }
        let selectedBefore = browser.table.selectedRowIndexes
        browser.table.deselectAll(nil)
        guard !browser.validateMenuItem(item) else { throw SmokeFailure.failed("Quick Look menu item enabled with nothing selected") }
        browser.table.selectRowIndexes(selectedBefore, byExtendingSelection: false)
        browser.toggleQuickLook(item)
        try await waitForCondition("Quick Look from the menu") { shows("b.txt") }
        browser.table.deselectAll(nil)
        try await waitForCondition("Quick Look closed with the selection") { !QLPreviewPanel.shared().isVisible }
        // The icon views take space too.
        browser.setViewMode(.largeIcons)
        try await waitForCondition("icons") { browser.fileListView === browser.grid }
        guard let c = row("c.txt") else { throw SmokeFailure.failed("Missing Quick Look fixture") }
        browser.table.selectRowIndexes([c], byExtendingSelection: false)
        browser.window?.makeFirstResponder(browser.grid)
        browser.grid.keyDown(with: key(49, " "))
        try await waitForCondition("Quick Look from icons") { shows("c.txt") }
        browser.grid.keyDown(with: key(49, " "))
        try await waitForCondition("Quick Look closed from icons") { !QLPreviewPanel.shared().isVisible }
        browser.setViewMode(.details)
    }

    private func testExternalOpen(root: URL, browser: ExplorerWindowController) async throws {
        let fm = FileManager.default
        let base = root.appendingPathComponent("External")
        let a = base.appendingPathComponent("A"), b = base.appendingPathComponent("B")
        try fm.createDirectory(at: a, withIntermediateDirectories: true)
        try fm.createDirectory(at: b, withIntermediateDirectories: true)
        for name in ["x.txt", "y.txt", ".secret"] { try Data("t".utf8).write(to: a.appendingPathComponent(name)) }
        defer { try? fm.removeItem(at: base) }
        let workspace = browser.workspace
        func active() -> ExplorerTab? { workspace.activeTab }
        func shows(_ tab: ExplorerTab?, _ url: URL) -> Bool { tab?.session.history.current.url.explorerIdentity == url.explorerIdentity }
        func settle() async throws {
            try await waitForCondition("external tab listed") { active().map { !$0.session.isLoading } ?? false }
            try await waitForListing(browser)
        }
        let start = workspace.tabs.count
        receiveExternal([a])
        try await settle()
        guard workspace.tabs.count == start + 1, shows(active(), a),
              active()?.session.history.current.selectedPaths.isEmpty == true else { throw SmokeFailure.failed("Folder from outside did not open in a new tab") }
        receiveExternal([a])
        try await settle()
        guard workspace.tabs.count == start + 1, shows(active(), a) else { throw SmokeFailure.failed("An open folder was opened again") }
        receiveExternal([b, a.appendingPathComponent("x.txt"), a.appendingPathComponent("y.txt")])
        try await settle()
        let selected = Set([a.appendingPathComponent("x.txt"), a.appendingPathComponent("y.txt")].map(\.explorerIdentity))
        guard workspace.tabs.count == start + 2, shows(active(), a), workspace.tabs.contains(where: { shows($0, b) }),
              active()?.session.history.current.selectedPaths == selected else { throw SmokeFailure.failed("Files from outside were not selected in their folder's tab") }
        receiveExternal([a.appendingPathComponent(".secret")])
        try await settle()
        guard workspace.tabs.count == start + 3, shows(active(), a), active()?.session.showHidden == true,
              active()?.session.history.current.selectedPaths == [a.appendingPathComponent(".secret").explorerIdentity],
              active()?.session.entries.contains(where: { $0.name == ".secret" }) == true else { throw SmokeFailure.failed("A hidden file from outside did not show in its own tab") }
        let before = workspace.tabs.map(\.id)
        receiveExternal([base.appendingPathComponent("Gone"), URL(string: "https://example.com")!])
        try await Task.sleep(for: .milliseconds(200))
        guard workspace.tabs.map(\.id) == before else { throw SmokeFailure.failed("Missing items changed the tabs") }
        browser.window?.miniaturize(nil)
        try await waitForCondition("window minimized") { browser.window?.isMiniaturized == true }
        receiveExternal([b])
        try await waitForCondition("window restored") { browser.window?.isMiniaturized == false && shows(active(), b) }
        guard workspace.tabs.count == start + 3 else { throw SmokeFailure.failed("Reopening B added a tab") }
        // A folder open in another window is shown there, not opened again in the window in front.
        newWindow(nil)
        try await waitForCondition("second window in front") { self.windows.count == 2 && self.controller !== browser }
        let second = windows[1]
        try await waitForListing(second)
        let secondTabs = second.workspace.tabs.count
        receiveExternal([a])
        // The window in front of the app's own (key only when the app may be active: another app in
        // front keeps it from activating).
        try await waitForCondition("first window brought back") {
            self.controller === browser && NSApp.orderedWindows.first(where: { w in self.windows.contains { $0.window === w } }) === browser.window && shows(active(), a)
        }
        guard second.workspace.tabs.count == secondTabs, workspace.tabs.count == start + 3 else {
            throw SmokeFailure.failed("A folder open in another window was opened again")
        }
        second.window?.performClose(nil)
        try await waitForCondition("second window closed") { self.windows.count == 1 }
        // Options: the file viewer checkbox follows the setting (in memory in a smoke run) and asks first.
        showOptions(nil)
        guard let options = optionsSettings, options.fileViewer.state == .off, !ExplorerStyle.fileViewer.isEnabled else {
            throw SmokeFailure.failed("File viewer option did not start off")
        }
        options.confirmFileViewer = { _, done in done(false) }
        options.fileViewer.performClick(nil)
        guard options.fileViewer.state == .off, !ExplorerStyle.fileViewer.isEnabled else { throw SmokeFailure.failed("Cancelled file viewer option changed the setting") }
        options.confirmFileViewer = { _, done in done(true) }
        options.fileViewer.performClick(nil)
        guard options.fileViewer.state == .on, ExplorerStyle.fileViewer.isEnabled else { throw SmokeFailure.failed("File viewer option did not turn on") }
        options.fileViewer.performClick(nil)
        guard options.fileViewer.state == .off, !ExplorerStyle.fileViewer.isEnabled else { throw SmokeFailure.failed("File viewer option did not turn off") }
        options.window?.close()
    }

    /// Several browser windows, as in Windows: each with its own tabs; closing one leaves the app open.
    private func testMultipleWindows(root: URL, first: ExplorerWindowController) async throws {
        guard windows.count == 1, let dock = applicationDockMenu(NSApp), dock.items.count == 1,
              dock.items[0].title == L10n.text("command.new_window") else { throw SmokeFailure.failed("Dock menu without New window") }
        let item = dock.items[0]
        NSApp.sendAction(item.action!, to: item.target, from: item)
        try await waitForCondition("second window in front") { self.windows.count == 2 && NSApp.keyWindow === self.windows[1].window }
        let second = windows[1]
        try await waitForListing(second)
        guard second.session.history.current.url.explorerIdentity == first.session.history.current.url.explorerIdentity,
              second.workspace !== first.workspace, second.window?.frame != first.window?.frame, controller === second else {
            throw SmokeFailure.failed("New window did not open on the front window's folder, apart from it")
        }
        second.navigate(.visit(root.appendingPathComponent("Documents")))
        try await waitForListing(second)
        guard first.session.history.current.url.explorerIdentity == root.explorerIdentity else { throw SmokeFailure.failed("The windows share their navigation") }
        second.newFolder(nil)
        guard FileCommands.shared.owner === second else { throw SmokeFailure.failed("Second window's command reported elsewhere") }
        try await waitForCondition("new folder made in the second window") { !FileCommands.shared.isBusy && second.window?.firstResponder is NSTextView }
        try sendKey("\u{1b}", code: 53, flags: [], to: second)
        try await waitForCondition("new folder cancelled") { !FileCommands.shared.isBusy }
        try await testParallelOperations(root: root, first: first, second: second)
        // File › New window: a third, then closed by its button.
        guard let fileItem = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).first(where: { $0.action == #selector(newWindow(_:)) }),
              fileItem.keyEquivalent == "n", fileItem.keyEquivalentModifierMask == .command else { throw SmokeFailure.failed("File menu without New window") }
        newWindow(fileItem)
        try await waitForCondition("third window") { self.windows.count == 3 }
        windows[2].window?.standardWindowButton(.closeButton)?.performClick(nil)
        try await waitForCondition("third window closed, app open") { self.windows.count == 2 }
        // A language change makes both windows again, each in its place and on its folder.
        changeLanguage(.english)
        try await waitForCondition("both windows rebuilt in English") {
            self.windows.count == 2 && self.windows.allSatisfy { $0.window?.isVisible == true } && NSApp.mainMenu?.items.dropFirst().first?.title == L10n.text("menu.file")
        }
        guard windows[1].session.history.current.url.lastPathComponent == "Documents",
              windows[0].session.history.current.url.explorerIdentity == root.explorerIdentity else { throw SmokeFailure.failed("Language change lost a window's folder") }
        changeLanguage(.portuguese)
        try await waitForCondition("back to Portuguese") { self.windows.count == 2 && self.windows.allSatisfy { $0.window?.isVisible == true } }
        let remaining = windows[0]
        windows[1].window?.makeKeyAndOrderFront(nil)
        windows[1].window?.standardWindowButton(.closeButton)?.performClick(nil)
        try await waitForCondition("one window left") { self.windows.count == 1 }
        guard controller === remaining, remaining.window?.isVisible == true, FileCommands.shared.owner === remaining else {
            throw SmokeFailure.failed("Closing a window left no usable window")
        }
    }

    /// Two operations at once, from two windows: a copy held paused does not hold back another copy
    /// of the same file elsewhere; a move of that file waits for its turn, and both then finish.
    private func testParallelOperations(root: URL, first: ExplorerWindowController, second: ExplorerWindowController) async throws {
        let fm = FileManager.default, commands = FileCommands.shared
        let file = root.appendingPathComponent("Parallel.txt"), payload = Data("parallel".utf8)
        let folders = ["ParallelA", "ParallelB", "ParallelC"].map { root.appendingPathComponent($0) }
        for folder in folders { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { for folder in folders { try? fm.removeItem(at: folder) }; try? fm.removeItem(at: file) }
        try payload.write(to: file)
        commands.claim(first)
        guard commands.transfer([file], to: folders[0], move: false), let held = commands.jobs.last else { throw SmokeFailure.failed("First copy did not start") }
        commands.togglePause(held)
        try await Task.sleep(for: .milliseconds(70))
        guard !fm.fileExists(atPath: folders[0].appendingPathComponent("Parallel.txt").path) else { throw SmokeFailure.failed("Pause did not hold the first copy") }
        commands.claim(second)
        guard commands.transfer([file], to: folders[1], move: false), commands.jobs.count == 2, commands.jobs.last?.owner === second else {
            throw SmokeFailure.failed("Second copy did not start beside the first")
        }
        try await waitForCondition("second copy finished while the first is paused") {
            commands.jobs.count == 1 && (try? Data(contentsOf: folders[1].appendingPathComponent("Parallel.txt"))) == payload
        }
        guard commands.jobs.first === held, !fm.fileExists(atPath: folders[0].appendingPathComponent("Parallel.txt").path) else {
            throw SmokeFailure.failed("The paused copy did not stay paused")
        }
        // Moving the same file must wait for the copy reading it.
        guard commands.transfer([file], to: folders[2], move: true) else { throw SmokeFailure.failed("Move did not start") }
        try await Task.sleep(for: .milliseconds(600))
        guard commands.jobs.count == 2, fm.fileExists(atPath: file.path),
              NSApp.windows.contains(where: { $0 is NSPanel && $0.isVisible && $0.title == L10n.text("operation.title") }) else {
            throw SmokeFailure.failed("Move did not wait for its turn in the operations window")
        }
        commands.togglePause(held)
        try await waitForCondition("both finished in order") { !commands.isBusy }
        guard (try? Data(contentsOf: folders[0].appendingPathComponent("Parallel.txt"))) == payload,
              (try? Data(contentsOf: folders[2].appendingPathComponent("Parallel.txt"))) == payload, !fm.fileExists(atPath: file.path) else {
            throw SmokeFailure.failed("Parallel operations did not all finish")
        }
    }

    private func waitForCondition(_ description: String, timeout: Duration = .seconds(15), _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        let state = controller.map { "path=\($0.session.history.current.url.path), loading=\($0.session.isLoading), error=\(String(describing: $0.session.errorMessage)), entries=\($0.session.entries.map(\.name))" } ?? "no controller"
        throw SmokeFailure.failed("Timed out waiting for \(description): \(state)")
    }

    private func sendKey(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags,
                         to controller: ExplorerWindowController) throws {
        guard let window = controller.window,
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                  context: nil, characters: characters, charactersIgnoringModifiers: characters,
                  isARepeat: false, keyCode: code) else { throw SmokeFailure.failed("Could not create keyboard event") }
        NSApp.sendEvent(event)
    }

    private func waitForListing(_ controller: ExplorerWindowController) async throws {
        for _ in 0..<1000 {
            if !controller.session.isLoading {
                if let error = controller.session.errorMessage { throw SmokeFailure.failed(error) }
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw SmokeFailure.failed("Listing timeout")
    }
    #endif
}

#if !APP_STORE
enum SmokeFailure: Error { case failed(String) }

@MainActor
private final class SmokeDraggingInfo: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let draggingDestinationWindow: NSWindow?
    let draggingSourceOperationMask: NSDragOperation = [.copy, .move]
    var draggingLocation = NSPoint.zero
    let draggedImageLocation = NSPoint.zero
    // Older SDKs declare this deprecated protocol requirement nonisolated.
    nonisolated var draggedImage: NSImage? { nil }
    let draggingSource: Any?
    let draggingSequenceNumber = 1
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    let springLoadingHighlight: NSSpringLoadingHighlight = .none
    init(pasteboard: NSPasteboard, window: NSWindow?, source: Any? = nil) {
        draggingPasteboard = pasteboard; draggingDestinationWindow = window; draggingSource = source
    }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    func resetSpringLoading() {}
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

/// Answers for GitHub's releases: the list has no release, with the status the test sets, and the
/// latest release is the one the test sets (none: 404, as in a repository without releases).
final class SmokeGitHubReleases: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var latest: (status: Int, build: Int)?
    nonisolated(unsafe) static var asked: [String] = []
    private static let lock = NSLock()
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "api.github.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url?.path ?? ""
        Self.lock.withLock { Self.asked.append(path) }
        var status = Self.status, body = "[]"
        if path.hasSuffix("/latest") {
            if let latest = Self.latest {
                status = latest.status
                body = #"{"draft":false,"tag_name":"v9.9.9","assets":[{"id":1,"name":"MyExplorer-macOS-universal-\#(latest.build).dmg","size":1024,"state":"uploaded"}]}"#
            } else { status = 404; body = "{}" }
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// What the app answered for a promised file.
final class PromiseSmokeAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var answer: (Error?)?
    var done: Bool { lock.withLock { answer != nil } }
    var error: Error? { lock.withLock { answer ?? nil } }
    func set(_ error: Error?) { lock.withLock { answer = .some(error) } }
}

/// Only injected into the isolated smoke account store; it never opens a network connection.
private actor SmokeCloudListingTransport: CloudTransport {
    private var uploaded: [String: Data] = [:]
    private(set) var uploadCount = 0
    func contents(key: String) -> Data? { uploaded[key] }
    func send(_ request: URLRequest) async throws -> CloudResponse {
        try Task.checkCancellation()
        guard let url = request.url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw CloudFailure(.io) }
        if request.httpMethod == "PUT", url.host?.hasSuffix(".amazonaws.com") == true,
           request.value(forHTTPHeaderField: "If-None-Match") == "*" {
            let key = String(components.path.dropFirst())
            guard key == "NewFolderSmoke/" || key == "folder/NewFolderSmoke/" else { throw CloudFailure(.invalidKey) }
            guard uploaded[key] == nil else { return CloudResponse(statusCode: 412) }
            uploaded[key] = Data()
            return CloudResponse(statusCode: 200, headers: ["ETag": "\"smoke-marker\""])
        }
        if request.httpMethod == "HEAD", url.host?.hasSuffix(".amazonaws.com") == true {
            let key = String(url.path.dropFirst())
            guard let data = uploaded[key] else { return CloudResponse(statusCode: 404) }
            return CloudResponse(statusCode: 200, headers: ["Content-Length": String(data.count), "ETag": "\"smoke-upload\""])
        }
        if request.httpMethod == "DELETE", url.host?.hasSuffix(".amazonaws.com") == true {
            guard request.value(forHTTPHeaderField: "If-Match") == "\"smoke-upload\"" else { throw CloudFailure(.preconditionFailed) }
            let removed = uploaded.removeValue(forKey: String(url.path.dropFirst()))
            return CloudResponse(statusCode: removed == nil ? 404 : 204)
        }
        guard request.httpMethod == "GET" else { throw CloudFailure(.io) }
        let query = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        let prefix = query["prefix"] ?? ""
        guard prefix.isEmpty || prefix == "folder/" else { throw CloudFailure(.invalidKey) }
        let key = prefix + "same.txt"
        let body: Data
        if url.host?.hasSuffix(".amazonaws.com") == true {
            var folder = prefix.isEmpty ? "<CommonPrefixes><Prefix>folder/</Prefix></CommonPrefixes>" : ""
            if uploaded[prefix + "NewFolderSmoke/"] != nil {
                folder += "<CommonPrefixes><Prefix>" + prefix + "NewFolderSmoke/</Prefix></CommonPrefixes>"
            }
            body = Data(("<ListBucketResult><IsTruncated>false</IsTruncated>" + folder +
                "<Contents><Key>\(key)</Key><Size>7</Size><ETag>\"smoke\"</ETag></Contents></ListBucketResult>").utf8)
        } else if url.host?.hasSuffix(".blob.core.windows.net") == true {
            let folder = prefix.isEmpty ? "<BlobPrefix><Name>folder/</Name></BlobPrefix>" : ""
            body = Data(("<EnumerationResults><Blobs>" + folder +
                "<Blob><Name>\(key)</Name><Properties><Content-Length>7</Content-Length><Etag>\"smoke\"</Etag></Properties></Blob>" +
                "</Blobs><NextMarker/></EnumerationResults>").utf8)
        } else if url.host == "storage.googleapis.com" {
            body = try JSONSerialization.data(withJSONObject: ["kind": "storage#objects", "prefixes": prefix.isEmpty ? ["folder/"] : [],
                "items": [["name": key, "size": "7", "generation": "1"]]])
        } else { throw CloudFailure(.invalidConfiguration) }
        return CloudResponse(statusCode: 200, body: body)
    }
    func upload(_ request: URLRequest, fileURL: URL, progress: CloudProgressHandler?) async throws -> CloudResponse {
        try Task.checkCancellation()
        guard request.url?.host?.hasSuffix(".amazonaws.com") == true,
              request.value(forHTTPHeaderField: "If-None-Match") == "*" else { throw CloudFailure(.preconditionFailed) }
        let key = String((request.url?.path ?? "").dropFirst())
        guard uploaded[key] == nil else { return CloudResponse(statusCode: 412) }
        let data = try Data(contentsOf: fileURL)
        progress?(CloudTransferProgress(completedBytes: Int64(data.count / 2), totalBytes: Int64(data.count)))
        try await Task.sleep(for: .milliseconds(25))
        try Task.checkCancellation()
        uploaded[key] = data; uploadCount += 1
        return CloudResponse(statusCode: 200, headers: ["ETag": "\"smoke-upload\""])
    }
    func download(_ request: URLRequest, to fileURL: URL, progress: CloudProgressHandler?) async throws -> CloudResponse {
        try Task.checkCancellation()
        let key = String((request.url?.path ?? "").dropFirst())
        guard let data = uploaded[key] else { return CloudResponse(statusCode: 404) }
        progress?(CloudTransferProgress(completedBytes: Int64(data.count / 2), totalBytes: Int64(data.count)))
        try await Task.sleep(for: .milliseconds(25))
        try Task.checkCancellation()
        try data.write(to: fileURL, options: .withoutOverwriting)
        return CloudResponse(statusCode: 200, headers: ["Content-Length": String(data.count), "ETag": "\"smoke-upload\""])
    }
}

/// Observes background AV teardown without making a synchronous callback to the main actor.
private final class SmokePlaybackProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var storedOutcome: MediaPlaybackSession.Outcome?
    private var storedCount = 0
    private var started = false
    private var offMain = false
    var outcome: MediaPlaybackSession.Outcome? { lock.withLock { storedOutcome } }
    var callbackCount: Int { lock.withLock { storedCount } }
    var releaseStarted: Bool { lock.withLock { started } }
    var releasedOffMain: Bool { lock.withLock { offMain } }
    func record(_ outcome: MediaPlaybackSession.Outcome) { lock.withLock { storedOutcome = outcome; storedCount += 1 } }
    func beginRelease() { lock.withLock { started = true; offMain = !Thread.isMainThread } }
}

#endif

@main
struct MyExplorerApp {
    @MainActor static func main() {
        #if !APP_STORE
        let diagnosticArguments = Array(ProcessInfo.processInfo.arguments.dropFirst())
        if diagnosticArguments.contains(where: { ["--validate-s3", "--validate-s3-upload-cancellation", "--validate-s3-auth", "--list-s3-validation-connections", "--import-s3-validation-credentials", "--remove-s3-validation-connection"].contains($0) }) {
            Task { exit(await S3ValidationCommand.run(arguments: diagnosticArguments)) }
            dispatchMain()
        }
        #endif
        if ProcessInfo.processInfo.arguments.contains("--verify-localizations") {
            for language in AppLanguage.allCases where language != .system {
                let localization = Localization(language: language)
                guard localization.text("column.name") != "column.name" else { exit(1) }
                print("\(language.rawValue): \(localization.text("column.name"))")
            }
            return
        }
        #if !APP_STORE
        // Installing the App Store build moves these preferences into its container: take a copy
        // back before anything reads or writes them (docs/APP-STORE.md, stage 3).
        if let identifier = Bundle.main.bundleIdentifier, !ProcessInfo.processInfo.arguments.contains("--smoke-test") {
            let restored = StorePreferencesRecovery.recoverIfNeeded(domain: identifier, source:
                StorePreferencesRecovery.containerPreferences(identifier: identifier, home: FileManager.default.homeDirectoryForCurrentUser))
            if restored > 0 { NSLog("My Explorer restored %d preferences from the App Store version", restored) }
        }
        #endif
        // The subclass sees every key first, for the macros (MacroCommands).
        // Arguments such as --directory <path> are options, not documents to open.
        UserDefaults.standard.register(defaults: ["NSTreatUnknownArgumentsAsOpen": "NO"])
        let app = ExplorerApplication.shared
        let delegate = AppDelegate()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

/// Runs a closure just before a menu opens, to bring titles that depend on the window up to date.
@MainActor
final class ShortcutMenuUpdater: NSObject, NSMenuDelegate {
    private let update: () -> Void
    init(_ update: @escaping () -> Void) { self.update = update }
    nonisolated func menuNeedsUpdate(_ menu: NSMenu) { MainActor.assumeIsolated { update() } }
}
