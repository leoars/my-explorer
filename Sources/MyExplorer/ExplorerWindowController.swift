// SPDX-License-Identifier: Apache-2.0
import AppKit
import ExplorerCore
import ExplorerLocalization
import ExplorerClipboard
import UniformTypeIdentifiers
import Quartz

private final class AddressField: NSTextField {
    override class var cellClass: AnyClass? { get { AddressCell.self } set {} }
    /// Called when the field takes the keyboard.
    var onFocus: (() -> Void)?
    /// Called whenever the text starts or stops being edited.
    var onEditing: ((Bool) -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func becomeFirstResponder() -> Bool {
        onFocus?()
        return super.becomeFirstResponder()
    }
}

/// Tells the address field about every start and end of editing. The focus of the field and the
/// notification of the end are not enough: the field also ends and starts again by itself, keeping
/// the keyboard, when its text is selected (Command-L) and after Return.
private final class AddressCell: NSTextFieldCell {
    private func editing(_ starts: Bool, _ view: NSView?) { ((view ?? controlView) as? AddressField)?.onEditing?(starts) }
    override func edit(withFrame rect: NSRect, in controlView: NSView, editor: NSText, delegate: Any?, event: NSEvent?) {
        editing(true, controlView)
        super.edit(withFrame: rect, in: controlView, editor: editor, delegate: delegate, event: event)
    }
    override func select(withFrame rect: NSRect, in controlView: NSView, editor: NSText, delegate: Any?, start: Int, length: Int) {
        editing(true, controlView)
        super.select(withFrame: rect, in: controlView, editor: editor, delegate: delegate, start: start, length: length)
    }
    override func endEditing(_ editor: NSText) {
        super.endEditing(editor)
        editing(false, nil)
    }
}

private final class ExplorerWindow: NSWindow {
    weak var addressField: NSTextField?
    private var selectedAddressOnClick = false

    override func sendEvent(_ event: NSEvent) {
        guard event.type == .leftMouseDown else {
            super.sendEvent(event)
            return
        }
        let previousClickSelectedAddress = selectedAddressOnClick
        selectedAddressOnClick = false
        // The folders of the trail lie over the field: a click on one of them is theirs.
        if contentView?.hitTest(event.locationInWindow) is NSButton { super.sendEvent(event); return }
        guard let field = addressField, field.isEnabled, attachedSheet == nil,
              event.modifierFlags.intersection([.control, .option, .shift, .command]).isEmpty,
              field.bounds.contains(field.convert(event.locationInWindow, from: nil)) else {
            super.sendEvent(event)
            return
        }
        let entering = field.currentEditor() == nil && event.clickCount == 1
        let placingCaret = previousClickSelectedAddress && event.clickCount == 2
        guard entering || placingCaret,
              // Leave drags in the queue so AppKit can track a normal text selection.
              let next = nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: .distantFuture,
                                   inMode: .eventTracking, dequeue: false),
              next.type == .leftMouseUp, makeFirstResponder(field),
              let editor = field.currentEditor() as? NSTextView else {
            super.sendEvent(event)
            return
        }
        _ = nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .eventTracking, dequeue: true)
        if entering {
            editor.selectAll(nil)
            selectedAddressOnClick = true
        } else {
            let point = editor.convert(event.locationInWindow, from: nil)
            editor.setSelectedRange(NSRange(location: editor.characterIndexForInsertion(at: point), length: 0))
        }
    }
}

@MainActor
final class ExplorerWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSCollectionViewDataSource, NSCollectionViewDelegate, NSSearchFieldDelegate, NSMenuItemValidation, NSMenuDelegate, NSSplitViewDelegate {
    let workspace: ExplorerWorkspace
    var session: DirectorySession { workspace.activeTab!.session }
    let table = ExplorerTableView()
    let fileScroll = NSScrollView()
    /// The list in the view modes other than details; the table stays loaded behind it and
    /// keeps the selection, so every command reads it from one place.
    let grid = FileGridView()
    let gridScroll = NSScrollView()
    private let galleryStage = GalleryStage()
    private(set) var viewMode: FileViewMode = .details
    private var gridTop: NSLayoutConstraint!
    private var gridHeight: NSLayoutConstraint!
    let address: NSTextField = AddressField()
    let addressSuggestions = AddressSuggestions()
    let filter = NSSearchField()
    let breadcrumbs = NSStackView()
    let status = ExplorerStyle.label("", color: .secondaryLabelColor)
    let message = ExplorerStyle.label("", size: 13, color: .secondaryLabelColor)
    let errorLabel = ExplorerStyle.label("", color: .systemRed)
    /// Under the message of a folder on a server that could not be read.
    let retryButton = NSButton()
    /// A folder on a network volume still loading after a few seconds: macOS may be waiting for
    /// the person to allow network volumes.
    let networkHint = ExplorerStyle.label("", color: .secondaryLabelColor)
    let networkHintButton = NSButton(title: "", target: nil, action: nil)
    private lazy var networkHintBar = NSStackView(views: [networkHint, networkHintButton])
    private var networkHintKey: String?
    /// Smoke test only: the wait before the hint, and whether a folder counts as on the network.
    static var networkHintDelay: TimeInterval = 3
    static var networkVolumeForSmoke: ((URL) -> Bool)?
    private(set) var networkHintShownForSmoke = 0
    #if APP_STORE
    /// In place of the files when the sandbox refuses the folder (docs/APP-STORE.md, stage 2).
    private let noAccess = NoAccessView()
    /// The folder each tab was refused. Kept apart from the session's failure, which the next
    /// automatic refresh of the folder still listed clears; it goes with the next navigation.
    private var deniedFolders: [UUID: URL] = [:]
    #endif
    /// The folder the active tab was refused, shown in place of the open one (App Store build).
    private var deniedFolder: URL? {
        #if APP_STORE
        return workspace.activeID.flatMap { deniedFolders[$0] }
        #else
        return nil
        #endif
    }
    let progress = NSProgressIndicator()
    private(set) var vaultPresentationGeneration = 0
    /// The tabs that left a protected folder being locked, and its package: selected once locked.
    private var lockedFolderSelections: [UUID: URL] = [:]
    private var gitReview: GitReviewController?
    let gitState = GitBrowserState()
    private let gitSummary = ExplorerStyle.label("", color: .secondaryLabelColor)
    private let gitAccess = NSButton(title: L10n.text("git.grant_access"), target: nil, action: nil)
    /// Shows while the folder in the list is, or is inside, an open protected folder: locks it.
    let vaultLock = NSButton(title: L10n.text("vault.lock_one"), target: nil, action: nil)
    /// Asks for a folder the Git of this window cannot read; nil where folder access is not asked.
    private var requestGitAccess: ((URL) -> Void)?
    var gitSummaryText: String { gitSummary.stringValue }
    var gitSnapshot: GitStatusSnapshot? { gitState.snapshot }
    private var forceGitRefresh = false
    private(set) lazy var systemVolumes = SystemVolumeController(browser: self)
    private var trashBrowser: TrashBrowserController?
    let tree: FolderTreeController
    weak var secureFolders: SecureFolderCommands?
    let sidebarHome: URL?
    var onLanguageChange: ((AppLanguage) -> Void)?
    var onShowFontSettings: (() -> Void)?
    var onManageCloud: (() -> Void)?
    /// Go › Connect to Server with an "sftp://" address.
    var onConnectSFTP: ((SFTPAddress) -> Void)?
    var onShowOptions: (() -> Void)?
    var onClose: ((URL) -> Void)?
    var onSessionChange: (() -> Void)?
    var restorationFallbackTabs: Set<UUID> = []
    var onOpenMedia: (([FileEntry], URL) -> Void)?
    var onExtractText: ((URL) -> Void)?
    var onBatchOCR: (([URL]) -> Void)?
    private(set) var lastLocation: URL
    let tabStrip = NSStackView()
    /// "New tab" stands right after the last tab, where a new one will appear.
    private var newTabButton: NSButton!
    private let tabScroll = NSScrollView()
    private let split = NSSplitView()
    private let previewPane = PreviewPaneController()
    let previewButton = OutlinedButton()
    private var lastPreviewWidth: CGFloat = 300
    private var backButton: NSButton!
    private var forwardButton: NSButton!
    private var upButton: NSButton!
    /// The command bar: what is done to the selection, then how the folder is shown.
    private let commandBar = NSStackView()
    /// The menus inside the window, as in the other applications of the suite.
    private let menuStrip = NSStackView()
    private var selectionButtons: [(button: NSButton, needs: SelectionNeed)] = []
    private var pasteButton: NSButton!
    private let newButton = ToolbarMenuButton()
    private let sortButton = ToolbarMenuButton()
    private let viewButton = ToolbarMenuButton()
    private let moreButton = ToolbarMenuButton()
    /// Keyboard macros (MacroCommands): record or stop, and the menu of macros to run.
    let macroRecordButton = OutlinedButton()
    let macroRunButton = ToolbarMenuButton()
    private enum SelectionNeed { case any, changeable, oneLocal, shareable }
    private(set) var visibleEntries: [FileEntry] = []
    /// What each row of the list shows: an item (its index in `visibleEntries`) or, once the
    /// list is grouped, a group's header. Every row ↔ item conversion goes through the helpers
    /// below; the grid's index is the item's index.
    private(set) var listRows: [ListRow] = []
    private var rowOfEntry: [Int] = []
    /// The groups the list shows (none while it is not grouped), and those collapsed, by tab
    /// and folder, while the app runs.
    private(set) var listGroups: [EntryGroup] = []
    private var collapsedGroups: [String: Set<String>] = [:]
    /// Items whose tags were read at least once in this folder, for grouping by tag.
    private var tagRead: Set<String> = []
    private var tagReadFolder = ""
    private var groupTagLoad: Task<Void, Never>?
    /// Smoke test only: the clock the date groups are made against.
    static var groupingClockForSmoke: (() -> Date)?
    private var inlineRename: (entry: FileEntry, field: NSTextField)?
    /// The inline rename open is the naming of a folder New Folder just made: Escape cancels it.
    private var inlineRenameIsNewFolder = false
    /// A folder just made by New Folder, whose name opens for editing once the list shows it.
    private var pendingFolderRename: (id: String, tab: UUID?, parent: String, until: Date)?
    private var contextEntries: [FileEntry] = []
    // Finder tags of the items shown, read only for the rows on screen, off the main thread.
    private var tagCache: [String: [FinderTag]] = [:]
    /// Rows read since the folder was last listed; the others are read again when shown.
    private var tagFresh: Set<String> = []
    private var tagPending: [String: URL] = [:]
    private var tagLoad: Task<Void, Never>?
    /// For the smoke test and measurements: how long the last batch took, and its size.
    private(set) var lastTagBatch: (count: Int, duration: Duration) = (0, .zero)
    // Spring-loaded folders: a drag resting on a folder of the list or the grid opens it.
    private var springTracker: SpringLoadingTracker?
    private var springTimer: Timer?
    private var springWatch: Timer?
    /// Where the drag began: the tab, and for each tab where it opened folders, the history
    /// before and the last folder opened.
    private struct SpringOrigin {
        var tab: UUID?
        var folders: [UUID: (trail: SpringTrail, last: String)] = [:]
    }
    private var springTrail: SpringOrigin?
    private static let springTabPrefix = "tab:"
    private var springHovered: String?
    private var springDropped = false
    /// Smoke test only: the setting and the clock, so no system preference is touched.
    static var springSettingsForSmoke: SpringLoadingSettings?
    static var springClockForSmoke: (() -> Date)?
    /// The context menu of a folder of the tree, with the same commands as the list's.
    private let treeMenu = NSMenu()
    /// Whether the folder of `treeMenu` is one of the places at the top of the tree.
    private var treeMenuIsPlace = false
    /// Whether the tree, and not the list, was the last of the two to have the keyboard: the
    /// command bar then acts on the folder selected in the tree.
    private var treeIsActivePane = false
    private var firstResponderObservation: NSKeyValueObservation?
    private var renderedTabID: UUID?
    private var renderedPath: String?
    /// The folder last recorded as a recent folder, so that one stay is recorded once.
    private var lastRecordedVisit: String?
    private var rendering = false
    private var restoringLayout = true
    private var presentationSaveTask: Task<Void, Never>?
    private var keyMonitor: Any?
    private var searchWindow: FileSearchController?
    var fileSharing = FileSharingController()
    init(initialURL: URL, sidebarHome: URL? = nil, existingWorkspace: ExplorerWorkspace? = nil,
         existingTree: FolderTreeController? = nil) {
        let workspace = existingWorkspace ?? ExplorerWorkspace(reader: ApplicationDirectoryReader(), observerFactory: { DirectoryWatcher() })
        let preferences = ExplorerStyle.browserPreferences
        if workspace.tabs.isEmpty {
            workspace.addTab(at: initialURL, sortKey: preferences.sortKey, sortAscending: preferences.sortAscending, showHidden: preferences.showHidden)
        }
        self.workspace = workspace
        lastLocation = initialURL
        self.sidebarHome = sidebarHome
        tree = existingTree ?? FolderTreeController(home: sidebarHome ?? RealHome.url)
        tree.relocalize()
        let window = ExplorerWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: 740),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "My Explorer"
        window.minSize = NSSize(width: 820, height: 480)
        window.isReleasedWhenClosed = false
        window.contentView = ExplorerSurface(frame: NSRect(x: 0, y: 0, width: 1160, height: 740))
        super.init(window: window)
        window.addressField = address
        window.delegate = self
        // The newest window is where the next command comes from; operations under way keep their own.
        FileCommands.shared.owner = self
        gitState.onChange = { [weak self] in self?.renderGit() }
        gitState.shouldPoll = { [weak self] in self?.window?.isVisible == true && NSApp.isActive }
        buildInterface()
        window.contentView?.layoutSubtreeIfNeeded()
        restoreWindowFrame()
        lastPreviewWidth = preferences.previewWidth
        split.setPosition(max(165, min(preferences.sidebarWidth, split.bounds.width - 431)), ofDividerAt: 0)
        updatePreviewVisibility()
        applySavedColumns()
        workspace.onChange = { [weak self] changedID in
            guard let self else { return }
            guard self.workspace.activeTab != nil else { self.window?.performClose(nil); return }
            self.onSessionChange?()
            self.renderTabs()
            if changedID == nil || changedID == self.workspace.activeID { self.renderSession() }
        }
        workspace.onWillAutoRefresh = { [weak self] id in
            guard let self, self.workspace.activeID == id else { return }
            self.rememberView()
            self.forceGitRefresh = true
        }
        tree.onNavigate = { [weak self] url in self?.navigate(.visit(url)) }
        tree.onSelectionChange = { [weak self] byTree in
            guard let self, self.workspace.activeTab != nil else { return }
            // When the tree only follows the list (Back, the address bar), the command bar goes
            // back to the list: it must not act on the folder the tree moved to on its own.
            if byTree && !self.treeHasFocus { self.treeIsActivePane = false }
            self.updateCommandBar()
        }
        tree.fileMenuForFolder = { [weak self] entry, isPlace in
            guard let self else { return nil }
            self.endInlineRename()
            self.treeMenuIsPlace = isPlace
            self.rebuildContextMenu(self.treeMenu, entries: [entry])
            return self.treeMenu
        }
        firstResponderObservation = window.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.keyboardFocusChanged() }
        }
        tree.canBeFavorite = { [weak self] url in self?.canKeepAsShortcut(url) ?? false }
        tree.newMenuForFolder = { [weak self] url in self?.newSubmenuItem(in: url) }
        systemVolumes.start()
        tree.onDisconnectCloud = { [weak self] id in self?.promptToDisconnect(id) }
        tree.onRemoveMount = { [weak self] mount in self?.systemVolumes.remove(mount) }
        tree.onSavedSearch = { [weak self] in self?.presentSearch(saved: $0) }
        tree.onConnectServer = { [weak self] url in self?.systemVolumes.connect(url.absoluteString) }
        tree.onVolumeProperties = { [weak self] url, mount in self?.showVolumeProperties(at: url, mount: mount) }
        tree.onShowTrash = { [weak self] in
            guard let self else { return }
            self.showTrash()
            self.tree.show(self.session.history.current.url)
        }
        tree.onManageCloud = { [weak self] in self?.onManageCloud?() }
        NotificationCenter.default.addObserver(self, selector: #selector(shortcutGroupsChanged), name: FolderShortcuts.didChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(shortcutGroupsChanged), name: FolderPresence.didChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(cutChanged), name: FileCommands.cutDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(tagsChanged(_:)), name: SearchTagEditor.tagsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(macrosChanged), name: MacroCommands.didChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(applicationBecameActive), name: NSApplication.didBecomeActiveNotification, object: nil)
        previewPane.onExtractText = { [weak self] url in self?.onExtractText?(url) }
        previewPane.onRevealFile = { [weak self] url in self?.revealFromPreview(url) }
        table.openSelection = { [weak self] in self?.openSelected(nil) }
        table.goBack = { [weak self] in self?.goBack(nil) }
        table.toggleQuickLook = { [weak self] in self?.toggleQuickLook(nil) }
        installKeyboardNavigation()
        rebuildMenuStrip()
        renderTabs()
        renderSession()
        // The list has the keyboard from the start: the address shows the trail of folders
        // until it is clicked.
        window.contentView?.layoutSubtreeIfNeeded()
        refitTrail()
        showTrail(true)
        restoringLayout = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func buildInterface() {
        guard let content = window?.contentView else { return }
        content.wantsLayer = true

        let root = NSStackView()
        root.orientation = .vertical; root.alignment = .leading; root.spacing = 0
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])

        tabStrip.orientation = .horizontal
        tabStrip.alignment = .centerY
        tabStrip.spacing = 6
        tabStrip.translatesAutoresizingMaskIntoConstraints = false
        tabScroll.documentView = tabStrip
        tabScroll.hasHorizontalScroller = true
        tabScroll.autohidesScrollers = true
        tabScroll.drawsBackground = false
        tabScroll.heightAnchor.constraint(equalToConstant: 36 + max(0, ExplorerStyle.preferences.fontSize(for: .bars) - 12)).isActive = true
        NSLayoutConstraint.activate([
            tabStrip.leadingAnchor.constraint(equalTo: tabScroll.contentView.leadingAnchor),
            tabStrip.topAnchor.constraint(equalTo: tabScroll.contentView.topAnchor),
            tabStrip.heightAnchor.constraint(equalTo: tabScroll.contentView.heightAnchor),
            tabStrip.widthAnchor.constraint(greaterThanOrEqualTo: tabScroll.contentView.widthAnchor)
        ])
        menuStrip.orientation = .horizontal; menuStrip.alignment = .centerY; menuStrip.spacing = 2
        menuStrip.setAccessibilityIdentifier("explorer.menuStrip")
        let stripSpacer = NSView()
        stripSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        addBar(ExplorerStyle.stack([menuStrip, stripSpacer], spacing: 0), to: root, height: 28)
        let newTab = ExplorerStyle.button("plus", title: L10n.text("tab.new_tooltip"), target: self, action: #selector(newTab), outlined: true)
        newTabButton = newTab
        addBar(ExplorerStyle.stack([tabScroll], spacing: 6), to: root, height: 44)
        addLine(to: root)

        backButton = ExplorerStyle.button("arrow.left", title: L10n.text("navigation.back"), target: self, action: #selector(goBack), outlined: true)
        forwardButton = ExplorerStyle.button("arrow.right", title: L10n.text("navigation.forward"), target: self, action: #selector(goForward), outlined: true)
        upButton = ExplorerStyle.button("arrow.up", title: L10n.text("navigation.up"), target: self, action: #selector(goUp), outlined: true)
        let refresh = ExplorerStyle.button("arrow.clockwise", title: L10n.text("navigation.refresh"), target: self, action: #selector(refresh), outlined: true)
        // The navigation buttons carry the drawn icons; AppKit dims them by itself when disabled.
        let drawn: [(NSButton?, ExplorerIcon)] = [(newTab, .newTab), (backButton, .back), (forwardButton, .forward), (upButton, .up), (refresh, .refresh)]
        for case let (button?, icon) in drawn {
            button.image = PremiumIcons.image(icon, side: 22, description: button.toolTip)
            button.imageScaling = .scaleProportionallyDown
        }
        address.placeholderString = L10n.text("address.placeholder")
        address.font = .systemFont(ofSize: 13)
        address.bezelStyle = .roundedBezel
        address.delegate = self
        addressSuggestions.submit = { [weak self] in self?.addressSubmitted(nil) }
        address.target = self; address.action = #selector(addressSubmitted)
        address.setAccessibilityLabel(L10n.text("address.accessibility"))
        address.setAccessibilityIdentifier("explorer.address")
        address.setContentHuggingPriority(.defaultLow, for: .horizontal)
        filter.placeholderString = L10n.text("filter.placeholder")
        filter.delegate = self
        filter.sendsSearchStringImmediately = true
        filter.setAccessibilityLabel(L10n.text("filter.accessibility"))
        filter.setAccessibilityIdentifier("explorer.filter")
        filter.widthAnchor.constraint(equalToConstant: 225).isActive = true
        // One bar for the place: the trail of folders lies over the address field and gives way
        // to the path in text when the field is clicked or takes the keyboard.
        let place = NSView()
        address.controlSize = .large
        filter.controlSize = .large
        breadcrumbs.orientation = .horizontal; breadcrumbs.alignment = .centerY; breadcrumbs.spacing = 1
        breadcrumbs.setAccessibilityLabel(L10n.text("breadcrumbs.accessibility"))
        for view in [address, breadcrumbs] as [NSView] { view.translatesAutoresizingMaskIntoConstraints = false; place.addSubview(view) }
        place.setContentHuggingPriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            address.leadingAnchor.constraint(equalTo: place.leadingAnchor), address.trailingAnchor.constraint(equalTo: place.trailingAnchor),
            address.topAnchor.constraint(equalTo: place.topAnchor), address.bottomAnchor.constraint(equalTo: place.bottomAnchor),
            breadcrumbs.leadingAnchor.constraint(equalTo: place.leadingAnchor, constant: 5),
            breadcrumbs.trailingAnchor.constraint(equalTo: place.trailingAnchor, constant: -5),
            breadcrumbs.centerYAnchor.constraint(equalTo: place.centerYAnchor)
        ])
        (address as? AddressField)?.onFocus = { [weak self] in self?.addressTookKeyboard() }
        (address as? AddressField)?.onEditing = { [weak self] in self?.showTrail(!$0) }
        showTrail(true)
        let navigation = ExplorerStyle.stack([backButton, forwardButton, upButton, refresh, place, filter], spacing: 6)
        addBar(navigation, to: root, height: 54)
        addLine(to: root)

        func command(_ icon: ExplorerIcon, _ key: String, _ action: Selector, id: String) -> NSButton {
            let title = L10n.text(key).replacingOccurrences(of: "…", with: "")
            let button = ExplorerStyle.button("circle", title: title, target: self, action: action, outlined: true)
            button.image = PremiumIcons.image(icon, side: 22, description: title)
            button.imageScaling = .scaleProportionallyDown
            button.setAccessibilityIdentifier("explorer.command." + id)
            return button
        }
        func menuButton(_ button: ToolbarMenuButton, _ icon: ExplorerIcon, _ key: String, id: String) {
            let title = L10n.text(key)
            button.title = title
            button.image = PremiumIcons.image(icon, side: 20, description: title)
            button.imagePosition = .imageLeading
            button.imageScaling = .scaleProportionallyDown
            button.toolTip = title
            button.setAccessibilityLabel(title)
            button.setAccessibilityIdentifier(id)
            button.dropMenu.delegate = self
            button.dropMenu.autoenablesItems = true
        }
        func item(_ menu: NSMenu, _ key: String, _ action: Selector, _ icon: ExplorerIcon? = nil, id: String? = nil) {
            let entry = menu.addItem(withTitle: L10n.text(key), action: action, keyEquivalent: "")
            entry.target = self
            if let icon { entry.image = PremiumIcons.image(icon, side: 18) }
            if let id { entry.identifier = NSUserInterfaceItemIdentifier(id) }
        }
        menuButton(newButton, .newItem, "command.new", id: "explorer.command.new")
        item(newButton.dropMenu, "command.new_folder", #selector(newFolder), .folder)
        addNewFileItems(to: newButton.dropMenu)
        item(newButton.dropMenu, "command.new_tab", #selector(newTab(_:)), .newTab)
        let cut = command(.cut, "command.cut_files", #selector(cutFiles), id: "cut")
        let copy = command(.copy, "command.copy_files", #selector(copyFiles), id: "copy")
        pasteButton = command(.paste, "command.paste_files", #selector(pasteFiles), id: "paste")
        let rename = command(.rename, "command.rename", #selector(renameInList), id: "rename")
        let share = command(.share, "command.share", #selector(shareFiles), id: "share")
        let delete = command(.delete, "command.delete", #selector(trashFiles), id: "delete")
        selectionButtons = [(cut, .changeable), (copy, .any), (rename, .oneLocal), (share, .shareable), (delete, .changeable)]

        menuButton(sortButton, .sort, "view.sort", id: "explorer.sortMenu")
        for entry in Self.sortItems(target: self) { sortButton.dropMenu.addItem(entry) }
        sortButton.dropMenu.addItem(.separator())
        let groupMenu = sortButton.dropMenu.addItem(withTitle: L10n.text("view.group_by"), action: nil, keyEquivalent: "")
        groupMenu.submenu = NSMenu(title: groupMenu.title)
        for entry in Self.groupItems(target: self) { groupMenu.submenu?.addItem(entry) }
        menuButton(viewButton, .view, "menu.view", id: "explorer.viewMenu")
        for entry in Self.viewModeItems(target: self) { viewButton.dropMenu.addItem(entry) }
        viewButton.dropMenu.addItem(.separator())
        item(viewButton.dropMenu, "view.hidden", #selector(toggleHidden))
        item(viewButton.dropMenu, "view.extensions", #selector(toggleFileExtensions))
        item(viewButton.dropMenu, "preview.title", #selector(togglePreviewPane))

        moreButton.title = ""
        moreButton.image = PremiumIcons.image(.more, side: 20, description: L10n.text("menu.more"))
        moreButton.imagePosition = .imageOnly
        moreButton.toolTip = L10n.text("menu.more")
        moreButton.setAccessibilityLabel(L10n.text("menu.more"))
        moreButton.setAccessibilityIdentifier("explorer.moreMenu")
        moreButton.dropMenu.delegate = self
        moreButton.widthAnchor.constraint(equalToConstant: 46).isActive = true
        item(moreButton.dropMenu, "command.copy_path", #selector(copyPath), .copy, id: "explorer.command.copyPath")
        item(moreButton.dropMenu, "ocr.title", #selector(extractText), .text, id: "explorer.toolbar.extractText")
        item(moreButton.dropMenu, "ocr.create_pdf", #selector(batchOCR), .pdf, id: "explorer.toolbar.searchablePDF")
        moreButton.dropMenu.addItem(.separator())
        item(moreButton.dropMenu, "font.title", #selector(showFontSettings))
        item(moreButton.dropMenu, "options.title", #selector(showOptions))
        item(moreButton.dropMenu, "cloud.manage", #selector(manageCloud), .cloud)

        previewButton.title = L10n.text("preview.title")
        previewButton.image = PremiumIcons.image(.previewPane, side: 22, description: previewButton.title)
        previewButton.imageScaling = .scaleProportionallyDown
        previewButton.imagePosition = .imageOnly
        previewButton.setButtonType(.pushOnPushOff)
        previewButton.showsSelection = true
        previewButton.target = self; previewButton.action = #selector(togglePreviewPane)
        previewButton.toolTip = previewButton.title
        previewButton.setAccessibilityLabel(previewButton.title)
        previewButton.setAccessibilityIdentifier("explorer.preview.toggle")
        previewButton.widthAnchor.constraint(equalToConstant: 32).isActive = true
        previewButton.heightAnchor.constraint(equalToConstant: 30).isActive = true

        func divider() -> NSView {
            let line = NSBox(); line.boxType = .custom; line.borderWidth = 0
            line.fillColor = .separatorColor
            line.widthAnchor.constraint(equalToConstant: 1).isActive = true
            line.heightAnchor.constraint(equalToConstant: 20).isActive = true
            return line
        }
        macroRecordButton.title = ""
        macroRecordButton.imagePosition = .imageOnly
        macroRecordButton.imageScaling = .scaleProportionallyDown
        macroRecordButton.target = self; macroRecordButton.action = #selector(toggleMacroRecording)
        macroRecordButton.setAccessibilityIdentifier("explorer.macro.record")
        macroRecordButton.widthAnchor.constraint(equalToConstant: 32).isActive = true
        macroRecordButton.heightAnchor.constraint(equalToConstant: 30).isActive = true
        macroRunButton.title = ""
        macroRunButton.image = PremiumIcons.image(.macroPlay, side: 20, description: L10n.text("macro.run"))
        macroRunButton.imagePosition = .imageOnly
        macroRunButton.toolTip = L10n.text("macro.run")
        macroRunButton.setAccessibilityLabel(L10n.text("macro.run"))
        macroRunButton.setAccessibilityIdentifier("explorer.macro.run")
        macroRunButton.dropMenu.delegate = self
        macroRunButton.primaryAction = { [weak self] in
            guard let self else { return }
            if !MacroCommands.shared.runCurrent() { self.macroRunButton.showMenu(nil) }
        }
        macroRunButton.widthAnchor.constraint(equalToConstant: 52).isActive = true
        updateMacroControls()

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for view in [newButton, divider(), cut, copy, pasteButton, rename, share, delete, divider(), macroRecordButton, macroRunButton, spacer,
                     sortButton, viewButton, previewButton, moreButton] as [NSView] { commandBar.addArrangedSubview(view) }
        commandBar.orientation = .horizontal; commandBar.alignment = .centerY; commandBar.spacing = 6
        commandBar.setCustomSpacing(10, after: newButton)
        commandBar.setCustomSpacing(10, after: commandBar.arrangedSubviews[1])
        for menu in toolbarMenus { ExplorerStyle.configureMenu(menu) }
        addBar(commandBar, to: root, height: 46)
        addLine(to: root)

        errorLabel.maximumNumberOfLines = 2
        errorLabel.lineBreakMode = .byTruncatingTail
        // A long path must be cut, never widen the window past the screen.
        errorLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        errorLabel.isHidden = true
        root.addArrangedSubview(errorLabel)
        errorLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16).isActive = true
        errorLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16).isActive = true
        retryButton.title = L10n.text("directory.retry")
        retryButton.bezelStyle = .rounded
        retryButton.controlSize = .small
        retryButton.target = self; retryButton.action = #selector(ExplorerWindowController.refresh(_:))
        retryButton.setAccessibilityIdentifier("directory.retry")
        retryButton.isHidden = true
        root.addArrangedSubview(retryButton)
        retryButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16).isActive = true
        networkHint.maximumNumberOfLines = 3
        networkHint.lineBreakMode = .byWordWrapping
        networkHint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        networkHintButton.title = L10n.text("network.settings")
        networkHintButton.target = self; networkHintButton.action = #selector(openFilesAndFoldersSettings)
        networkHintBar.orientation = .horizontal; networkHintBar.alignment = .centerY; networkHintBar.spacing = 10
        networkHintBar.isHidden = true
        root.addArrangedSubview(networkHintBar)
        networkHintBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16).isActive = true
        networkHintBar.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -16).isActive = true

        split.isVertical = true
        split.dividerStyle = .thin
        split.delegate = self
        let sidebar = NSView()
        sidebar.wantsLayer = true
        let heading = ExplorerStyle.label(L10n.text("view.navigation"), size: 10, color: .secondaryLabelColor)
        heading.font = .systemFont(ofSize: 10, weight: .semibold)
        for view in [heading, tree.scrollView] { view.translatesAutoresizingMaskIntoConstraints = false; sidebar.addSubview(view) }
        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 18),
            heading.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 18),
            tree.scrollView.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 10),
            tree.scrollView.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 4),
            tree.scrollView.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -4),
            tree.scrollView.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor),
            sidebar.widthAnchor.constraint(greaterThanOrEqualToConstant: 165)
        ])
        let details = NSView()
        configureTable()
        fileScroll.documentView = table
        fileScroll.hasVerticalScroller = true; fileScroll.hasHorizontalScroller = true
        fileScroll.autohidesScrollers = true
        fileScroll.translatesAutoresizingMaskIntoConstraints = false
        details.addSubview(fileScroll)
        configureGrid()
        for view in [galleryStage, gridScroll] { view.translatesAutoresizingMaskIntoConstraints = false; details.addSubview(view) }
        gridTop = gridScroll.topAnchor.constraint(equalTo: details.topAnchor)
        gridHeight = gridScroll.heightAnchor.constraint(equalToConstant: FileGridMetrics.galleryStripHeight)
        gridHeight.priority = NSLayoutConstraint.Priority(999) // a very short window squeezes the strip, not the layout
        message.translatesAutoresizingMaskIntoConstraints = false
        details.addSubview(message)
        #if APP_STORE
        noAccess.translatesAutoresizingMaskIntoConstraints = false
        noAccess.isHidden = true
        details.addSubview(noAccess)
        NSLayoutConstraint.activate([
            noAccess.leadingAnchor.constraint(equalTo: details.leadingAnchor),
            noAccess.trailingAnchor.constraint(equalTo: details.trailingAnchor),
            noAccess.topAnchor.constraint(equalTo: details.topAnchor),
            noAccess.bottomAnchor.constraint(equalTo: details.bottomAnchor)
        ])
        noAccess.onGrant = { [weak self] url in
            guard let self else { return }
            Task { await SandboxAccess.shared.request(.folder(url), in: self.window) }
        }
        requestGitAccess = { [weak self] url in
            guard let self else { return }
            Task { await SandboxAccess.shared.request(.folder(url), in: self.window) }
        }
        #endif
        NSLayoutConstraint.activate([
            gridScroll.leadingAnchor.constraint(equalTo: details.leadingAnchor),
            gridScroll.trailingAnchor.constraint(equalTo: details.trailingAnchor),
            gridScroll.bottomAnchor.constraint(equalTo: details.bottomAnchor),
            gridTop,
            galleryStage.leadingAnchor.constraint(equalTo: details.leadingAnchor),
            galleryStage.trailingAnchor.constraint(equalTo: details.trailingAnchor),
            galleryStage.topAnchor.constraint(equalTo: details.topAnchor),
            galleryStage.bottomAnchor.constraint(equalTo: gridScroll.topAnchor),
            fileScroll.leadingAnchor.constraint(equalTo: details.leadingAnchor),
            fileScroll.trailingAnchor.constraint(equalTo: details.trailingAnchor),
            fileScroll.topAnchor.constraint(equalTo: details.topAnchor),
            fileScroll.bottomAnchor.constraint(equalTo: details.bottomAnchor),
            message.centerXAnchor.constraint(equalTo: details.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: details.centerYAnchor),
            details.widthAnchor.constraint(greaterThanOrEqualToConstant: 430)
        ])
        split.addArrangedSubview(sidebar); split.addArrangedSubview(details)
        root.addArrangedSubview(split)
        split.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        split.heightAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
        sidebar.frame.size.width = 230

        addLine(to: root)
        progress.style = .spinning; progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        progress.widthAnchor.constraint(equalToConstant: 16).isActive = true
        progress.heightAnchor.constraint(equalToConstant: 16).isActive = true
        let statusSpacer = NSView()
        statusSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        gitSummary.lineBreakMode = .byTruncatingTail
        gitSummary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        gitSummary.setAccessibilityIdentifier("explorer.git.summary")
        gitSummary.isHidden = true
        gitAccess.bezelStyle = .inline
        gitAccess.controlSize = .small
        gitAccess.target = self
        gitAccess.action = #selector(grantGitAccess)
        gitAccess.setAccessibilityIdentifier("explorer.git.grantAccess")
        gitAccess.isHidden = true
        vaultLock.bezelStyle = .inline
        vaultLock.controlSize = .small
        vaultLock.image = NSImage(systemSymbolName: "lock", accessibilityDescription: nil)
        vaultLock.imagePosition = .imageLeading
        vaultLock.target = self
        vaultLock.action = #selector(lockShownFolder)
        vaultLock.setAccessibilityIdentifier("explorer.vault.lock")
        vaultLock.isHidden = true
        addBar(ExplorerStyle.stack([progress, status, statusSpacer, vaultLock, gitSummary, gitAccess]), to: root, height: 30)
        applyBarFonts(to: root)
    }

    private func applyBarFonts(to view: NSView) {
        guard view !== split else { return }
        if let field = view as? NSTextField { field.font = ExplorerStyle.font(.bars) }
        if let button = view as? NSButton { button.font = ExplorerStyle.font(.bars) }
        if let picker = view as? NSPopUpButton, let font = picker.font {
            picker.bezelStyle = .regularSquare
            picker.heightAnchor.constraint(greaterThanOrEqualToConstant: ceil(font.ascender - font.descender) + 12).isActive = true
            picker.setContentCompressionResistancePriority(.required, for: .vertical)
            if let menu = picker.menu { ExplorerStyle.configureMenu(menu) }
        }
        for child in view.subviews { applyBarFonts(to: child) }
    }

    private func addBar(_ bar: NSView, to root: NSStackView, height: CGFloat) {
        let wrapper = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(bar)
        root.addArrangedSubview(wrapper)
        NSLayoutConstraint.activate([
            wrapper.widthAnchor.constraint(equalTo: root.widthAnchor),
            wrapper.heightAnchor.constraint(equalToConstant: height + max(0, ExplorerStyle.preferences.fontSize(for: .bars) - 12)),
            bar.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 12),
            bar.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -12),
            bar.centerYAnchor.constraint(equalTo: wrapper.centerYAnchor)
        ])
    }

    static let cloudColumn = NSUserInterfaceItemIdentifier("icloud")
    private let cloudDownloads = ICloudDownloadMonitor()
    /// Items this window saw finish downloading and the listing still reports as online-only: a
    /// large folder takes seconds to read again, and the cloud must not come back meanwhile.
    private var cloudDownloaded: Set<String> = []
    /// Where a deletion left the list without a selection: the items that now stand just below
    /// and just above what was removed, so the arrow keys carry on from there.
    private var deletionAnchor: (below: String?, above: String?, folder: String)?
    /// Smoke test only: what the arrows take after a deletion.
    var deletionAnchorForSmoke: (below: String?, above: String?)? { deletionAnchor.map { ($0.below, $0.above) } }
    /// Items whose deletion is under way: still in the list, but not to be selected next.
    private var deletionsUnderWay: Set<String> = []
    private lazy var cloudBatch = ICloudBatchDownloader(monitor: cloudDownloads)
    private var cloudBatchPreparing = false
    private var cloudBatchPrepare: Task<Void, Never>?
    private var cloudBatchRefresh: Task<Void, Never>?

    /// A narrow column with the iCloud state of each item; shown only in folders that are in iCloud.
    private func makeCloudColumn() -> NSTableColumn {
        let column = NSTableColumn(identifier: Self.cloudColumn)
        let title = L10n.text("icloud.batch.header_tip")
        column.title = ""
        column.headerToolTip = title
        column.width = 30; column.minWidth = 26; column.maxWidth = 44
        column.headerCell = SortHeaderCell(textCell: "")
        column.headerCell.lineBreakMode = .byTruncatingTail
        column.headerCell.attributedStringValue = Self.cloudHeader(symbol: "icloud", description: title)
        column.isHidden = true
        return column
    }

    private static func cloudHeader(symbol name: String, description: String) -> NSAttributedString {
        guard let symbol = ExplorerStyle.symbol(name, description: description)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)) else { return NSAttributedString(string: "") }
        let attachment = NSTextAttachment()
        attachment.image = symbol
        let header = NSMutableAttributedString(attachment: attachment)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        header.addAttributes([.paragraphStyle: paragraph, .foregroundColor: NSColor.headerTextColor],
                             range: NSRange(location: 0, length: header.length))
        return header
    }

    /// The header of the iCloud column is a command: download everything, or stop while that runs.
    private func updateCloudHeader() {
        guard let column = table.tableColumn(withIdentifier: Self.cloudColumn) else { return }
        let running = cloudBatch.isRunning
        let tip = L10n.text(running ? "icloud.batch.stop_tip" : "icloud.batch.header_tip")
        column.headerToolTip = tip
        column.headerCell.attributedStringValue = Self.cloudHeader(symbol: running ? "stop.circle" : "icloud", description: tip)
        table.headerView?.needsDisplay = true
    }

    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        guard tableColumn.identifier == Self.cloudColumn else { return }
        if cloudBatch.isRunning { cloudBatch.stop(); return }
        // A second click while the folders are still being looked through gives up.
        if cloudBatchPreparing { cloudBatchPrepare?.cancel(); return }
        let selected = selectedTableEntries()
        startCloudBatch(selected.count > 1 ? selected : visibleEntries)
    }

    @objc private func downloadSelectionFromICloud(_ sender: Any?) { startCloudBatch(commandEntries(sender)) }
    @objc private func downloadAllFromICloud(_ sender: Any?) { startCloudBatch(visibleEntries) }
    @objc private func stopCloudBatch(_ sender: Any?) { cloudBatchPrepare?.cancel(); cloudBatch.stop() }

    private func startCloudBatch(_ scope: [FileEntry]) {
        guard !cloudBatch.isRunning, !cloudBatchPreparing, !session.blocksInteraction,
              session.history.current.url.isFileURL, window != nil else { return }
        cloudBatchPreparing = true
        cloudBatchPrepare = Task { [weak self] in
            await self?.prepareCloudBatch(scope)
            guard let self else { return }
            self.cloudBatchPreparing = false
            self.cloudBatchPrepare = nil
            if self.workspace.activeTab != nil { self.renderStatusText() }
        }
    }

    /// Finds out what there is to download, asks what has to be asked (subfolders, a large
    /// number of files, a disk without room for all of it) and starts the queue.
    private func prepareCloudBatch(_ scope: [FileEntry]) async {
        guard let window else { return }
        let location = session.history.current.url, activeSession = session
        let number: (Int) -> String = { $0.formatted(.number.locale(L10n.current.locale)) }
        func ask(_ title: String, _ message: String, buttons: [String], style: NSAlert.Style = .informational) async -> Int {
            let alert = NSAlert()
            alert.alertStyle = style
            alert.messageText = title
            alert.informativeText = message
            for button in buttons { alert.addButton(withTitle: button) }
            let response = await alert.beginSheetModal(for: window)
            return response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        }
        let cancel = L10n.text("dialog.cancel")
        var includeFolders = false
        let folders = scope.filter(ICloudBatch.isFolder).count
        if folders > 0 {
            switch await ask(L10n.text("icloud.batch.subfolders_title"), L10n.format("icloud.batch.subfolders_message", number(folders)),
                             buttons: [L10n.text("icloud.batch.include"), L10n.text("icloud.batch.files_only"), cancel]) {
            case 0: includeFolders = true
            case 1: break
            default: return
            }
        }
        renderStatusText()
        let folderContents = includeFolders
        let worker = Task.detached(priority: .userInitiated) {
            (ICloudBatch.plan(scope, includingFolders: folderContents), ICloudBatch.volume(at: location))
        }
        var (items, volume) = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled, workspace.activeTab != nil, session === activeSession,
              session.history.current.url == location, !cloudBatch.isRunning else { return }
        guard !items.isEmpty else {
            _ = await ask(L10n.text("icloud.batch.nothing"), "", buttons: [L10n.text("dialog.confirm")])
            return
        }
        // Without the disk's figures there is no telling what fits: nothing is downloaded.
        guard let space = volume else {
            _ = await ask(L10n.text("icloud.batch.space_unknown"), "", buttons: [L10n.text("dialog.confirm")], style: .warning)
            return
        }
        // What is already on its way, asked for one by one or left by a stopped batch, takes room too.
        let total = ICloudBatch.totalSize(items), bytes = L10n.current.bytes, arriving = cloudDownloads.pendingBytes
        let room = ICloudBatch.Volume(available: space.available - arriving, total: space.total)
        volume = room
        if let space = volume, !space.fits(total) {
            let fitting = ICloudBatch.countThatFits(items, in: space)
            guard fitting > 0 else {
                _ = await ask(L10n.text("icloud.batch.space_title"),
                              L10n.format("icloud.batch.no_space_message", bytes(total), bytes(space.available), bytes(space.reserve)),
                              buttons: [L10n.text("dialog.confirm")], style: .warning)
                return
            }
            let message = L10n.format("icloud.batch.space_message", number(items.count), bytes(total), bytes(space.available),
                                      bytes(space.reserve), number(fitting))
            guard await ask(L10n.text("icloud.batch.space_title"), message,
                            buttons: [L10n.text("icloud.batch.download_fitting"), cancel], style: .warning) == 0 else { return }
            items = Array(items.prefix(fitting))
        } else if items.count > ICloudBatch.confirmationThreshold {
            let message = L10n.format("icloud.batch.confirm_message", bytes(total), bytes(volume?.available ?? 0))
            guard await ask(L10n.format("icloud.batch.confirm_title", number(items.count)), message,
                            buttons: [L10n.text("icloud.batch.download"), cancel]) == 0 else { return }
        }
        guard !Task.isCancelled, workspace.activeTab != nil, session === activeSession, !cloudBatch.isRunning else { return }
        cloudBatch.start(items, folder: location)
    }

    /// Whether the list shows the folder the running (or just ended) batch was started from.
    private var showsCloudBatchFolder: Bool {
        guard workspace.activeTab != nil, let folder = cloudBatch.folder else { return false }
        let location = session.history.current.url
        return location.isFileURL && location.standardizedFileURL.path == folder.standardizedFileURL.path
    }

    private func cloudBatchEnded(_ end: ICloudBatchDownloader.End) {
        cloudBatchRefresh?.cancel(); cloudBatchRefresh = nil
        guard workspace.activeTab != nil else { return }
        updateCloudHeader()
        renderStatusText()
        if showsCloudBatchFolder { session.refreshKeepingView() }
        guard let window else { return }
        let number: (Int) -> String = { $0.formatted(.number.locale(L10n.current.locale)) }
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch end {
        case .outOfSpace(let remaining, let volume):
            alert.messageText = L10n.text("icloud.batch.stopped_space_title")
            alert.informativeText = L10n.format("icloud.batch.stopped_space_message", number(remaining),
                                                L10n.current.bytes(volume.available), L10n.current.bytes(volume.reserve))
        case .spaceUnknown:
            alert.messageText = L10n.text("icloud.batch.space_unknown")
        case .finished(let failed) where failed > 0:
            alert.messageText = L10n.format("icloud.batch.failed_message", number(failed))
        default: return
        }
        alert.addButton(withTitle: L10n.text("dialog.confirm"))
        alert.beginSheetModal(for: window) { _ in }
    }

    /// While a batch runs the folder is read again every few seconds, not at every file.
    private func scheduleCloudBatchRefresh() {
        guard cloudBatchRefresh == nil else { return }
        cloudBatchRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self else { return }
            self.cloudBatchRefresh = nil
            if self.showsCloudBatchFolder, !self.session.blocksInteraction { self.session.refreshKeepingView() }
        }
    }

    @objc private func cloudStatusClicked(_ sender: NSButton) {
        guard let entry = entry(atRow: table.row(for: sender)), !session.blocksInteraction else { return }
        startICloudDownload(entry)
    }

    /// The iCloud state of one row: the download in progress when this window asked for it,
    /// otherwise the state the listing read.
    private func cloudState(of entry: FileEntry) -> (state: ICloudAvailability?, download: ICloudDownloadMonitor.Status?) {
        var state = entry.secureFolderURL == nil ? entry.iCloudAvailability : nil
        let download = state == nil ? nil : cloudDownloads.status(for: entry.url)
        if download == nil, state != nil, state != .available, cloudDownloaded.contains(entry.url.path) { state = .available }
        return (state, download)
    }

    private func configureCloudCell(_ cell: CloudStatusCell, for entry: FileEntry) {
        let (state, download) = cloudState(of: entry)
        var description = state.map { L10n.text("icloud." + $0.rawValue) }
        switch download {
        case .waiting?: description = L10n.text("icloud.downloading")
        case .fraction(let value)?:
            let percent = value.formatted(.percent.precision(.fractionLength(0)).locale(L10n.current.locale))
            description = L10n.format("icloud.downloading_progress", percent)
        case nil: break
        }
        cell.configure(state: state, description: description,
                       canDownload: (state == .onlineOnly || state == .failed) && download == nil, download: download)
    }

    /// Updates the status cell of one item where it stands, without reloading the list.
    private func updateCloudCell(for url: URL) {
        let path = url.path
        if viewMode != .details {
            if let index = visibleEntries.firstIndex(where: { $0.url.path == path }),
               let place = gridIndex(forEntry: index),
               let item = grid.item(at: IndexPath(item: place, section: 0)) as? FileGridItem { configureGridItem(item, for: visibleEntries[index]) }
            return
        }
        let column = table.column(withIdentifier: Self.cloudColumn)
        guard column >= 0, let index = visibleEntries.firstIndex(where: { $0.url.path == path }), let row = row(forEntry: index),
              let cell = table.view(atColumn: column, row: row, makeIfNecessary: false) as? CloudStatusCell else { return }
        configureCloudCell(cell, for: visibleEntries[index])
    }

    private func observeCloudDownloads() {
        cloudDownloads.onProgress = { [weak self] url in self?.updateCloudCell(for: url) }
        cloudBatch.onProgress = { [weak self] in self?.updateCloudHeader(); self?.renderStatusText() }
        cloudBatch.onEnd = { [weak self] end in self?.cloudBatchEnded(end) }
        cloudDownloads.onFinish = { [weak self] url, downloaded in
            guard let self else { return }
            if downloaded { self.cloudDownloaded.insert(url.path) }
            self.updateCloudCell(for: url)
            self.updateGalleryStage()
            // The batch reports its own outcome and reads the folder at its own pace; an item
            // asked for on its own while a batch runs is treated as usual, below.
            if self.cloudBatch.itemFinished(url, downloaded: downloaded) {
                if self.cloudBatch.isRunning { self.scheduleCloudBatchRefresh() }
                return
            }
            // The tab may show another folder by now: only the folder that holds the item is
            // refreshed, and only there is a failure worth a message.
            let location = self.session.history.current.url
            guard location.isFileURL, location.standardizedFileURL.path == url.deletingLastPathComponent().standardizedFileURL.path else { return }
            if !downloaded {
                self.errorLabel.stringValue = L10n.format("icloud.download_failed", url.lastPathComponent)
                self.errorLabel.isHidden = false
            }
            self.session.refreshKeepingView()
        }
    }

    /// Asks iCloud for the item and refreshes its state in place. Nothing moves, so the list keeps
    /// its scroll position and selection, and no progress panel is shown: the download itself runs
    /// in iCloud and shows in the status column.
    private func startICloudDownload(_ entry: FileEntry) {
        guard entry.iCloudAvailability != nil, !session.blocksInteraction else { return }
        let url = entry.url, name = entry.name, activeSession = session
        // The icon answers the click at once; the progress follows when iCloud reports it.
        let started = cloudDownloads.begin(url, size: entry.size ?? 0)
        Task { [weak self] in
            // One file is held to the same rule as a batch: the disk's reserve is not touched.
            let space = await Task.detached { ICloudBatch.volume(at: url.deletingLastPathComponent()) }.value
            if let self, let space, !space.fits(self.cloudDownloads.pendingBytes) {
                if started { self.cloudDownloads.cancel(url) }
                guard self.workspace.activeTab != nil, self.session === activeSession else { return }
                self.errorLabel.stringValue = L10n.format("icloud.batch.no_room", name)
                self.errorLabel.isHidden = false
                return
            }
            do { try await Task.detached { try ICloudAvailability.request(.download, at: url) }.value }
            catch {
                if started { self?.cloudDownloads.cancel(url) }
                guard let self, self.session === activeSession else { return }
                self.errorLabel.stringValue = L10n.format("icloud.download_failed", name)
                self.errorLabel.isHidden = false
                return
            }
            // No reload here: the cell already follows the download, and reading a large folder
            // now would only delay the reading that follows its end.
        }
    }

    private func applySavedColumns() {
        let preferences = ExplorerStyle.browserPreferences
        for (index, identifier) in preferences.columnOrder.enumerated() {
            let current = table.column(withIdentifier: NSUserInterfaceItemIdentifier(identifier))
            if current >= 0 { table.moveColumn(current, toColumn: index) }
        }
        // The iCloud column is not part of the saved layout: it always goes right after the name.
        let cloud = table.column(withIdentifier: Self.cloudColumn), name = table.column(withIdentifier: NSUserInterfaceItemIdentifier("name"))
        if cloud >= 0, name >= 0 { table.moveColumn(cloud, toColumn: cloud > name ? name + 1 : name) }
        for column in table.tableColumns {
            if let width = preferences.columnWidths[column.identifier.rawValue] { column.width = width }
        }
    }

    func window(_ window: NSWindow, willPositionSheet sheet: NSWindow, using rect: NSRect) -> NSRect {
        DialogPlacement.sheetAnchor(sheet, in: window)
    }

    private func restoreWindowFrame() {
        guard let window else { return }
        guard var frame = ExplorerStyle.browserPreferences.windowFrame,
              let main = NSScreen.main else { window.center(); return }
        let screen = NSScreen.screens.max { left, right in
            let a = left.visibleFrame.intersection(frame), b = right.visibleFrame.intersection(frame)
            return (a.isNull ? 0 : a.width * a.height) < (b.isNull ? 0 : b.width * b.height)
        }
        let visible = screen.flatMap { $0.visibleFrame.intersects(frame) ? $0.visibleFrame : nil } ?? main.visibleFrame
        frame.size.width = min(frame.width, visible.width)
        frame.size.height = min(frame.height, visible.height)
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        window.setFrame(frame, display: false)
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func schedulePresentationSave() {
        guard !restoringLayout else { return }
        presentationSaveTask?.cancel()
        presentationSaveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            self?.savePresentation()
        }
    }

    func savePresentation() {
        presentationSaveTask?.cancel(); presentationSaveTask = nil
        guard !restoringLayout else { return }
        let preferences = ExplorerStyle.browserPreferences
        preferences.setColumns(order: table.tableColumns.map { $0.identifier.rawValue },
            widths: Dictionary(uniqueKeysWithValues: table.tableColumns.map { ($0.identifier.rawValue, $0.width) }))
        preferences.sidebarWidth = sidebarWidth
        preferences.previewWidth = previewPaneWidth
        if let window, !window.styleMask.contains(.fullScreen) { preferences.setWindowFrame(window.frame) }
    }

    func tableViewColumnDidMove(_ notification: Notification) { positionRenameField(); schedulePresentationSave() }
    func tableViewColumnDidResize(_ notification: Notification) { positionRenameField(); schedulePresentationSave() }
    func splitViewDidResizeSubviews(_ notification: Notification) { schedulePresentationSave() }
    func windowDidMove(_ notification: Notification) { schedulePresentationSave() }
    func windowDidResize(_ notification: Notification) { schedulePresentationSave(); refitTrail() }

    private func addLine(to root: NSStackView) {
        let separator = ExplorerStyle.separator()
        root.addArrangedSubview(separator)
        separator.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
    }

    private func configureTable() {
        let columns: [(String, String, CGFloat)] = [("name", L10n.text("column.name"), 390), ("modified", L10n.text("column.modified"), 165),
                                                   ("kind", L10n.text("column.kind"), 150), ("size", L10n.text("column.size"), 95)]
        for (key, title, width) in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key))
            column.title = title; column.width = width; column.minWidth = 75
            column.headerCell = SortHeaderCell(textCell: title)
            column.headerToolTip = title
            column.headerCell.alignment = .left
            column.headerCell.lineBreakMode = .byTruncatingTail
            column.headerCell.font = ExplorerStyle.font(.files)
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .left
            paragraph.lineBreakMode = .byTruncatingTail
            column.headerCell.attributedStringValue = NSAttributedString(string: title,
                attributes: [.font: ExplorerStyle.font(.files), .foregroundColor: NSColor.headerTextColor,
                             .paragraphStyle: paragraph])
            column.sortDescriptorPrototype = NSSortDescriptor(key: key, ascending: true)
            table.addTableColumn(column)
            if key == "name" { table.addTableColumn(makeCloudColumn()) }
        }
        observeCloudDownloads()
        table.style = .plain
        table.rowHeight = FileTypeIcon.listRowHeight
        table.headerView?.frame.size.height = max(24, ExplorerStyle.preferences.fontSize(for: .files) + 12)
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.usesAlternatingRowBackgroundColors = false
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        table.dataSource = self; table.delegate = self
        table.registerForDraggedTypes(FileClipboard.dragTypes)
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.serviceSelection = { [weak self] in
            guard let self, !self.session.blocksInteraction else { return [] }
            return self.commandEntries(nil).map(\.url)
        }
        table.renameCandidate = { [weak self] point in self?.renameCandidate(at: point) }
        table.action = #selector(completedTableClick)
        table.target = self; table.doubleAction = #selector(openSelected)
        table.setAccessibilityLabel(L10n.text("table.accessibility"))
        table.setAccessibilityIdentifier("explorer.files")
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        ExplorerStyle.configureMenu(menu)
    }

    @objc func showFileSearch(_ sender: Any?) { presentSearch(saved: nil) }

    private func presentSearch(saved: ExplorerSavedSearch?) {
        searchWindow?.close()
        let base = session.history.current.url
        let next = FileSearchController(folder: base.isFileURL ? base : RealHome.url,
                                        saved: saved, onReveal: { [weak self] url in
            self?.navigate(.visit(url.explorerParent), revealing: url)
        }, onSave: { [weak self] search in
            try self?.tree.saveSearch(search)
        })
        searchWindow = next
        next.showWindow(nil)
    }

    @objc private func editFinderTags(_ sender: Any?) {
        guard let window else { return }
        SearchTagEditor.present(urls: commandEntries(sender).map(\.url), owner: window)
    }

    /// Folders that may be kept as favorites and recent folders: real folders of this Mac (an open
    /// protected folder and what is inside it among them), but not a package nor the Trash.
    func canKeepAsShortcut(_ url: URL) -> Bool {
        // A cloud folder, while its connection exists, can be a favorite.
        if let location = RemoteLocation.parse(url) { return CloudAccounts.shared.connections.contains { $0.id == location.connectionID } }
        guard url.isFileURL, !FolderShortcuts.isExcludedPlace(url) else { return false }
        return FolderShortcuts.folderExists(url)
    }

    /// The favorites or the recent folders, when one of the two groups is open in the list.
    /// Safe without a tab: the list can still draw rows while the last tab closes.
    private var shortcutGroup: FolderShortcutGroup? {
        (workspace.activeTab?.session.history.current.url).flatMap(FolderShortcutGroup.init(url:))
    }

    /// Whether the place open in the list is a folder that can hold items: false for the groups
    /// of the tree opened as a list (the favorites, the recent folders, the cloud connections).
    private var locationHoldsItems: Bool {
        guard let url = workspace.activeTab?.session.history.current.url else { return false }
        return url.explorerLocalItem != nil || RemoteLocation.parse(url) != nil
    }

    /// Whether the favorites or the recent folders open in the list hold, among `entries`, one of
    /// the places at the top of the tree: as in the tree's groups, it can be copied and looked at,
    /// but not cut, renamed, deleted or compressed from there.
    private func listHoldsPlace(_ entries: [FileEntry]) -> Bool {
        shortcutGroup != nil && entries.contains { tree.isPlace($0.url) }
    }

    /// A favorite or recent folder the sandbox refuses (App Store build) shows its lock before it
    /// is ever opened, as the tree's groups did; opening it explains and offers to grant access.
    private func showLockIfRefused(_ cell: FileNameCell, _ entry: FileEntry) {
        guard shortcutGroup != nil, FolderPresence.shared.isRefused(entry.url) else { return }
        let side = cell.iconHeight.constant
        let lock = ExplorerStyle.symbol("lock.fill", description: entry.name)
        cell.icon.image = lock?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: side * 0.8, weight: .regular)) ?? lock
        cell.icon.contentTintColor = .secondaryLabelColor
    }

    /// A favorite whose folder is gone, listed among the favorites: faded.
    private func isMissingFavorite(_ entry: FileEntry) -> Bool {
        shortcutGroup == .favorites && !FolderPresence.shared.exists(entry.url)
    }

    /// The favorites or the recent folders changed, or a folder of theirs came or went: every tab
    /// that shows one of the two groups reads it again, keeping its selection.
    @objc private func shortcutGroupsChanged(_ notification: Notification) {
        if notification.name == FolderShortcuts.didChange, notification.object as AnyObject? !== ExplorerStyle.folderShortcuts { return }
        for tab in workspace.tabs where !tab.pendingInitialLoad && FolderShortcutGroup(url: tab.session.history.current.url) != nil {
            tab.session.refreshKeepingView()
        }
    }

    /// Adds the folder open in the list to the favorites, or takes it out.
    @objc func toggleCurrentFolderFavorite(_ sender: Any?) {
        let url = session.history.current.url
        let shortcuts = ExplorerStyle.folderShortcuts
        if shortcuts.isFavorite(url) { shortcuts.removeFavorite(url) }
        else if canKeepAsShortcut(url) { shortcuts.addFavorite(url) }
    }

    @objc private func toggleFavoriteEntry(_ sender: Any?) {
        guard let url = commandEntries(sender).first?.url else { return }
        let shortcuts = ExplorerStyle.folderShortcuts
        if shortcuts.isFavorite(url) { shortcuts.removeFavorite(url) }
        else if canKeepAsShortcut(url) { shortcuts.addFavorite(url) }
    }

    func navigate(_ action: NavigationAction, revealing file: URL? = nil) {
        navigate(action, revealingAll: file.map { [$0.explorerIdentity] })
    }

    /// Navigates and selects `identities` (cleared filter, so they show), or keeps the remembered
    /// selection when nil.
    func navigate(_ action: NavigationAction, revealingAll identities: Set<String>?) {
        // A ZIP opens as a folder, wherever the visit comes from (the list, the tree, the address).
        if case .visit(let url) = action, let inside = ArchiveLocation.resolve(url) {
            visit(.visit(inside), revealingAll: identities)
            return
        }
        if case .visit(let url) = action, entersSecureFolder(url, revealingAll: identities) { return }
        visit(action, revealingAll: identities)
    }

    /// Opens a protected folder in the tab it was asked from: locked, its password is asked on a
    /// sheet of this window first; open, it is entered at once. `rest` goes on inside it.
    func enterSecureFolder(_ vault: URL, continuing rest: String = "", revealingAll identities: Set<String>? = nil) {
        let asked = workspace.activeID
        secureFolders?.open(vault, in: window, then: { [weak self] folder in
            guard let self else { return }
            let target = rest.isEmpty ? folder : URL(fileURLWithPath: folder.path + rest, isDirectory: true)
            if asked == self.workspace.activeID { self.visit(.visit(target), revealingAll: identities) }
            else { self.workspace.tabs.first { $0.id == asked }?.session.navigate(.visit(target), selecting: identities) }
        }, otherwise: { [weak self] in
            // Not opened (the password was cancelled): a click on its row of the tree had moved
            // the selection there, and the tree goes back to the folder the list still shows.
            guard let self, self.workspace.activeTab != nil else { return }
            self.syncTreeToOpenFolder()
        })
    }

    /// Whether the address is a protected folder's package, or leads into a locked protected
    /// folder: the visit then goes through `enterSecureFolder` and on to where it led.
    private func entersSecureFolder(_ url: URL, revealingAll identities: Set<String>?) -> Bool {
        guard url.isFileURL else { return false }
        if let (vault, rest) = SecureFolderService.vault(inPath: url) {
            enterSecureFolder(vault, continuing: rest, revealingAll: identities)
            return true
        }
        guard let (vault, rest) = secureFolders?.lockedPlace(url) else { return false }
        let folder = vault.deletingPathExtension()
        // Another item may have the folder's name while it is locked: then the address is that item's.
        Task { [weak self] in
            let taken = await Task.detached(priority: .userInitiated) {
                var info = stat()
                return lstat(folder.path, &info) == 0
            }.value
            guard let self else { return }
            if taken { self.visit(.visit(url), revealingAll: identities) }
            else { self.enterSecureFolder(vault, continuing: rest, revealingAll: identities) }
        }
        return true
    }

    private func visit(_ action: NavigationAction, revealingAll identities: Set<String>?) {
        endInlineRename()
        // Prevent accidental actions on stale rows while a new destination is pending.
        if !session.blocksInteraction { rememberView() }
        workspace.activeTab?.prepareForUserNavigation()
        if let id = workspace.activeID { restorationFallbackTabs.remove(id); systemVolumes.clearNotice(for: id) }
        var action = action
        #if APP_STORE
        if let id = workspace.activeID, let denied = deniedFolders.removeValue(forKey: id) {
            // The refused folder is what the window shows, though the history stays on the folder
            // it came from: Back returns there, Up goes to the refused folder's parent and
            // Refresh tries the refused folder again.
            switch action {
            case .back: action = .reload
            case .up: action = .visit(denied.deletingLastPathComponent())
            case .reload: action = .visit(denied)
            default: break
            }
        }
        #endif
        if identities != nil {
            workspace.activeTab?.filterQuery = ""
            filter.stringValue = ""
        }
        session.navigate(action, selecting: identities)
    }

    /// A folder (or items of a folder) handed over from outside the app: the tab that already
    /// shows the folder, or a new one. Hidden items asked for show in their tab.
    func openExternal(_ target: ExternalOpen.Target) {
        let selection = target.selection.isEmpty ? nil : target.selectedIdentities
        let needsHidden = target.needsHidden
        if let tab = workspace.tab(showing: target.folder), !needsHidden || tab.session.showHidden {
            if tab.id != workspace.activeID { selectTab(id: tab.id) }
            if let selection { navigate(.reload, revealingAll: selection) }
            return
        }
        if !session.blocksInteraction { rememberView() }
        let preferences = ExplorerStyle.browserPreferences
        workspace.addTab(at: target.folder, sortKey: preferences.sortKey, sortAscending: preferences.sortAscending,
                         showHidden: preferences.showHidden || needsHidden, initialSelection: selection)
        window?.makeFirstResponder(fileListView)
    }


    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard !session.blocksInteraction, let entry = entry(atRow: row),
              CloudAccounts.shared.allows([entry.url], .download) else { return nil }
        return FileClipboard.pasteboardWriter(for: entry.url, name: entry.name, directory: entry.isDirectory, promises: RemoteDragPromises.shared)
    }
    /// `item` is the index in `visibleEntries` under the pointer, nil over no item.
    private func dropDestination(item: Int?, operation: NSTableView.DropOperation) -> URL? {
        if operation == .on, let item, visibleEntries[item].isLockedSecureFolder { return nil }
        if operation == .on, let item, let folder = visibleEntries[item].browsingURL { return folder }
        return session.history.current.url
    }
    /// What a drop on the favorites open in the list does, as on the group in the tree: folders new
    /// to the group are added, favorites dragged among the rows are put in order (only while the
    /// list is in the group's own order; sorted by a column, there is no place to put them). Nil
    /// for a drop that is not about the group: something new dropped on a folder's row goes into it.
    private enum FavoritesDrop { case place([URL], at: Int), refuse }
    private func favoritesDrop(_ info: any NSDraggingInfo, item: Int?, onFolder: Bool) -> FavoritesDrop? {
        guard shortcutGroup == .favorites else { return nil }
        let shortcuts = ExplorerStyle.folderShortcuts
        let dragged = FileDrop.readURLs(from: info)
        let folders = dragged.filter { $0.isFileURL && (shortcuts.isFavorite($0) || canKeepAsShortcut($0)) }
        let reorder = !folders.isEmpty && folders.allSatisfy(shortcuts.isFavorite)
        if onFolder && !reorder { return nil }
        guard !folders.isEmpty, folders.count == dragged.count else { return .refuse }
        let favorites = shortcuts.favorites
        guard table.sortDescriptors.isEmpty else { return reorder ? .refuse : .place(folders, at: favorites.count) }
        // The list may be filtered: the drop goes before the favorite of the row, wherever it is.
        let index = item.map { item in favorites.firstIndex { $0.explorerIdentity == visibleEntries[item].url.explorerIdentity } ?? favorites.count }
            ?? favorites.count
        return .place(folders, at: index)
    }

    private func favoritesDropOperation(_ info: any NSDraggingInfo) -> NSDragOperation {
        let allowed = FileDrop.allowedOperations(for: info)
        let reorder = FileDrop.readURLs(from: info).allSatisfy(ExplorerStyle.folderShortcuts.isFavorite)
        // Reordering moves; anything new is added (a copy of the shortcut, never of the folder).
        if reorder, allowed.contains(.move) { return .move }
        return allowed.contains(.copy) ? .copy : allowed.contains(.move) ? .move : []
    }

    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
        let result = tableDropOperation(tableView, info: info, row: row, operation: operation)
        let item = entryIndex(forRow: row)
        let folder = operation == .on ? item.map { visibleEntries[$0] }.flatMap { $0.browsingURL == nil ? nil : $0 } : nil
        springHover(folder != nil && !result.isEmpty && favoritesDrop(info, item: item, onFolder: true) == nil ? folder : nil)
        return result
    }
    private func tableDropOperation(_ tableView: NSTableView, info: any NSDraggingInfo, row: Int,
                                    operation: NSTableView.DropOperation) -> NSDragOperation {
        guard !session.blocksInteraction else { return [] }
        let item = entryIndex(forRow: row)
        let onFolder = operation == .on && item.map { visibleEntries[$0].browsingURL != nil } == true
        switch favoritesDrop(info, item: item, onFolder: onFolder) {
        case .refuse?: return []
        case .place?:
            if table.sortDescriptors.isEmpty {
                // Over a row, the drop goes above or below it, by the half the pointer is on.
                var target = row
                if operation == .on, item != nil,
                   tableView.convert(info.draggingLocation, from: nil).y > tableView.rect(ofRow: row).midY { target = row + 1 }
                tableView.setDropRow(min(max(target, 0), listRows.count), dropOperation: .above)
            }
            else { tableView.setDropRow(-1, dropOperation: .on) }
            return favoritesDropOperation(info)
        case nil: break
        }
        // Nothing goes into the groups of the tree themselves, only into their folders.
        if !locationHoldsItems && !onFolder { return [] }
        guard let destination = dropDestination(item: item, operation: operation) else { return [] }
        if !onFolder {
            tableView.setDropRow(-1, dropOperation: .on)
        }
        return FileDrop.operation(for: FileDrop.readURLs(from: info), to: destination,
                                  allowed: FileDrop.transferOperations(for: info))
    }
    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
                   dropOperation operation: NSTableView.DropOperation) -> Bool {
        springDropped = true
        guard !session.blocksInteraction else { return false }
        let item = entryIndex(forRow: row)
        let onFolder = operation == .on && item.map { visibleEntries[$0].browsingURL != nil } == true
        switch favoritesDrop(info, item: item, onFolder: onFolder) {
        case .refuse?: return false
        case .place(let folders, let index)?: return ExplorerStyle.folderShortcuts.placeFavorites(folders, at: index)
        case nil: break
        }
        if !locationHoldsItems && !onFolder { return false }
        let urls = FileDrop.readURLs(from: info)
        guard let destination = dropDestination(item: item, operation: operation) else { return false }
        let action = FileDrop.operation(for: urls, to: destination, allowed: FileDrop.transferOperations(for: info))
        guard action == .copy || action == .move else { return false }
        FileCommands.shared.claim(self)
        return FileCommands.shared.transfer(urls, to: destination, move: action == .move)
    }

    private func rememberView() {
        guard let tab = workspace.activeTab else { return }
        tab.filterQuery = filter.stringValue
        session.remember(selection: selectedPaths(), scrollOffset: listOffset)
    }

    private func selectedPaths() -> Set<String> {
        Set(selectedListEntries.map(\.id))
    }

    private func renderSession() {
        guard let tab = workspace.activeTab else { return }
        lastLocation = tab.session.history.current.url
        let changedTab = renderedTabID != tab.id
        if changedTab || tab.session.blocksInteraction { endInlineRename() }
        if tab.session.blocksInteraction { gitState.stop() }
        else { gitState.beginNavigation(to: tab.session.history.current.url) }
        renderedTabID = tab.id
        rendering = true
        filter.stringValue = tab.filterQuery
        // The favorites and the recent folders keep the group's own order until a column sorts them.
        if FolderShortcutGroup(url: tab.session.history.current.url) == nil {
            table.sortDescriptors = [NSSortDescriptor(key: tab.sortKey.rawValue, ascending: tab.sortAscending)]
        } else {
            table.sortDescriptors = tab.groupSortKey.map { [NSSortDescriptor(key: $0.rawValue, ascending: tab.groupSortAscending)] } ?? []
        }
        rendering = false
        backButton.isEnabled = !session.history.back.isEmpty
        forwardButton.isEnabled = !session.history.forward.isEmpty
        upButton.isEnabled = !session.history.current.url.explorerIsRoot
        table.isEnabled = !session.blocksInteraction
        grid.isSelectable = !session.blocksInteraction
        gridScroll.alphaValue = session.blocksInteraction ? 0.5 : 1
        let restoredFallback = tab.restorationUnavailableURL != nil || restorationFallbackTabs.contains(tab.id)
        errorLabel.stringValue = L10n.directoryError(session.failure) ?? systemVolumes.notice(for: tab.id) ?? (restoredFallback ? L10n.text("options.restore_unavailable") : "")
        errorLabel.toolTip = errorLabel.stringValue
        errorLabel.isHidden = errorLabel.stringValue.isEmpty
        // A server that could not be read may answer a moment later.
        retryButton.isHidden = session.isLoading || session.failure.map { $0.presentable == nil && $0.cloudReason == nil } ?? true
        updateNetworkHint()
        #if APP_STORE
        let deniedBefore = deniedFolders[tab.id]
        if !session.isLoading {
            if let failure = session.failure, failure.reason == .permission, failure.path.hasPrefix("/") {
                deniedFolders[tab.id] = URL(fileURLWithPath: failure.path, isDirectory: true)
            } else if session.failure == nil, deniedFolders[tab.id]?.explorerIdentity == session.history.current.url.explorerIdentity {
                deniedFolders[tab.id] = nil
            }
        }
        if let denied = deniedFolders[tab.id] { noAccess.show(denied) } else { noAccess.isHidden = true }
        // The tabs were drawn before the refusal was known: the active one takes the refused name.
        if deniedFolders[tab.id] != deniedBefore { renderTabs() }
        backButton.isEnabled = !session.history.back.isEmpty || deniedFolders[tab.id] != nil
        upButton.isEnabled = !(deniedFolders[tab.id] ?? session.history.current.url).explorerIsRoot
        #endif
        tree.setShowHidden(session.showHidden)
        let url = session.history.current.url
        // A refused folder (App Store build) is what the address, the title, the trail and the tree
        // show, as in Windows; the list below stays empty.
        let shown = deniedFolder ?? url
        if changedTab || renderedPath != shown.explorerIdentity { addressSuggestions.dismiss() }
        let editingAddress = (window?.firstResponder as? NSTextView)?.delegate as? NSTextField === address
        if changedTab || renderedPath != shown.explorerIdentity || !editingAddress { address.stringValue = CloudAccounts.shared.address(for: shown) }
        renderedPath = shown.explorerIdentity
        window?.title = L10n.format("window.title", shown.isFileURL ? (shown.path == "/" ? L10n.text("tree.computer") : SyncedFolders.title(for: shown) ?? shown.lastPathComponent) : CloudAccounts.shared.title(for: shown))
        // No represented URL: with one, AppKit fetches the folder's icon for the title bar on the
        // main thread, and for that the system counts the folder's items. In a huge iCloud folder
        // that held the window back for seconds at every launch, and at times for good.
        rebuildBreadcrumbs(shown)
        if changedTab || !session.isLoading {
            applyViewMode(viewMode(for: url))
            rebuildRows(selection: session.history.current.selectedPaths, scroll: session.history.current.scrollOffset)
            tree.show(shown)
            beginPendingFolderRename()
        }
        filter.isEnabled = !session.blocksInteraction
        updatePreviewSelection()
        refreshQuickLook()
        if session.isLoading {
            progress.startAnimation(nil)
            if session.blocksInteraction {
                status.stringValue = L10n.text("status.loading")
                updateCommandBar()
                message.isHidden = true
            }
            return
        }
        progress.stopAnimation(nil)
        if session.failure == nil, lastRecordedVisit != url.explorerIdentity {
            lastRecordedVisit = url.explorerIdentity
            if canKeepAsShortcut(url) { ExplorerStyle.folderShortcuts.recordVisit(url) }
        }
        gitState.update(directory: url, entries: session.entries, force: forceGitRefresh)
        forceGitRefresh = false
    }

    private func renderGit() {
        gitSummary.stringValue = GitDecoration.summary(gitState.result)
        gitSummary.isHidden = gitSummary.stringValue.isEmpty
        let detail = GitDecoration.detail(gitState.result)
        gitSummary.toolTip = detail
        gitSummary.setAccessibilityLabel(detail)
        gitAccess.isHidden = requestGitAccess == nil || GitDecoration.folderToGrant(gitState.result) == nil
        gitAccess.toolTip = detail
        // Closing the last tab stops Git with no tab left: the rows have no session to read.
        let column = table.column(withIdentifier: NSUserInterfaceItemIdentifier("name"))
        if column >= 0, workspace.activeTab != nil {
            table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<table.numberOfRows), columnIndexes: IndexSet(integer: column))
        }
        if workspace.activeTab != nil { refreshVisibleGridItems() }
        tree.updateGit(snapshot: gitState.snapshot, roots: gitState.repositoryRootPaths)
    }

    private func rebuildRows(selection: Set<String>, scroll: Double? = nil) {
        // Read again as the rows show: a tag changed by another app only touches an attribute.
        tagFresh.removeAll()
        let query = filter.stringValue
        let nameFilter = NameFilter(query)
        // Under the "no access" panel the list holds nothing: no hidden row of the previous folder
        // can be selected, counted or acted on.
        let entries = deniedFolder != nil ? [] : session.entries.filter { nameFilter.matches($0.name) }
        let descriptor = table.sortDescriptors.first
        let localization = L10n.current
        visibleEntries = shortcutGroup != nil && descriptor == nil ? entries
            : EntryOrdering.sorted(entries, by: EntrySortKey(rawValue: descriptor?.key ?? "name") ?? .name,
                                   ascending: descriptor?.ascending ?? true, kindName: localization.fileKind)
        rebuildListRows()
        if !cloudDownloaded.isEmpty {
            // Kept only for items of this folder that the listing has not caught up with.
            let pending = Set(session.entries.lazy.filter { $0.iCloudAvailability != nil && $0.iCloudAvailability != .available }.map(\.url.path))
            cloudDownloaded.formIntersection(pending)
        }
        rendering = true
        table.tableColumn(withIdentifier: Self.cloudColumn)?.isHidden = !visibleEntries.contains { $0.iCloudAvailability != nil }
        table.reloadData()
        // Item indexes; the table selects their rows.
        let indexes = IndexSet(visibleEntries.indices.filter { selection.contains(visibleEntries[$0].id) })
        selectEntries(indexes)
        if viewMode != .details {
            grid.reloadData()
            syncGridSelection()
            if let scroll { restoreGridOffset(scroll, selection: indexes.first.flatMap { gridIndex(forEntry: $0) }) }
        } else if let scroll {
            table.layoutSubtreeIfNeeded()
            let top = -fileScroll.contentView.contentInsets.top
            let maximum = max(top, table.bounds.height - fileScroll.contentView.bounds.height)
            fileScroll.contentView.scroll(to: NSPoint(x: 0, y: min(maximum, max(top, scroll == 0 ? top : scroll))))
            fileScroll.reflectScrolledClipView(fileScroll.contentView)
            if scroll == 0, let first = indexes.first.flatMap({ row(forEntry: $0) }) { table.scrollRowToVisible(first) }
        }
        rendering = false
        positionRenameField()
        let location = session.history.current.url
        let cloudOverview = location.scheme == RemoteLocation.scheme && (location.host == nil || location.host == "")
        let emptyKey = cloudOverview ? "cloud.empty" : shortcutGroup.map { $0 == .favorites ? "favorites.empty" : "recents.empty" } ?? "empty.folder"
        message.stringValue = query.isEmpty ? L10n.text(emptyKey) : L10n.text("empty.filter")
        message.isHidden = !visibleEntries.isEmpty || session.errorMessage != nil
        updateStatus()
    }

    /// The trail shows every folder of the path. Only when they do not fit in the bar are the
    /// ones in the middle replaced by "…", as few of them as it takes.
    private func rebuildBreadcrumbs(_ url: URL) {
        for view in breadcrumbs.arrangedSubviews { breadcrumbs.removeArrangedSubview(view); view.removeFromSuperview() }
        var paths: [URL] = [], current = url
        while true {
            paths.insert(current, at: 0)
            if current.explorerIsRoot { break }
            current = current.explorerParent
        }
        func views(_ shown: [URL], elided: Bool) -> [NSView] {
            var result: [NSView] = []
            for (index, path) in shown.enumerated() {
                if index > 0 { result.append(ExplorerStyle.label(index == 1 && elided ? "› … ›" : "›", color: .tertiaryLabelColor)) }
                let title = path.isFileURL ? (path.path == "/" ? L10n.text("tree.computer") : SyncedFolders.title(for: path) ?? path.lastPathComponent) : CloudAccounts.shared.title(for: path)
                let button = BreadcrumbButton(title: title, target: self, action: #selector(breadcrumbClicked))
                button.destination = path; button.isBordered = false
                button.quiet = true
                button.setContentCompressionResistancePriority(path == url ? .defaultHigh : .defaultLow, for: .horizontal)
                button.font = ExplorerStyle.font(.bars, weight: path == url ? .semibold : .regular)
                button.lineBreakMode = .byTruncatingMiddle
                button.toolTip = CloudAccounts.shared.address(for: path)
                button.setAccessibilityLabel(L10n.format("breadcrumbs.go_to", CloudAccounts.shared.address(for: path)))
                result.append(button)
            }
            return result
        }
        func width(_ views: [NSView]) -> CGFloat {
            views.reduce(0) { $0 + $1.intrinsicContentSize.width } + CGFloat(max(0, views.count - 1)) * breadcrumbs.spacing
        }
        let room = address.bounds.width - 16
        var chosen = views(paths, elided: false)
        if room > 0, width(chosen) > room, paths.count > 2 {
            // Keep the first folder and as many of the last ones as fit.
            for tail in stride(from: paths.count - 2, through: 1, by: -1) {
                chosen = views([paths[0]] + Array(paths.suffix(tail)), elided: true)
                if width(chosen) <= room { break }
            }
        }
        trailWidth = address.bounds.width
        for view in chosen { breadcrumbs.addArrangedSubview(view) }
        let spacer = NSView(); spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        breadcrumbs.addArrangedSubview(spacer)
    }

    /// The width of the address bar the trail was last fitted to.
    private var trailWidth: CGFloat = 0
    private func refitTrail() {
        guard workspace.activeTab != nil, abs(address.bounds.width - trailWidth) > 1 else { return }
        rebuildBreadcrumbs(deniedFolder ?? session.history.current.url)
    }

    private func updateStatus() {
        renderStatusText()
        updateCommandBar()
        updatePreviewSelection()
    }

    /// Fills the strip with the titles of the application's menus (all but the first, which is
    /// the application's own). Called again whenever the menus are built anew.
    func rebuildMenuStrip() {
        for view in menuStrip.arrangedSubviews { menuStrip.removeArrangedSubview(view); view.removeFromSuperview() }
        // The application's own menu comes first, under the application's name: Options, updates,
        // hiding and quitting have no other place in the window.
        for (index, item) in (NSApp.mainMenu?.items ?? []).enumerated() {
            guard let menu = item.submenu, !item.isHidden else { continue }
            let button = MenuStripButton()
            button.title = index == 0 ? "My Explorer" : item.title
            button.font = ExplorerStyle.font(.menus)
            button.stripMenu = menu
            button.setAccessibilityLabel(item.title)
            menuStrip.addArrangedSubview(button)
        }
    }

    /// The menu of the "More" button of the command bar.
    var moreMenu: NSMenu { moreButton.dropMenu }

    private var toolbarMenus: [NSMenu] { [newButton.dropMenu, sortButton.dropMenu, viewButton.dropMenu, moreButton.dropMenu] }

    /// Whether a command came from the command bar: it acts on the selection of the list even
    /// though the list may not have the keyboard at that moment.
    private func fromToolbar(_ sender: Any?) -> Bool {
        if let item = sender as? NSMenuItem, let menu = item.menu { return toolbarMenus.contains { $0 === menu } }
        return (sender as? NSView)?.isDescendant(of: commandBar) == true
    }

    /// The commands of the bar that need a selection are dimmed without one, not hidden: nothing
    /// in the bar changes place.
    private func updateCommandBar() {
        let blocked = session.blocksInteraction
        let fromTree = treeIsActivePane && tree.selectedFolder != nil
        let entries = blocked ? [] : fromTree ? treeEntries() : selectedTableEntries()
        let place = fromTree ? tree.selectedFolder?.isPlace == true : listHoldsPlace(entries)
        // What the place allows (an SFTP server only browses, for now).
        let accounts = CloudAccounts.shared, urls = entries.map(\.url)
        let here = fromTree ? (tree.selectedFolder?.entry.url ?? session.history.current.url) : session.history.current.url
        for (button, needs) in selectionButtons {
            switch needs {
            case .any: button.isEnabled = !entries.isEmpty && accounts.allows(urls, .download)
            case .changeable: button.isEnabled = !entries.isEmpty && !place &&
                accounts.allows(urls, button.accessibilityIdentifier() == "explorer.command.delete" ? .delete : [.download, .rename])
            case .oneLocal: button.isEnabled = entries.count == 1 && entries[0].url.isFileURL && !place
            case .shareable: button.isEnabled = !entries.isEmpty && FileSharingController.supports(entries.map(\.url))
            }
        }
        pasteButton.isEnabled = !blocked && (fromTree || locationHoldsItems) && accounts.allows([here], .upload)
        // New also opens tabs; its New Folder item asks the place itself.
        newButton.isEnabled = !blocked
        sortButton.isEnabled = !blocked
    }

    /// The trail of folders shows while the address is not being edited; the text of the field
    /// is still there underneath, unseen, for everything that reads it. Only the field says when
    /// editing starts and ends (`onEditing`), so the two never show together.
    private func showTrail(_ show: Bool) {
        breadcrumbs.isHidden = !show
        address.textColor = show ? .clear : .labelColor
    }

    @objc func renameInList(_ sender: Any?) {
        guard !session.blocksInteraction else { return }
        if fromTree(sender) { renameFile(sender); return }
        window?.makeFirstResponder(fileListView)
        renameSelectionInPlace()
    }

    private func renderStatusText() {
        renderVaultLock()
        var text = L10n.current.listingStatus(visible: visibleEntries.count, total: session.entries.count,
                                              filtered: !filter.stringValue.isEmpty, selected: selectedEntryIndexes.count)
        if cloudBatch.isRunning {
            let progress = cloudBatch.progress
            let number: (Int) -> String = { $0.formatted(.number.locale(L10n.current.locale)) }
            text += " · " + L10n.format("icloud.batch.status", number(progress.done), number(progress.total),
                                        L10n.current.bytes(progress.doneBytes), L10n.current.bytes(progress.totalBytes))
        } else if cloudBatchPreparing {
            text += " · " + L10n.text("icloud.batch.checking")
        }
        status.stringValue = text
    }

    // MARK: View modes

    /// The view that shows the files now: the table of details or the grid of the other modes.
    var fileListView: NSView { viewMode == .details ? table : grid }
    private var activeScroll: NSScrollView { viewMode == .details ? fileScroll : gridScroll }
    private var listScrollsSideways: Bool { viewMode == .list || viewMode == .gallery }
    /// How far the list is scrolled, along the direction it scrolls in.
    var listOffset: Double {
        let origin = activeScroll.contentView.bounds.origin
        return listScrollsSideways ? origin.x : origin.y
    }
    /// The row under the secondary click that opened the context menu, or -1.
    /// The item under the last secondary click, in the list or the grid, as its index in `visibleEntries`.
    private var clickedEntryIndex: Int? { viewMode == .details ? entryIndex(forRow: table.clickedRow) : gridEntryIndex(grid.clickedIndex) }

    /// The entries of the "View" menus that choose the mode and the order; with no target they
    /// go to the window in front.
    static func viewModeItems(target: AnyObject?) -> [NSMenuItem] {
        let keys: [FileViewMode: String] = [.details: "view.mode.details", .list: "view.mode.list", .smallIcons: "view.mode.small_icons",
                                            .largeIcons: "view.mode.large_icons", .gallery: "view.mode.gallery"]
        let items = FileViewMode.allCases.enumerated().map { index, mode in
            let item = NSMenuItem(title: L10n.text(keys[mode] ?? ""), action: #selector(changeViewMode(_:)), keyEquivalent: "")
            item.tag = index
            item.target = target
            item.identifier = NSUserInterfaceItemIdentifier("view.mode." + mode.rawValue)
            return item
        }
        return items
    }

    /// The order of the list: by which column, and in which direction.
    static func sortItems(target: AnyObject?) -> [NSMenuItem] {
        var items = BrowserViewPreferences.defaultColumnOrder.map { key in
            let item = NSMenuItem(title: L10n.text("column." + key), action: #selector(sortByColumn(_:)), keyEquivalent: "")
            item.representedObject = key
            item.target = target
            return item
        }
        let groupOrder = NSMenuItem(title: L10n.text("view.sort.group_order"), action: #selector(sortInGroupOrder(_:)), keyEquivalent: "")
        groupOrder.target = target
        items.append(groupOrder)
        items.append(.separator())
        for (tag, key) in [(1, "view.sort.ascending"), (0, "view.sort.descending")] {
            let item = NSMenuItem(title: L10n.text(key), action: #selector(sortInDirection(_:)), keyEquivalent: "")
            item.tag = tag
            item.target = target
            items.append(item)
        }
        return items
    }

    @objc func changeViewMode(_ sender: NSMenuItem) {
        guard FileViewMode.allCases.indices.contains(sender.tag) else { return }
        setViewMode(FileViewMode.allCases[sender.tag])
    }

    /// The grids have no column headers: the order is chosen in the "View" menu.
    @objc func sortByColumn(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String, !session.blocksInteraction else { return }
        table.sortDescriptors = [NSSortDescriptor(key: key, ascending: table.sortDescriptors.first?.ascending ?? true)]
    }

    @objc func sortInDirection(_ sender: NSMenuItem) {
        guard !session.blocksInteraction else { return }
        table.sortDescriptors = [NSSortDescriptor(key: table.sortDescriptors.first?.key ?? "name", ascending: sender.tag == 1)]
    }

    /// The favorites or the recent folders back in the group's own order, after a column sorted them.
    @objc func sortInGroupOrder(_ sender: Any?) {
        guard !session.blocksInteraction, shortcutGroup != nil else { return }
        table.sortDescriptors = []
    }

    private func viewMode(for url: URL) -> FileViewMode {
        ExplorerStyle.folderViewModes.mode(for: url.explorerIdentity)
    }

    /// Chooses how the open folder is shown and remembers it for that folder.
    func setViewMode(_ mode: FileViewMode) {
        ExplorerStyle.folderViewModes.set(mode, for: session.history.current.url.explorerIdentity)
        applyViewMode(mode)
        // The selection stays in sight in the new mode, whichever way the change was applied.
        if let first = selectedEntryIndexes.first {
            reveal(first)
            if mode != .details, let place = gridIndex(forEntry: first) { grid.revealAfterLayout(place) }
        }
    }

    private func applyViewMode(_ mode: FileViewMode) {
        guard mode != viewMode else { return }
        let renaming = inlineRename.map { window?.firstResponder === $0.field.currentEditor() } ?? false
        let focused = acceptsFileListCommands || renaming
        endInlineRename()
        if viewMode == .gallery { galleryStage.show(nil, name: "", local: false) }
        let selection = selectedPaths()
        viewMode = mode
        let gallery = mode == .gallery
        fileScroll.isHidden = mode != .details
        gridScroll.isHidden = mode == .details
        galleryStage.isHidden = !gallery
        if gallery { gridTop.isActive = false; gridHeight.isActive = true } else { gridHeight.isActive = false; gridTop.isActive = true }
        if mode != .details {
            grid.grid.metrics = FileGridMetrics.metrics(for: mode)
            gridScroll.hasHorizontalScroller = listScrollsSideways
            gridScroll.hasVerticalScroller = !listScrollsSideways
            gridScroll.superview?.layoutSubtreeIfNeeded()
        }
        // With the new mode's measures: List and the gallery show no groups, so the rows and the
        // grid's groups follow the mode.
        if folderGrouping != .none { rebuildRows(selection: selection, scroll: nil) }
        rendering = true
        grid.reloadData()
        rendering = false
        syncGridSelection()
        if focused { window?.makeFirstResponder(fileListView) }
    }

    /// Runs once the grid has laid its items out again after a change of mode or of contents;
    /// until then it cannot be scrolled past its previous size. Dropped if the list moved on.
    private func afterGridLayout(_ work: @escaping @MainActor (ExplorerWindowController) -> Void) {
        guard viewMode != .details else { return }
        let mode = viewMode, path = renderedPath, tab = renderedTabID
        DispatchQueue.main.async { [weak self] in
            guard let self, self.viewMode == mode, self.renderedPath == path, self.renderedTabID == tab else { return }
            work(self)
        }
    }

    private func configureGrid() {
        grid.dataSource = self; grid.delegate = self
        grid.menu = table.menu
        grid.registerForDraggedTypes(FileClipboard.dragTypes)
        grid.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        grid.setDraggingSourceOperationMask(.copy, forLocal: false)
        grid.serviceSelection = table.serviceSelection
        grid.openSelection = { [weak self] in self?.openSelected(nil) }
        grid.toggleQuickLook = { [weak self] in self?.toggleQuickLook(nil) }
        grid.goBack = { [weak self] in self?.goBack(nil) }
        grid.onToggleGroup = { [weak self] position in
            guard let self, self.listGroups.indices.contains(position) else { return }
            self.toggleGroup(self.listGroups[position].id)
        }
        grid.typeSelectName = { [weak self] index in
            guard let self, let item = self.gridEntryIndex(index) else { return nil }
            return self.visibleEntries[item].displayName(showExtensions: ExplorerStyle.preferences.showFileExtensions)
        }
        grid.renameCandidate = { [weak self] index, point in self?.gridEntryIndex(index).flatMap { self?.renameCandidate(at: point, item: $0) } }
        grid.onSelectionChange = { [weak self] in self?.gridSelectionChanged() }
        grid.setAccessibilityLabel(L10n.text("table.accessibility"))
        grid.setAccessibilityIdentifier("explorer.files.grid")
        gridScroll.documentView = grid
        gridScroll.autohidesScrollers = true
        gridScroll.drawsBackground = true
        gridScroll.backgroundColor = .controlBackgroundColor
        gridScroll.isHidden = true
        galleryStage.isHidden = true
        grid.watchViewport(of: gridScroll)
    }

    /// The user changed the selection in the grid: the table, which every command reads, follows.
    private func gridSelectionChanged() {
        guard viewMode != .details, !rendering else { return }
        let items = IndexSet(grid.selectedIndexes.compactMap { gridEntryIndex($0) })
        if items != selectedEntryIndexes { selectEntries(items) }
    }

    /// The selection changed in the table, by a command or by the grid itself: the grid shows it.
    private func syncGridSelection() {
        guard viewMode != .details else { return }
        // Grid indexes are item indexes while the grid has no groups.
        grid.setSelection(IndexSet(selectedEntryIndexes.compactMap { gridIndex(forEntry: $0) }))
        updateGalleryStage()
    }

    private func isOnThisMac(_ entry: FileEntry) -> Bool {
        entry.iCloudAvailability == nil || entry.iCloudAvailability == .available || cloudDownloaded.contains(entry.url.path)
    }

    private func updateGalleryStage() {
        guard viewMode == .gallery else { return }
        guard !session.blocksInteraction, let item = selectedEntryIndex else { galleryStage.show(nil, name: "", local: false); return }
        let entry = visibleEntries[item]
        galleryStage.show(entry, name: entry.displayName(showExtensions: ExplorerStyle.preferences.showFileExtensions), local: isOnThisMac(entry))
    }

    /// Brings an item (its index in `visibleEntries`) into sight.
    private func reveal(_ item: Int) {
        if viewMode == .details { if let row = row(forEntry: item) { table.scrollRowToVisible(row) } }
        else if let place = gridIndex(forEntry: item) { grid.reveal(place) }
    }

    private func restoreGridOffset(_ offset: Double, selection first: Int?, settled: Bool = false) {
        grid.settle()
        let clip = gridScroll.contentView
        let content = grid.currentGeometry.contentSize
        let limit = listScrollsSideways ? content.width - clip.bounds.width : content.height - clip.bounds.height
        let value = min(max(0, limit), max(0, offset))
        clip.scroll(to: listScrollsSideways ? NSPoint(x: value, y: 0) : NSPoint(x: 0, y: value))
        gridScroll.reflectScrolledClipView(clip)
        if offset == 0, let first { grid.reveal(first) }
        if !settled, offset != 0, abs(listOffset - value) > 1 {
            afterGridLayout { $0.restoreGridOffset(offset, selection: first, settled: true) }
        }
    }

    private func configureGridItem(_ item: FileGridItem, for entry: FileEntry) {
        let metrics = grid.grid.metrics, cell = item.cell
        item.represent(entry)
        cell.arrange(metrics.arrangement)
        cell.label.isHidden = inlineRename?.entry.id == entry.id
        cell.label.stringValue = entry.displayName(showExtensions: ExplorerStyle.preferences.showFileExtensions)
        cell.label.font = ExplorerStyle.font(.files)
        cell.alphaValue = isMissingFavorite(entry) ? 0.45 : 1
        FileTypeIcon.configure(cell, for: entry, side: metrics.icon)
        cell.icon.alphaValue = FileCommands.shared.isMarkedCut(entry.id) ? Self.cutIconAlpha : 1
        showLockIfRefused(cell, entry)
        GitDecoration.apply(to: cell, url: entry.url, directory: entry.canNavigate,
            snapshot: gitState.snapshot, roots: gitState.repositoryRootPaths, baseTooltip: CloudAccounts.shared.address(for: entry.url))
        showTags(cell, entry)
        let cloud = cloudState(of: entry)
        item.showCloud(state: cloud.state, downloading: cloud.download != nil, description: cloud.state.map { L10n.text("icloud." + $0.rawValue) })
        if metrics.thumbnails, isOnThisMac(entry), !entry.isLockedSecureFolder, let kind = MediaKind.detect(entry), kind != .audio {
            item.showThumbnail(of: entry, kind: kind, side: metrics.icon)
        }
    }

    /// Draws again what is on screen in the grid, where it stands: Git marks, focus, names.
    /// Only the marks: the pictures already on screen are left alone, not read again.
    /// How a cut item's icon shows until it is pasted: paler, as in Windows.
    static let cutIconAlpha: CGFloat = 0.5

    /// Back from another app, which may have copied something: a cut no longer on the clipboard un-fades.
    /// It may also have saved a file opened from a ZIP.
    @objc private func applicationBecameActive(_ notification: Notification) {
        FileCommands.shared.clipboardMayHaveChanged()
        FileCommands.shared.openedCopiesMayHaveChanged()
    }

    @objc private func cutChanged(_ notification: Notification) {
        let column = table.column(withIdentifier: NSUserInterfaceItemIdentifier("name"))
        let rows = table.rows(in: table.visibleRect)
        if column >= 0, rows.length > 0 {
            for row in rows.location..<(rows.location + rows.length) {
                guard let entry = entry(atRow: row) else { continue }
                (table.view(atColumn: column, row: row, makeIfNecessary: false) as? FileNameCell)?.icon.alphaValue =
                    FileCommands.shared.isMarkedCut(entry.id) ? Self.cutIconAlpha : 1
            }
        }
        for case let item as FileGridItem in grid.visibleItems() {
            guard let index = gridEntryIndex(grid.indexPath(for: item)?.item) else { continue }
            item.cell.icon.alphaValue = FileCommands.shared.isMarkedCut(visibleEntries[index].id) ? Self.cutIconAlpha : 1
        }
    }

    // MARK: Finder tags

    /// The dots of what was read, and a reading of the row when it is not fresh.
    private func showTags(_ cell: FileNameCell, _ entry: FileEntry) {
        guard entry.url.isFileURL, !entry.isLockedSecureFolder, !session.blocksInteraction else { cell.tagDots.show([]); return }
        cell.tagDots.show(tagCache[entry.id] ?? [])
        if !tagFresh.contains(entry.id) { requestTags(entry) }
    }

    private func requestTags(_ entry: FileEntry) {
        tagPending[entry.id] = entry.url
        guard tagLoad == nil else { return }
        // One reading for the rows configured together (a scroll, a listing).
        tagLoad = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            let batch = self.tagPending
            self.tagPending.removeAll()
            let started = ContinuousClock.now
            let read = await Task.detached(priority: .utility) { () -> [String: [FinderTag]] in
                var found: [String: [FinderTag]] = [:]
                for (id, url) in batch { found[id] = (try? FinderTags.readDetailed(url)) ?? [] }
                return found
            }.value
            self.lastTagBatch = (batch.count, ContinuousClock.now - started)
            self.tagLoad = nil
            // The last tab may have closed while the tags were read: no session to apply them to.
            guard self.workspace.activeTab != nil else { return }
            self.applyTags(read)
            // Rows shown while this batch was read.
            if let next = self.tagPending.first {
                self.tagPending.removeValue(forKey: next.key)
                if let entry = self.visibleEntries.first(where: { $0.id == next.key }) { self.requestTags(entry) }
            }
        }
    }

    private func applyTags(_ read: [String: [FinderTag]]) {
        var changed = Set<String>()
        for (id, tags) in read {
            tagFresh.insert(id); tagRead.insert(id)
            if tagCache[id] != tags { changed.insert(id); tagCache[id] = tags.isEmpty ? nil : tags }
        }
        FinderTagStyle.record(read.values.flatMap { $0 })
        guard !changed.isEmpty else { return }
        // A changed tag moves its item to another group.
        if shownGrouping == .tags, groupTagLoad == nil {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.shownGrouping == .tags else { return }
                self.rebuildRows(selection: self.selectedPaths(), scroll: self.listOffset)
            }
        }
        if tagCache.count > 20_000 { tagCache = tagCache.filter { tagFresh.contains($0.key) } }
        let items = IndexSet(visibleEntries.indices.filter { changed.contains(visibleEntries[$0].id) })
        let rows = self.rows(forEntries: items)
        let column = table.column(withIdentifier: NSUserInterfaceItemIdentifier("name"))
        if viewMode == .details, column >= 0, !rows.isEmpty {
            table.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: column))
        } else if viewMode != .details {
            for case let item as FileGridItem in grid.visibleItems() {
                guard let index = gridEntryIndex(grid.indexPath(for: item)?.item), items.contains(index) else { continue }
                showTags(item.cell, visibleEntries[index])
            }
        }
    }

    /// After tags were changed in this app: those items are read again at once.
    @objc private func tagsChanged(_ note: Notification) {
        guard let urls = note.userInfo?["urls"] as? [URL] else { return }
        let ids = Set(urls.map(\.explorerIdentity))
        tagFresh.subtract(ids)
        for entry in visibleEntries where ids.contains(entry.id) { requestTags(entry) }
    }

    /// Smoke test only: the tags the list holds for an item.
    func tagsShown(for id: String) -> [FinderTag] { tagCache[id] ?? [] }
    var tagReadingPending: Bool { tagLoad != nil || !tagPending.isEmpty }

    private func refreshVisibleGridItems() {
        guard viewMode != .details else { return }
        for case let item as FileGridItem in grid.visibleItems() {
            guard let index = gridEntryIndex(grid.indexPath(for: item)?.item) else { continue }
            let entry = visibleEntries[index]
            guard item.entryID == entry.id else { configureGridItem(item, for: entry); continue }
            GitDecoration.apply(to: item.cell, url: entry.url, directory: entry.canNavigate,
                snapshot: gitState.snapshot, roots: gitState.repositoryRootPaths, baseTooltip: CloudAccounts.shared.address(for: entry.url))
        }
    }

    func numberOfSections(in collectionView: NSCollectionView) -> Int { 1 }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        viewMode == .details ? 0 : gridItems.count
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: FileGridItem.identifier, for: indexPath)
        if let item = item as? FileGridItem, let index = gridEntryIndex(indexPath.item) {
            configureGridItem(item, for: visibleEntries[index])
        }
        return item
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) { gridSelectionChanged() }
    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { gridSelectionChanged() }

    func collectionView(_ collectionView: NSCollectionView, canDragItemsAt indexPaths: Set<IndexPath>, with event: NSEvent) -> Bool {
        !session.blocksInteraction
    }

    func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> (any NSPasteboardWriting)? {
        guard !session.blocksInteraction, let item = gridEntryIndex(indexPath.item),
              CloudAccounts.shared.allows([visibleEntries[item].url], .download) else { return nil }
        let entry = visibleEntries[item]
        return FileClipboard.pasteboardWriter(for: entry.url, name: entry.name, directory: entry.isDirectory, promises: RemoteDragPromises.shared)
    }

    /// Where something dropped on the grid goes: into the folder under the pointer, else into
    /// the open folder. Nil over a locked protected folder, which takes nothing.
    private func gridDrop(_ info: any NSDraggingInfo) -> (destination: URL, folderRow: Int?)? {
        let index = gridIndex(under: info)
        let item = gridEntryIndex(index)
        let onFolder = item.map { visibleEntries[$0].browsingURL != nil } == true
        guard let destination = dropDestination(item: item, operation: .on) else { return nil }
        return (destination, onFolder ? index : nil)
    }
    /// The grid's index under a drag, nil over no item.
    private func gridIndex(under info: any NSDraggingInfo) -> Int? {
        grid.currentGeometry.index(at: grid.convert(info.draggingLocation, from: nil))
    }

    func collectionView(_ collectionView: NSCollectionView, validateDrop draggingInfo: any NSDraggingInfo,
                        proposedIndexPath proposedDropIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                        dropOperation proposedDropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        let result = gridDropOperation(draggingInfo, proposedIndexPath: proposedDropIndexPath, dropOperation: proposedDropOperation)
        let item = gridEntryIndex(gridIndex(under: draggingInfo))
        let folder = item.map { visibleEntries[$0] }.flatMap { $0.browsingURL == nil ? nil : $0 }
        springHover(folder != nil && !result.isEmpty && favoritesDrop(draggingInfo, item: item, onFolder: true) == nil ? folder : nil)
        return result
    }
    private func gridDropOperation(_ draggingInfo: any NSDraggingInfo,
                                   proposedIndexPath proposedDropIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                                   dropOperation proposedDropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        guard !session.blocksInteraction else { return [] }
        let hovered = gridIndex(under: draggingInfo)
        let item = gridEntryIndex(hovered)
        let onFolder = item.map { visibleEntries[$0].browsingURL != nil } == true
        switch favoritesDrop(draggingInfo, item: item, onFolder: onFolder) {
        case .refuse?: return []
        case .place?:
            let before = table.sortDescriptors.isEmpty && item != nil ? hovered ?? grid.currentGeometry.count : grid.currentGeometry.count
            proposedDropIndexPath.pointee = NSIndexPath(forItem: before, inSection: 0)
            proposedDropOperation.pointee = .before
            return favoritesDropOperation(draggingInfo)
        case nil: break
        }
        guard locationHoldsItems || onFolder, let drop = gridDrop(draggingInfo) else { return [] }
        if let row = drop.folderRow {
            proposedDropIndexPath.pointee = NSIndexPath(forItem: row, inSection: 0)
            proposedDropOperation.pointee = .on
        } else {
            proposedDropIndexPath.pointee = NSIndexPath(forItem: grid.currentGeometry.count, inSection: 0)
            proposedDropOperation.pointee = .before
        }
        return FileDrop.operation(for: FileDrop.readURLs(from: draggingInfo), to: drop.destination,
                                  allowed: FileDrop.transferOperations(for: draggingInfo))
    }

    func collectionView(_ collectionView: NSCollectionView, acceptDrop draggingInfo: any NSDraggingInfo, indexPath: IndexPath,
                        dropOperation: NSCollectionView.DropOperation) -> Bool {
        springDropped = true
        guard !session.blocksInteraction else { return false }
        let item = gridEntryIndex(gridIndex(under: draggingInfo))
        let onFolder = item.map { visibleEntries[$0].browsingURL != nil } == true
        switch favoritesDrop(draggingInfo, item: item, onFolder: onFolder) {
        case .refuse?: return false
        case .place(let folders, let index)?: return ExplorerStyle.folderShortcuts.placeFavorites(folders, at: index)
        case nil: break
        }
        guard locationHoldsItems || onFolder, let drop = gridDrop(draggingInfo) else { return false }
        let urls = FileDrop.readURLs(from: draggingInfo)
        let action = FileDrop.operation(for: urls, to: drop.destination, allowed: FileDrop.transferOperations(for: draggingInfo))
        guard action == .copy || action == .move else { return false }
        FileCommands.shared.claim(self)
        return FileCommands.shared.transfer(urls, to: drop.destination, move: action == .move)
    }

    // MARK: Network volumes

    /// On a network volume, by the system's table of mounts: asking the folder itself would wait
    /// for the very answer the hint is about.
    static func isOnNetworkVolume(_ url: URL) -> Bool {
        if let check = networkVolumeForSmoke { return check(url) }
        guard url.isFileURL else { return false }
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&mounts, MNT_NOWAIT)
        guard count > 0, let mounts else { return false }
        let path = url.standardizedFileURL.path
        var best: (length: Int, local: Bool)?
        for index in 0..<Int(count) {
            var entry = mounts[index]
            let point = withUnsafePointer(to: &entry.f_mntonname) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
            guard path == point || path.hasPrefix(point == "/" ? "/" : point + "/") else { continue }
            if point.count > (best?.length ?? -1) { best = (point.count, entry.f_flags & UInt32(MNT_LOCAL) != 0) }
        }
        return best.map { !$0.local } ?? false
    }

    /// Shows the hint once a folder on a network volume has been loading for a while, and keeps
    /// it with a timed-out failure there; hides it otherwise.
    private func updateNetworkHint() {
        // While a folder is read, the history still shows the one before.
        let url = session.loadingURL ?? (session.failure.map { URL(fileURLWithPath: $0.path) } ?? session.history.current.url)
        let key = (workspace.activeID?.uuidString ?? "") + "|" + url.path
        let timedOut = session.failure?.isTimeout == true
        guard (session.isLoading || timedOut), Self.isOnNetworkVolume(url) else {
            networkHintKey = nil
            networkHintBar.isHidden = true
            return
        }
        if timedOut { showNetworkHint(); return }
        guard networkHintKey != key else { return }
        networkHintKey = key
        networkHintBar.isHidden = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.networkHintDelay) { [weak self] in
            guard let self, self.networkHintKey == key, self.session.isLoading else { return }
            self.showNetworkHint()
        }
    }

    private func showNetworkHint() {
        networkHint.stringValue = L10n.text("network.volume_permission")
        networkHintButton.title = L10n.text("network.settings")
        networkHintBar.isHidden = false
        networkHintShownForSmoke += 1
    }
    var networkHintVisible: Bool { !networkHintBar.isHidden }

    @objc private func openFilesAndFoldersSettings(_ sender: Any?) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: Spring-loaded folders

    private var springNow: Date { Self.springClockForSmoke?() ?? Date() }

    /// Fed by validateDrop, which AppKit sends while a drag moves or rests over the list or the
    /// grid: `folder` is the folder a drop there would go into, nil otherwise.
    private func springHover(_ folder: FileEntry?) { springStep(folder?.id) }

    /// A drag over a tab: another tab opens after the same delay; the active one is no target.
    func springHoverTab(_ id: UUID?) {
        guard let id, id != workspace.activeID, workspace.tabs.contains(where: { $0.id == id }) else { springStep(nil); return }
        springStep(Self.springTabPrefix + id.uuidString)
    }

    private func springStep(_ target: String?) {
        if springTracker == nil {
            springTracker = SpringLoadingTracker(settings: Self.springSettingsForSmoke ?? SpringLoadingSettings(defaults: .standard))
        }
        springHovered = target
        // Watched only once armed: from the first target hovered to the end of the drag.
        if target != nil || springTrail != nil { watchSpringDrag() }
        switch springTracker?.hover(target: target, at: springNow) {
        case .spring(let id)?:
            springTimer?.invalidate(); springTimer = nil
            if id.hasPrefix(Self.springTabPrefix) { springOpenTab(UUID(uuidString: String(id.dropFirst(Self.springTabPrefix.count)))) }
            else { springOpen(id) }
        case .wait?:
            guard springTimer == nil, let deadline = springTracker?.deadline else { break }
            let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.springTimerFired() }
            }
            RunLoop.main.add(timer, forMode: .common)
            springTimer = timer
        default: springTimer?.invalidate(); springTimer = nil
        }
    }

    /// The delay has run out with the drag resting: open the folder if it is still the one under
    /// the pointer and the drag still goes on, with the button held.
    private func springTimerFired() {
        springTimer = nil
        guard NSEvent.pressedMouseButtons != 0, let id = springHovered, let window, window.isVisible else { return }
        if id.hasPrefix(Self.springTabPrefix) {
            guard let tab = springTabUnderPointer(), Self.springTabPrefix + tab.uuidString == id else { return }
            springHoverTab(tab)
        } else {
            guard let entry = springFolderUnderPointer(), entry.id == id else { return }
            springHover(entry)
        }
    }

    private func springTabUnderPointer() -> UUID? {
        guard let window else { return nil }
        let location = window.mouseLocationOutsideOfEventStream
        return tabStrip.arrangedSubviews.compactMap { $0 as? TabSurface }.first {
            $0.convert($0.bounds, to: nil).contains(location)
        }?.tabID
    }

    private func springOpenTab(_ id: UUID?) {
        guard let id, id != workspace.activeID, workspace.tabs.contains(where: { $0.id == id }) else { return }
        if springTrail == nil { springTrail = SpringOrigin(tab: workspace.activeID) }
        springHovered = nil
        selectTab(id: id)
    }

    private func springFolderUnderPointer() -> FileEntry? {
        guard let window else { return nil }
        let location = window.mouseLocationOutsideOfEventStream
        let index: Int?
        if gridScroll.isHidden { index = entryIndex(forRow: table.row(at: table.convert(location, from: nil))) }
        else { index = gridEntryIndex(grid.currentGeometry.index(at: grid.convert(location, from: nil))) }
        guard let index, visibleEntries[index].browsingURL != nil else { return nil }
        return visibleEntries[index]
    }

    private func springOpen(_ id: String) {
        guard !session.blocksInteraction, let entry = visibleEntries.first(where: { $0.id == id }), let place = entry.browsingURL else { return }
        guard let tab = workspace.activeID else { return }
        if springTrail == nil { springTrail = SpringOrigin(tab: tab) }
        if springTrail?.folders[tab] == nil {
            rememberView()
            springTrail?.folders[tab] = (SpringTrail(origin: session.history), "")
        }
        navigate(.visit(place))
        // The folder asked for: the history commits it only once its listing is read.
        springTrail?.folders[tab]?.last = LocationSnapshot(url: place).url.explorerIdentity
        springHovered = nil
    }

    /// While a drag is under way, notices its end by the released button (the views' optional
    /// end-of-drag events are not counted on), then decides with a little grace for the drop.
    private func watchSpringDrag() {
        guard springWatch == nil, Self.springClockForSmoke == nil else { return }
        let watch = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, NSEvent.pressedMouseButtons == 0 else { return }
                self.springWatch?.invalidate(); self.springWatch = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    MainActor.assumeIsolated { self?.endSpringLoading(dropped: self?.springDropped ?? true) }
                }
            }
        }
        RunLoop.main.add(watch, forMode: .common)
        springWatch = watch
    }

    /// The drag is over. Dropped: the window stays where it was dropped. Not dropped (Esc,
    /// dropped elsewhere): back to where the drag began, unless the tab changed, the window
    /// went elsewhere on its own, or the tab is gone.
    func endSpringLoading(dropped: Bool) {
        springTimer?.invalidate(); springTimer = nil
        springWatch?.invalidate(); springWatch = nil
        let goBack = springTracker?.end(dropped: dropped) ?? false
        springTracker = nil; springHovered = nil; springDropped = false
        guard let trail = springTrail else { return }
        springTrail = nil
        guard goBack else { return }
        // Each tab where folders opened gets its history back, unless it went elsewhere on its own
        // (still reading the last folder opened counts as being there) or is gone.
        for (id, folders) in trail.folders {
            guard let tab = workspace.tabs.first(where: { $0.id == id }) else { continue }
            let there = tab.session.history.current.url.explorerIdentity == folders.last || tab.session.isLoading
            guard there else { continue }
            if id == workspace.activeID { endInlineRename() }
            tab.session.restore(folders.trail.restored())
        }
        if let origin = trail.tab, origin != workspace.activeID, workspace.tabs.contains(where: { $0.id == origin }) {
            selectTab(id: origin)
        }
    }

    // MARK: Rows and items

    /// The item a row of the list shows, as its index in `visibleEntries`; nil for a header or a
    /// row that does not exist.
    func entryIndex(forRow row: Int) -> Int? {
        guard listRows.indices.contains(row), case .entry(let index) = listRows[row], visibleEntries.indices.contains(index) else { return nil }
        return index
    }
    func entry(atRow row: Int) -> FileEntry? { entryIndex(forRow: row).map { visibleEntries[$0] } }
    /// The row that shows an item, nil when it is not shown (a collapsed group).
    func row(forEntry index: Int) -> Int? {
        guard rowOfEntry.indices.contains(index), rowOfEntry[index] >= 0 else { return nil }
        return rowOfEntry[index]
    }
    func row(forID id: String) -> Int? { visibleEntries.firstIndex { $0.id == id }.flatMap { row(forEntry: $0) } }
    func rows(forEntries indexes: some Sequence<Int>) -> IndexSet { IndexSet(indexes.compactMap { row(forEntry: $0) }) }
    func entryIndexes(forRows rows: IndexSet) -> IndexSet { IndexSet(rows.compactMap { entryIndex(forRow: $0) }) }
    /// The items selected in the list, in the list's order.
    var selectedEntryIndexes: IndexSet { entryIndexes(forRows: table.selectedRowIndexes) }
    var selectedListEntries: [FileEntry] { selectedEntryIndexes.map { visibleEntries[$0] } }
    /// The item of the row selected last (as `selectedRow`), nil without one.
    var selectedEntryIndex: Int? { entryIndex(forRow: table.selectedRow) }
    func selectEntries(_ indexes: IndexSet, byExtendingSelection extend: Bool = false) {
        table.selectRowIndexes(rows(forEntries: indexes), byExtendingSelection: extend)
    }
    /// The grid shows the items of the rows, in their order: none of a collapsed group.
    private(set) var gridItems: [Int] = []
    private var gridIndexOfEntry: [Int] = []
    /// The item (index in `visibleEntries`) at a grid index.
    func gridEntryIndex(_ index: Int?) -> Int? {
        guard let index, gridItems.indices.contains(index) else { return nil }
        return gridItems[index]
    }
    /// Where the grid shows an item, nil when it does not (a collapsed group).
    func gridIndex(forEntry index: Int) -> Int? {
        guard gridIndexOfEntry.indices.contains(index), gridIndexOfEntry[index] >= 0 else { return nil }
        return gridIndexOfEntry[index]
    }

    // MARK: Groups

    /// The grouping chosen for the open folder.
    var folderGrouping: EntryGroupKey {
        ExplorerStyle.folderGroupings.grouping(for: session.history.current.url.explorerIdentity)
    }
    /// What may group the open folder: nothing in the favorites and the recent folders (their
    /// own order), no tags away from this Mac.
    func groupingAvailable(_ key: EntryGroupKey) -> Bool {
        guard key != .none else { return true }
        guard shortcutGroup == nil, deniedFolder == nil else { return false }
        return key != .tags || session.history.current.url.isFileURL
    }
    /// The grouping the list shows: in Details and in the icon views that fill rows; the List
    /// and the gallery's strip, which fill columns, are not grouped.
    private var shownGrouping: EntryGroupKey {
        let key = folderGrouping
        return viewModeGroups(viewMode) && groupingAvailable(key) ? key : .none
    }
    private func viewModeGroups(_ mode: FileViewMode) -> Bool { mode == .details || mode == .smallIcons || mode == .largeIcons }
    private var collapseKey: String { (workspace.activeID?.uuidString ?? "") + "|" + session.history.current.url.explorerIdentity }

    static func groupItems(target: AnyObject?) -> [NSMenuItem] {
        EntryGroupKey.allCases.enumerated().map { index, key in
            let item = NSMenuItem(title: L10n.text("group.by." + key.rawValue), action: #selector(groupBy(_:)), keyEquivalent: "")
            item.tag = index
            item.target = target
            return item
        }
    }

    @objc func groupBy(_ sender: NSMenuItem) {
        guard EntryGroupKey.allCases.indices.contains(sender.tag), !session.blocksInteraction else { return }
        setGrouping(EntryGroupKey.allCases[sender.tag])
    }

    func setGrouping(_ key: EntryGroupKey) {
        ExplorerStyle.folderGroupings.set(key, for: session.history.current.url.explorerIdentity)
        rebuildRows(selection: selectedPaths(), scroll: listOffset)
        if let first = selectedEntryIndexes.first { reveal(first) }
    }

    func toggleGroup(_ id: String) {
        var collapsed = collapsedGroups[collapseKey] ?? []
        if collapsed.remove(id) == nil { collapsed.insert(id) }
        collapsedGroups[collapseKey] = collapsed
        rebuildRows(selection: selectedPaths(), scroll: listOffset)
    }

    private func groupTitle(_ group: EntryGroup) -> String {
        switch group.title {
        case .key(let key): L10n.text(key)
        case .literal(let text): text
        }
    }

    /// Grouping by tag needs every item's tags: read in the background, the list shown without
    /// groups until then.
    private func tagsReadyForGrouping() -> Bool {
        let folder = session.history.current.url.explorerIdentity
        if tagReadFolder != folder { tagReadFolder = folder; tagRead.removeAll() }
        let missing = visibleEntries.filter { $0.url.isFileURL && !$0.isLockedSecureFolder && !tagRead.contains($0.id) }
        guard !missing.isEmpty else { return true }
        guard groupTagLoad == nil else { return false }
        let batch = missing.map { ($0.id, $0.url) }
        groupTagLoad = Task { @MainActor [weak self] in
            let read = await Task.detached(priority: .userInitiated) { () -> [String: [FinderTag]] in
                var found: [String: [FinderTag]] = [:]
                for (id, url) in batch {
                    if Task.isCancelled { break }
                    found[id] = (try? FinderTags.readDetailed(url)) ?? []
                }
                return found
            }.value
            guard let self else { return }
            self.groupTagLoad = nil
            guard self.session.history.current.url.explorerIdentity == folder else { return }
            self.applyTags(read)
            if self.shownGrouping == .tags { self.rebuildRows(selection: self.selectedPaths(), scroll: self.listOffset) }
        }
        return false
    }

    private func rebuildListRows() {
        let key = shownGrouping
        var groups: [EntryGroup] = []
        if key != .none, key != .tags || tagsReadyForGrouping() {
            var calendar = Calendar.current
            calendar.locale = L10n.current.locale
            groups = EntryGrouping.group(visibleEntries, by: key, now: Self.groupingClockForSmoke?() ?? Date(), calendar: calendar,
                                         kindName: L10n.current.fileKind, tags: tagCache)
        }
        listGroups = groups
        listRows = EntryGrouping.rows(groups, entryCount: visibleEntries.count, collapsed: collapsedGroups[collapseKey] ?? [])
        var map = Array(repeating: -1, count: visibleEntries.count)
        var shown: [Int] = [], place = Array(repeating: -1, count: visibleEntries.count)
        shown.reserveCapacity(visibleEntries.count)
        for (row, item) in listRows.enumerated() {
            if case .entry(let index) = item { map[index] = row; place[index] = shown.count; shown.append(index) }
        }
        rowOfEntry = map
        gridItems = shown; gridIndexOfEntry = place
        // The icon views draw the same groups, with their headers.
        let collapsed = collapsedGroups[collapseKey] ?? []
        grid.showGroups(groups.map { collapsed.contains($0.id) ? 0 : $0.count },
                        headers: groups.map { (groupTitle($0), L10n.current.number($0.count), !collapsed.contains($0.id)) })
        if Self.checksRowsForSmoke { checkRows() }
    }

    /// Smoke runs check every row's way to its item and back after each rebuild.
    nonisolated(unsafe) static var checksRowsForSmoke = false
    private func checkRows() {
        for row in listRows.indices {
            if let index = entryIndex(forRow: row) { precondition(self.row(forEntry: index) == row, "row \(row) ↔ item \(index)") }
        }
        for index in visibleEntries.indices {
            if let row = row(forEntry: index) { precondition(entryIndex(forRow: row) == index, "item \(index) ↔ row \(row)") }
        }
        let shown = listRows.filter { if case .entry = $0 { true } else { false } }.count
        if listGroups.isEmpty { precondition(listRows.count == visibleEntries.count, "rows \(listRows.count), items \(visibleEntries.count)") }
        else { precondition(listRows.count == shown + listGroups.count, "rows \(listRows.count), shown \(shown), groups \(listGroups.count)") }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { listRows.count }

    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
        entry(atRow: row)?.displayName(showExtensions: ExplorerStyle.preferences.showFileExtensions)
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        guard listRows.indices.contains(row), case .header = listRows[row] else { return false }
        return true
    }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { entryIndexForSelection(row) }
    private func entryIndexForSelection(_ row: Int) -> Bool { entryIndex(forRow: row) != nil }

    private func groupHeader(_ tableView: NSTableView, row: Int) -> NSView? {
        guard listRows.indices.contains(row), case .header(let position) = listRows[row], listGroups.indices.contains(position) else { return nil }
        let group = listGroups[position]
        let identifier = NSUserInterfaceItemIdentifier("groupHeader")
        let view = (tableView.makeView(withIdentifier: identifier, owner: self) as? GroupHeaderView) ?? GroupHeaderView()
        view.identifier = identifier
        let expanded = !(collapsedGroups[collapseKey] ?? []).contains(group.id)
        view.show(title: groupTitle(group), count: L10n.current.number(group.count), expanded: expanded)
        view.onToggle = { [weak self] in self?.toggleGroup(group.id) }
        return view
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableColumn == nil || (listRows.indices.contains(row) && { if case .header = listRows[row] { true } else { false } }()) {
            return tableColumn == nil ? groupHeader(tableView, row: row) : nil
        }
        guard let entry = entry(atRow: row), let column = tableColumn else { return nil }
        if column.identifier.rawValue == "name" {
            let cell = (tableView.makeView(withIdentifier: column.identifier, owner: self) as? FileNameCell) ?? FileNameCell()
            cell.identifier = column.identifier
            cell.label.isHidden = inlineRename?.entry.id == entry.id
            cell.label.stringValue = entry.displayName(showExtensions: ExplorerStyle.preferences.showFileExtensions)
            cell.label.font = ExplorerStyle.font(.files)
            cell.alphaValue = isMissingFavorite(entry) ? 0.45 : 1
            FileTypeIcon.configure(cell, for: entry, rowHeight: tableView.rowHeight)
            cell.icon.alphaValue = FileCommands.shared.isMarkedCut(entry.id) ? Self.cutIconAlpha : 1
            showLockIfRefused(cell, entry)
            GitDecoration.apply(to: cell, url: entry.url, directory: entry.canNavigate,
                snapshot: gitState.snapshot, roots: gitState.repositoryRootPaths, baseTooltip: CloudAccounts.shared.address(for: entry.url))
            showTags(cell, entry)
            return cell
        }
        if column.identifier == Self.cloudColumn {
            let cell = (tableView.makeView(withIdentifier: column.identifier, owner: self) as? CloudStatusCell) ?? CloudStatusCell()
            cell.identifier = column.identifier
            configureCloudCell(cell, for: entry)
            cell.button.target = self
            cell.button.action = #selector(cloudStatusClicked(_:))
            return cell
        }
        let cell = (tableView.makeView(withIdentifier: column.identifier, owner: self) as? NSTextField) ?? ExplorerStyle.label("", area: .files)
        cell.identifier = column.identifier
        cell.font = ExplorerStyle.font(.files)
        cell.textColor = .secondaryLabelColor
        cell.alphaValue = isMissingFavorite(entry) ? 0.45 : 1
        switch column.identifier.rawValue {
        case "modified": cell.stringValue = entry.modified.map { L10n.current.date($0) } ?? "—"
        case "kind": cell.stringValue = L10n.current.fileKind(entry)
        case "size":
            cell.alignment = .left
            cell.stringValue = entry.isDirectory ? "—" : entry.size.map { L10n.current.bytes($0) } ?? "—"
        default: break
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !rendering, let tab = workspace.activeTab else { return }
        if shortcutGroup != nil {
            let descriptor = table.sortDescriptors.first
            tab.groupSortKey = descriptor.flatMap { EntrySortKey(rawValue: $0.key ?? "") }
            tab.groupSortAscending = descriptor?.ascending ?? true
            rebuildRows(selection: selectedPaths())
            return
        }
        tab.sortKey = EntrySortKey(rawValue: table.sortDescriptors.first?.key ?? "name") ?? .name
        tab.sortAscending = table.sortDescriptors.first?.ascending ?? true
        if !restoringLayout {
            ExplorerStyle.browserPreferences.sortKey = tab.sortKey
            ExplorerStyle.browserPreferences.sortAscending = tab.sortAscending
        }
        rebuildRows(selection: selectedPaths())
        onSessionChange?()
    }

    // MARK: Quick Look

    /// What the Quick Look panel shows: the selected local items, in list order.
    private(set) var quickLookItems: [URL] = []

    private var quickLookPanelIsOurs: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible && (QLPreviewPanel.shared().currentController as AnyObject?) === self
    }

    /// View › Quick Look (Command+Y) and the space bar: the panel opens on the selection, or closes.
    @objc func toggleQuickLook(_ sender: Any?) {
        if quickLookPanelIsOurs { QLPreviewPanel.shared().orderOut(nil); return }
        guard !selectedQuickLookItems().isEmpty else { NSSound.beep(); return }
        QLPreviewPanel.shared().makeKeyAndOrderFront(nil)
    }

    private func selectedQuickLookItems() -> [URL] {
        guard !session.blocksInteraction else { return [] }
        var items: [URL] = []
        for entry in selectedListEntries {
            if entry.url.isFileURL, !entry.isLockedSecureFolder { items.append(entry.url) }
        }
        return items
    }

    /// The panel follows the selection while it is open, as in the Finder.
    private func refreshQuickLook() {
        guard quickLookPanelIsOurs else { return }
        let items = selectedQuickLookItems()
        guard items != quickLookItems else { return }
        // Nothing left to show (another folder, the selection cleared): the panel closes.
        guard !items.isEmpty else { QLPreviewPanel.shared().orderOut(nil); return }
        let panel = QLPreviewPanel.shared()!
        let shown = quickLookItems.indices.contains(panel.currentPreviewItemIndex) ? quickLookItems[panel.currentPreviewItemIndex] : nil
        quickLookItems = items
        panel.reloadData()
        // The item on view stays on view when it is still selected (Shift+arrow adds to the selection).
        panel.currentPreviewItemIndex = shown.flatMap { items.firstIndex(of: $0) } ?? 0
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        quickLookItems = selectedQuickLookItems()
        panel.dataSource = self
        panel.delegate = self
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
        quickLookItems = []
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !rendering else { return }
        syncGridSelection()
        if table.selectedRow >= 0 { deletionAnchor = nil }
        endInlineRename()
        updateStatus()
        refreshQuickLook()
    }

    func controlTextDidChange(_ obj: Notification) {
        if obj.object as? NSTextField === address {
            addressSuggestions.update(address, base: session.history.current.url, showHidden: session.showHidden)
            return
        }
        guard (obj.object as? NSSearchField) === filter else { return }
        workspace.activeTab?.filterQuery = filter.stringValue
        rebuildRows(selection: selectedPaths(), scroll: 0)
    }

    @objc func goBack(_ sender: Any?) { navigate(.back) }
    @objc func goForward(_ sender: Any?) { navigate(.forward) }
    @objc func goUp(_ sender: Any?) { navigate(.up) }
    /// Applies the tree option right away, without waiting for the next navigation.
    func syncTreeToOpenFolder() { tree.show(session.history.current.url) }

    @objc func refresh(_ sender: Any?) { forceGitRefresh = true; tree.refresh(); navigate(.reload) }

    @objc private func grantGitAccess(_ sender: Any?) {
        if let folder = GitDecoration.folderToGrant(gitState.result) { requestGitAccess?(folder) }
    }

    /// The open protected folder that the folder in the list is, or is inside.
    private var shownSecureFolder: SecureFolderMounts.Mount? {
        guard let url = workspace.activeTab?.session.history.current.url, url.isFileURL else { return nil }
        return SecureFolderMounts.shared.mount(enclosing: url)
    }

    private func renderVaultLock() {
        let mount = shownSecureFolder
        vaultLock.isHidden = mount == nil
        guard let mount else { return }
        let label = L10n.format("vault.lock_status", mount.mountPoint.lastPathComponent)
        vaultLock.toolTip = label
        vaultLock.setAccessibilityLabel(label)
    }

    @objc private func lockShownFolder(_ sender: Any?) {
        if let mount = shownSecureFolder { secureFolders?.lock(mount.vault) }
    }

    #if APP_STORE
    /// A folder was granted or revoked: the tree and every tab that had no access read again; the
    /// active tab goes to the folder it was refused, or reloads where it is.
    func folderAccessChanged() {
        forceGitRefresh = true
        // Refresh first: it forgets collapsed folders, and would cancel the readings retried here.
        tree.refresh()
        tree.retryFailures()
        tree.reloadSyncedFolders()
        FolderPresence.shared.recheck()
        for tab in workspace.tabs {
            let current = tab.session.history.current.url
            let denied = deniedFolders[tab.id]
            var action = NavigationAction.reload
            if let denied, denied.explorerIdentity != current.explorerIdentity { action = .visit(denied) }
            if tab.id == workspace.activeID { navigate(action) }
            else if denied != nil || tab.session.failure != nil {
                deniedFolders[tab.id] = nil
                tab.prepareForUserNavigation()
                tab.session.navigate(action)
            }
        }
    }
    #endif
    @objc func toggleFileExtensions(_ sender: Any?) {
        ExplorerStyle.preferences.setShowFileExtensions(!ExplorerStyle.preferences.showFileExtensions)
    }
    @objc func togglePreviewPane(_ sender: Any?) {
        ExplorerStyle.preferences.setShowPreviewPane(!ExplorerStyle.preferences.showPreviewPane)
        updatePreviewVisibility()
    }

    func updatePreviewVisibility() {
        let show = ExplorerStyle.preferences.showPreviewPane
        previewButton.state = show ? .on : .off
        guard show != previewPaneVisible else { updatePreviewSelection(); return }
        let sidebar = sidebarWidth
        let scroll = activeScroll.contentView.bounds.origin
        if show {
            previewPane.view.frame.size.width = lastPreviewWidth
            split.addArrangedSubview(previewPane.view)
            window?.contentView?.layoutSubtreeIfNeeded()
            let availableSidebar = split.bounds.width - 430 - 220 - 2 * split.dividerThickness
            split.setPosition(max(165, min(sidebar, availableSidebar)), ofDividerAt: 0)
            previewPaneWidth = lastPreviewWidth
        } else {
            lastPreviewWidth = previewPane.view.frame.width
            if let responder = window?.firstResponder as? NSView, responder.isDescendant(of: previewPane.view) {
                window?.makeFirstResponder(fileListView)
            }
            previewPane.closePreview()
            split.removeArrangedSubview(previewPane.view)
            previewPane.view.removeFromSuperview()
            window?.contentView?.layoutSubtreeIfNeeded()
            split.setPosition(sidebar, ofDividerAt: 0)
        }
        split.adjustSubviews()
        activeScroll.contentView.scroll(to: scroll)
        activeScroll.reflectScrolledClipView(activeScroll.contentView)
        updatePreviewSelection()
    }

    var previewPaneVisible: Bool { previewPane.isViewLoaded && previewPane.view.superview === split }
    var previewedURL: URL? { previewPane.previewedURL }
    var previewImageLoaded: Bool { previewPane.previewImageLoaded }
    var previewMessage: String { previewPane.message }
    var previewPaneController: PreviewPaneController { previewPane }

    /// A link in a previewed Markdown file: a folder is opened in this tab, a file is selected in
    /// its folder. Nothing is opened in another app or run.
    private func revealFromPreview(_ url: URL) {
        Task { [weak self] in
            // Asked off the main thread: the volume may stop answering.
            let folder: Bool? = await Task.detached(priority: .userInitiated) {
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
                return isDirectory.boolValue && !NSWorkspace.shared.isFilePackage(atPath: url.path)
            }.value
            guard let self else { return }
            switch folder {
            case nil: NSSound.beep()
            case true?: self.navigate(.visit(url))
            case false?: self.navigate(.visit(url.deletingLastPathComponent()), revealing: url)
            }
        }
    }
    var previewPaneWidth: CGFloat {
        get { previewPaneVisible ? previewPane.view.frame.width : lastPreviewWidth }
        set {
            lastPreviewWidth = max(220, newValue)
            guard previewPaneVisible else { return }
            let maximum = max(220, split.bounds.width - sidebarWidth - 430 - 2 * split.dividerThickness)
            let width = min(lastPreviewWidth, maximum)
            split.setPosition(split.bounds.width - width - split.dividerThickness, ofDividerAt: 1)
        }
    }

    func pausePreviewPlayback() { previewPane.pausePlayback() }

    private func updatePreviewSelection() {
        guard previewPaneVisible else { return }
        let entries = session.blocksInteraction ? [] : selectedListEntries
        previewPane.update(entries: entries)
    }

    func splitView(_ splitView: NSSplitView, shouldAdjustSizeOfSubview view: NSView) -> Bool {
        splitView.subviews.count > 1 && view === splitView.subviews[1]
    }
    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        if dividerIndex == 0 { return max(proposedMinimumPosition, 165) }
        return max(proposedMinimumPosition, sidebarWidth + splitView.dividerThickness + 430)
    }
    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        if dividerIndex == 0 {
            let reserved: CGFloat = previewPaneVisible ? 430 + 220 + 2 * splitView.dividerThickness : 430 + splitView.dividerThickness
            return min(proposedMaximumPosition, splitView.bounds.width - reserved)
        }
        return min(proposedMaximumPosition, splitView.bounds.width - 220 - splitView.dividerThickness)
    }

    @objc private func showFontSettings(_ sender: Any?) { onShowFontSettings?() }
    @objc private func manageCloud(_ sender: Any?) { onManageCloud?() }
    func refreshFileNames() {
        if !session.blocksInteraction { rememberView() }
        renderSession()
    }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleQuickLook(_:)) { return quickLookPanelIsOurs || !selectedQuickLookItems().isEmpty }
        if menuItem.action == #selector(toggleCurrentFolderFavorite(_:)) {
            let url = session.history.current.url
            return ExplorerStyle.folderShortcuts.isFavorite(url) || canKeepAsShortcut(url)
        }
        if menuItem.action == #selector(toggleFileExtensions) {
            menuItem.state = ExplorerStyle.preferences.showFileExtensions ? .on : .off
        }
        if menuItem.action == #selector(togglePreviewPane) {
            menuItem.state = ExplorerStyle.preferences.showPreviewPane ? .on : .off
        }
        if menuItem.action == #selector(toggleHidden) {
            menuItem.state = session.showHidden ? .on : .off
            return !session.blocksInteraction
        }
        if menuItem.action == #selector(batchOCR), fromToolbar(menuItem) {
            menuItem.title = L10n.text(selectedTableEntries().count > 1 ? "ocr.create_pdfs" : "ocr.create_pdf")
        }
        switch menuItem.action {
        case #selector(changeViewMode(_:)):
            menuItem.state = FileViewMode.allCases.indices.contains(menuItem.tag) && FileViewMode.allCases[menuItem.tag] == viewMode ? .on : .off
            return true
        case #selector(sortByColumn(_:)):
            menuItem.state = menuItem.representedObject as? String == table.sortDescriptors.first?.key ? .on : .off
            return !session.blocksInteraction
        case #selector(sortInDirection(_:)):
            menuItem.state = !table.sortDescriptors.isEmpty && (menuItem.tag == 1) == (table.sortDescriptors.first?.ascending ?? true) ? .on : .off
            return !session.blocksInteraction
        case #selector(groupBy(_:)):
            let key = EntryGroupKey.allCases.indices.contains(menuItem.tag) ? EntryGroupKey.allCases[menuItem.tag] : .none
            menuItem.state = key == folderGrouping ? .on : .off
            // List and the gallery fill columns and show no groups.
            let groups = viewModeGroups(viewMode)
            menuItem.toolTip = groups ? nil : L10n.text("group.unavailable_mode")
            return !session.blocksInteraction && groups && groupingAvailable(key)
        case #selector(sortInGroupOrder(_:)):
            // Only the favorites and the recent folders have an order of their own to go back to.
            menuItem.state = shortcutGroup != nil && table.sortDescriptors.isEmpty ? .on : .off
            return !session.blocksInteraction && shortcutGroup != nil
        default: break
        }
        let entries = commandEntries(menuItem)
        let changeable = changeableEntries(menuItem)
        let local = entries.allSatisfy { $0.url.isFileURL }
        switch menuItem.action {
        case #selector(undoFileOperation):
            menuItem.title = FileCommands.shared.undoTitle
            return !FileCommands.shared.isBusy && FileCommands.shared.undoKind != nil
        case #selector(cutFiles): return !session.blocksInteraction && !changeable.isEmpty && FileCommands.shared.canCut(changeable)
        case #selector(compressFiles):
            return local && !changeable.isEmpty && !session.blocksInteraction
        case #selector(trashFiles):
            return !changeable.isEmpty && !session.blocksInteraction && CloudAccounts.shared.allows(changeable.map(\.url), .delete)
        case #selector(copyFiles):
            return !entries.isEmpty && !session.blocksInteraction && CloudAccounts.shared.allows(entries.map(\.url), .download)
        case #selector(duplicateFiles), #selector(makeAliases):
            // From the menu bar (Command+D, Control+Command+A) only while the list or the tree has the keyboard.
            guard menuItem.menu === table.menu || acceptsFileCommands else { return false }
            return local && !entries.isEmpty && entries.allSatisfy { $0.secureFolderURL == nil } && !session.blocksInteraction
        case #selector(editFinderTags): return local && !entries.isEmpty && !session.blocksInteraction
        case #selector(shareFiles): return FileSharingController.supports(entries.map(\.url)) && !session.blocksInteraction
        case #selector(extractText): return !session.blocksInteraction && Self.canExtractText(entries)
        case #selector(batchOCR): return !session.blocksInteraction && Self.canBatchOCR(entries)
        case #selector(renameFile), #selector(renameInList):
            // Several items of one folder go to the batch rename sheet.
            // One item on an SFTP server too; several only on this Mac (the batch sheet is local).
            let oneOnServer = changeable.count == 1 && SFTPBrowsing.handles(changeable[0].url)
            return (local || oneOnServer) && !session.blocksInteraction && (changeable.count == 1 || (changeable.count > 1 && Self.oneFolder(changeable)))
        case #selector(pasteFiles):
            guard menuItem.menu === table.menu || acceptsFileCommands || fromToolbar(menuItem) || fromTree(menuItem),
                  let destination = pasteDestination(menuItem) else { return false }
            return FileCommands.shared.canPaste(into: destination) && !session.blocksInteraction
        case #selector(newFileFromTemplate):
            if let folder = newItemFolder(menuItem) { return !session.blocksInteraction && FileCommands.shared.canCreateFile(in: folder) }
            return (menuItem.menu === table.menu || menuItem.menu?.supermenu === table.menu || acceptsFileListCommands || fromToolbar(menuItem))
                && !session.blocksInteraction && deniedFolder == nil && FileCommands.shared.canCreateFile(in: session.history.current.url)
        case #selector(newFolder):
            if let folder = newItemFolder(menuItem) { return !session.blocksInteraction && FileCommands.shared.canCreateFolder(in: folder) }
            return (menuItem.menu === table.menu || menuItem.menu?.supermenu === table.menu || acceptsFileListCommands || fromToolbar(menuItem))
                && !session.blocksInteraction && deniedFolder == nil && FileCommands.shared.canCreateFolder(in: session.history.current.url)
        case #selector(extractFile): return local && entries.count == 1 && !entries[0].isDirectory && entries[0].url.pathExtension.lowercased() == "zip"
        case #selector(properties): return !entries.isEmpty && !session.blocksInteraction
        case #selector(openSelected): return entries.count == 1 && !session.blocksInteraction
        case #selector(openWith), #selector(openWithApplication(_:)): return local && !entries.isEmpty && entries.allSatisfy { !$0.canNavigate }
        case #selector(changeDefaultApplication): return local && OpenWithMenu.canOpen(entries) && OpenWithMenu.sharedKind(entries) != nil
        case #selector(editWithSuiteEditor(_:)): return !session.blocksInteraction
        case #selector(openSelectedInNewTab): return entries.count == 1 && entries[0].browsingURL != nil
        case #selector(copyPath): return !entries.isEmpty
        #if !APP_STORE
        case #selector(protectFolder): return !changeable.isEmpty && local
        #endif
        default: return true
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu.identifier == OpenWithMenu.identifier {
            OpenWithMenu.fill(menu, entries: contextEntries, target: self, open: #selector(openWithApplication(_:)),
                              other: #selector(openWith), changeDefault: #selector(changeDefaultApplication))
            ExplorerStyle.configureMenu(menu)
            return
        }
        if menu === macroRunButton.dropMenu { MacroCommands.shared.fill(menu); ExplorerStyle.configureMenu(menu); return }
        guard menu === table.menu else { return }
        endInlineRename()
        if let clicked = clickedEntryIndex {
            if !selectedEntryIndexes.contains(clicked) { selectEntries(IndexSet(integer: clicked)) }
            contextEntries = selectedListEntries
        } else { contextEntries = [] }
        rebuildContextMenu(menu, entries: contextEntries)
    }

    func rebuildContextMenu(_ menu: NSMenu, entries: [FileEntry]) {
        contextEntries = entries
        menu.removeAllItems()
        func item(_ key: String, _ action: Selector, _ symbol: String) {
            let entry = menu.addItem(withTitle: L10n.text(key), action: action, keyEquivalent: "")
            entry.target = self
            entry.image = ExplorerStyle.symbol(symbol, description: entry.title)
        }
        // A favorite whose folder is gone can only be taken out of the favorites, as in the tree.
        if shortcutGroup == .favorites, contextEntries.count == 1, ExplorerStyle.folderShortcuts.isFavorite(contextEntries[0].url),
           !FolderPresence.shared.exists(contextEntries[0].url) {
            item("favorites.remove", #selector(toggleFavoriteEntry), "star.slash")
            ExplorerStyle.configureMenu(menu)
            return
        }
        if !contextEntries.isEmpty {
            // The tree's menu creates inside the folder clicked there.
            if menu === treeMenu, contextEntries.count == 1, let folder = contextEntries.first?.browsingURL {
                menu.addItem(newSubmenuItem(in: folder))
                menu.addItem(.separator())
            }
            item("command.cut_files", #selector(cutFiles), "scissors")
            item("command.copy_files", #selector(copyFiles), "doc.on.doc")
            if contextEntries.allSatisfy({ $0.url.isFileURL && $0.secureFolderURL == nil }) {
                item("command.duplicate", #selector(duplicateFiles), "plus.square.on.square")
                item("command.make_alias", #selector(makeAliases), "arrowshape.turn.up.right")
            }
            if contextEntries.allSatisfy({ $0.url.isFileURL }) { item("search.tags_edit", #selector(editFinderTags), "tag") }
            item("command.share", #selector(shareFiles), "square.and.arrow.up")
            if contextEntries.count == 1 && contextEntries[0].browsingURL != nil {
                item("command.paste_files", #selector(pasteFiles), "doc.on.clipboard")
            }
            if contextEntries.count == 1, let entry = contextEntries.first, entry.url.isFileURL {
                #if !APP_STORE
                if let vault = entry.secureFolderURL {
                    // One row per protected folder: open, it can be locked; locked, opened.
                    if entry.isOpenSecureFolder || secureFolders?.isUnlocked(vault) == true {
                        item("vault.lock_one", #selector(lockVault), "lock")
                    } else {
                        item("vault.unlock", #selector(unlockVault), "lock.open")
                    }
                    item("vault.reset", #selector(resetVault), "key")
                } else if entry.isDirectory && !entry.isSymbolicLink && !entry.isPackage, !SecureFolderService.isInsideOpenFolder(entry.url) {
                    item("vault.protect", #selector(protectFolder), "lock")
                }
                #endif
            }
            item("command.rename", #selector(renameFile), "pencil")
            item(contextEntries.allSatisfy { $0.url.isFileURL } ? "command.trash" : "command.delete", #selector(trashFiles), "trash")
            menu.addItem(.separator())
            item(contextEntries.count == 1 && !contextEntries[0].url.isFileURL && !contextEntries[0].canNavigate ? "cloud.open_copy" : "command.open", #selector(openSelected), "arrow.up.forward.square")
            item("command.open_new_tab", #selector(openSelectedInNewTab), "plus.square.on.square")
            if contextEntries.count == 1, let entry = contextEntries.first, entry.isDirectory, !entry.isPackage,
               !entry.isLockedSecureFolder, canKeepAsShortcut(entry.url) || ExplorerStyle.folderShortcuts.isFavorite(entry.url) {
                let favorite = ExplorerStyle.folderShortcuts.isFavorite(entry.url)
                item(favorite ? "favorites.remove" : "favorites.add", #selector(toggleFavoriteEntry), favorite ? "star.slash" : "star")
            }
            if OpenWithMenu.canOpen(contextEntries) { menu.addItem(OpenWithMenu.item(delegate: self)) }
            addSuiteEditors(to: menu)
            if entries.count == 1, let entry = entries.first, let state = entry.iCloudAvailability, entry.secureFolderURL == nil {
                if state == .onlineOnly || state == .failed { item("icloud.download", #selector(downloadFromICloud), "icloud.and.arrow.down") }
                if entry.canRemoveICloudDownload { item("icloud.remove", #selector(removeLocalDownload), "icloud") }
                item("icloud.finder", #selector(manageICloudInFinder), "folder")
            }
            if cloudBatch.isRunning || cloudBatchPreparing {
                item("icloud.batch.stop_tip", #selector(stopCloudBatch), "stop.circle")
            } else if entries.count > 1, entries.contains(where: ICloudBatch.concerns) {
                item("icloud.batch.download_selected", #selector(downloadSelectionFromICloud), "icloud.and.arrow.down")
            }
            if let actions = QuickActionCommands.menu(for: contextEntries, in: window) {
                menu.addItem(withTitle: actions.title, action: nil, keyEquivalent: "").submenu = actions
            }
            item("ocr.title", #selector(extractText), "text.viewfinder")
            item("ocr.batch.title", #selector(batchOCR), "doc.on.doc")
            menu.addItem(.separator())
            item("command.compress", #selector(compressFiles), "archivebox")
            if contextEntries.count == 1 && contextEntries[0].url.pathExtension.lowercased() == "zip" {
                item("command.extract", #selector(extractFile), "shippingbox")
            }
            item("command.copy_path", #selector(copyPath), "link")
            menu.addItem(.separator())
            item("command.properties", #selector(properties), "info.circle")
        } else {
            menu.addItem(newSubmenuItem())
            item("command.paste_files", #selector(pasteFiles), "doc.on.clipboard")
            item("command.undo_files", #selector(undoFileOperation), "arrow.uturn.backward")
            menu.addItem(.separator())
            item("command.refresh", #selector(refresh), "arrow.clockwise")
            if cloudBatch.isRunning || cloudBatchPreparing {
                item("icloud.batch.stop_tip", #selector(stopCloudBatch), "stop.circle")
            } else if visibleEntries.contains(where: ICloudBatch.concerns) {
                item("icloud.batch.header_tip", #selector(downloadAllFromICloud), "icloud.and.arrow.down")
            }
        }
        addGitMenu(to: menu, entries: entries)
        ExplorerStyle.configureMenu(menu)
    }

    /// "Edit with My Notepad" and "Edit with My Paint": shown only when that application is
    /// installed and declares it can open every selected file.
    private func addSuiteEditors(to menu: NSMenu) {
        let files = contextEntries.filter { $0.url.isFileURL && !$0.isDirectory }
        guard !files.isEmpty, files.count == contextEntries.count else { return }
        for editor in SuiteEditor.allCases {
            guard let application = NSWorkspace.shared.urlForApplication(withBundleIdentifier: editor.bundleIdentifier) else { continue }
            let types = SuiteEditor.documentTypes(ofApplicationAt: application)
            guard files.allSatisfy({ SuiteEditor.supports($0.url, documentTypes: types) }) else { continue }
            let title = L10n.text(editor == .notepad ? "command.edit_with_notepad" : "command.edit_with_paint")
            let entry = menu.addItem(withTitle: title, action: #selector(editWithSuiteEditor(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = application
            entry.identifier = NSUserInterfaceItemIdentifier("suite." + editor.rawValue)
            entry.image = ExplorerStyle.symbol(editor == .notepad ? "square.and.pencil" : "paintbrush", description: title)
        }
    }

    @objc private func editWithSuiteEditor(_ sender: NSMenuItem) {
        guard let application = sender.representedObject as? URL else { return }
        let urls = contextEntries.filter { $0.url.isFileURL && !$0.isDirectory }.map(\.url)
        FileCommands.shared.open(urls, withApplicationAt: application)
    }

    private func addGitMenu(to menu: NSMenu, entries: [FileEntry]) {
        let directory = session.history.current.url
        guard directory.isFileURL, !session.blocksInteraction else { return }
        let childRoots = entries.filter { gitState.repositoryRootPaths.contains($0.url.standardizedFileURL.path) }
        let root: URL
        if let child = childRoots.first {
            guard entries.count == 1 else { return }
            root = child.url
        } else if let active = gitSnapshot?.rootURL { root = active }
        else { return }
        guard let selection = GitSelection(root: root, urls: entries.isEmpty ? [directory] : entries.map(\.url)) else { return }
        let submenu = NSMenu(title: "Git")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Git", action: nil, keyEquivalent: "").submenu = submenu
        for command in ["changes", "history", "copy_branch", "terminal", "root"] + GitInteractiveAction.allCases.map(\.rawValue) {
            if ["stage", "createBranch", "fetch"].contains(command) { submenu.addItem(.separator()) }
            let item = submenu.addItem(withTitle: L10n.text("git." + command), action: #selector(openGitAction(_:)), keyEquivalent: "")
            item.target = self
            item.identifier = NSUserInterfaceItemIdentifier(command)
            item.representedObject = selection
        }
    }

    @objc private func openGitAction(_ sender: NSMenuItem) {
        guard let selection = sender.representedObject as? GitSelection else { return }
        let command = sender.identifier?.rawValue
        if command == "history" || command == "changes" {
            gitReview?.close()
            gitReview = GitReviewController(selection: selection, history: command == "history")
            gitReview?.showWindow(self)
            return
        }
        if let command, let action = GitInteractiveAction(rawValue: command) {
            prepareGitOperation(action, selection: selection)
            return
        }
        let generation = vaultPresentationGeneration
        Task {
            let result = await GitStatusService().inspect(directory: selection.root, force: true)
            guard generation == vaultPresentationGeneration else { return }
            guard case .repository(let snapshot) = result, snapshot.rootURL.path == selection.root.path else {
                showGitMessage(L10n.text("git.unavailable")); return
            }
            switch command {
            case "copy_branch":
                guard let branch = snapshot.branch else { showGitMessage(L10n.text("git.detached")); return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(branch, forType: .string)
            case "terminal":
                guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
                    showGitMessage(L10n.text("git.reason.commandFailed")); return
                }
                do { _ = try await NSWorkspace.shared.open([selection.root], withApplicationAt: terminal, configuration: .init()) }
                catch { showGitMessage(error.localizedDescription) }
            case "root": navigate(.visit(selection.root))
            default: break
            }
        }
    }

    private func showVolumeProperties(at url: URL, mount: VolumeMount?) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = url.path == "/" ? L10n.text("command.properties") : url.lastPathComponent
        alert.informativeText = L10n.text("status.loading")
        alert.addButton(withTitle: L10n.text("dialog.confirm"))
        let query = Task {
            let result = await Task.detached(priority: .userInitiated) {
                let capacity = try (mount ?? VolumeMount.identify(at: url)).capacity()
                let name = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName
                return (capacity, name)
            }.result
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let (capacity, name)):
                if let name { alert.messageText = name }
                alert.informativeText = [("volume.total", capacity.total), ("volume.used", capacity.used), ("volume.free", capacity.free)]
                    .map { L10n.text($0.0) + "   " + L10n.current.bytes($0.1) }
                    .joined(separator: "\n")
            case .failure: alert.informativeText = L10n.text("volume.unavailable")
            }
            alert.layout()
        }
        let escape = alert.closingOnEscape(over: window)
        alert.beginSheetModal(for: window) { _ in escape.stop(); query.cancel() }
    }
    func showGitMessage(_ message: String) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Git"
        alert.informativeText = message
        alert.beginSheetModal(for: window)
    }

    /// File-list shortcuts must never act on its retained selection while the tree or
    /// another control is focused. An explicitly clicked table context menu is separate.
    var acceptsFileListCommands: Bool {
        guard let responder = window?.firstResponder, !(responder is NSTextView) else { return false }
        return responder === fileListView || (responder as? NSView)?.isDescendant(of: fileListView) == true
    }

    /// Whether the folder tree has the keyboard.
    var treeHasFocus: Bool { window?.firstResponder === tree.outline }

    /// Whether the file commands of the keyboard and of the menus have something to act on: the
    /// selection of the list, or the folder of the tree when the tree has the keyboard.
    var acceptsFileCommands: Bool { acceptsFileListCommands || (treeHasFocus && tree.selectedFolder != nil) }

    private func keyboardFocusChanged() {
        guard workspace.activeTab != nil, let responder = window?.firstResponder as? NSView else { return }
        if responder === tree.outline { treeIsActivePane = true }
        else if responder === fileListView || responder.isDescendant(of: fileListView) { treeIsActivePane = false }
        else { return }
        updateCommandBar()
    }

    /// Whether a command acts on a folder of the tree: from the tree's menu, from the command bar
    /// after the tree had the keyboard, or from the keyboard and the menus while it has it.
    private func fromTree(_ sender: Any?) -> Bool {
        if let item = sender as? NSMenuItem, let menu = item.menu {
            if menu === treeMenu { return true }
            if menu === table.menu { return false }
        }
        if fromToolbar(sender) { return treeIsActivePane && tree.selectedFolder != nil }
        return treeHasFocus
    }

    private func treeEntries() -> [FileEntry] { tree.selectedFolder.map { [$0.entry] } ?? [] }

    /// The items a command that moves, renames or deletes acts on: none for a place at the top of
    /// the tree, such as the home folder or Documents.
    private func changeableEntries(_ sender: Any?) -> [FileEntry] {
        if fromTree(sender) {
            let place = (sender as? NSMenuItem)?.menu === treeMenu ? treeMenuIsPlace : tree.selectedFolder?.isPlace == true
            if place { return [] }
            return commandEntries(sender)
        }
        let entries = commandEntries(sender)
        return listHoldsPlace(entries) ? [] : entries
    }

    /// Where a paste goes: into the folder of the tree, into a folder clicked in the list, or
    /// into the folder open in the list.
    func pasteDestination(_ sender: Any?) -> URL? {
        let entries = commandEntries(sender)
        // Nothing is pasted into the package of a locked protected folder.
        if fromTree(sender) { return entries.first?.browsingURL }
        if (sender as? NSMenuItem)?.menu === table.menu, entries.count == 1, let folder = entries[0].browsingURL { return folder }
        // Nothing goes into the folder behind the "no access" panel.
        return deniedFolder == nil ? session.history.current.url : nil
    }

    private func commandEntries(_ sender: Any?) -> [FileEntry] {
        if let item = sender as? NSMenuItem, item.menu === table.menu || item.menu === treeMenu || item.menu?.identifier == OpenWithMenu.identifier { return contextEntries }
        if fromTree(sender) { return treeEntries() }
        if fromToolbar(sender) { return selectedTableEntries() }
        guard acceptsFileListCommands else { return [] }
        return selectedTableEntries()
    }

    func selectedTableEntries() -> [FileEntry] {
        selectedListEntries
    }
    @objc func cutFiles(_ sender: Any?) {
        guard !session.blocksInteraction else { return }
        FileCommands.shared.copy(changeableEntries(sender), cut: true)
    }
    @objc func copyFiles(_ sender: Any?) { FileCommands.shared.copy(commandEntries(sender), cut: false) }
    @objc func duplicateFiles(_ sender: Any?) { FileCommands.shared.claim(self); FileCommands.shared.duplicate(commandEntries(sender)) }
    @objc func makeAliases(_ sender: Any?) { FileCommands.shared.claim(self); FileCommands.shared.makeAliases(commandEntries(sender)) }
    static func canExtractText(_ entries: [FileEntry]) -> Bool {
        entries.count == 1 && !entries[0].isDirectory && !entries[0].isPackage && !entries[0].isAlias
            && !entries[0].isSymbolicLink && OCRService.canRecognize(entries[0].url)
    }
    static func canBatchOCR(_ entries: [FileEntry]) -> Bool {
        (1...50).contains(entries.count) && entries.allSatisfy { canExtractText([$0]) }
    }
    @objc func batchOCR(_ sender: Any?) {
        let entries = commandEntries(sender)
        guard !session.blocksInteraction, Self.canBatchOCR(entries) else { return }
        onBatchOCR?(entries.map(\.url))
    }
    @objc private func downloadFromICloud(_ sender: Any?) {
        guard let entry = commandEntries(sender).first else { return }
        startICloudDownload(entry)
    }

    @objc private func removeLocalDownload(_ sender: Any?) {
        guard let entry = commandEntries(sender).first, entry.canRemoveICloudDownload, let window else { return }
        let alert = NSAlert()
        alert.messageText = L10n.text("icloud.remove")
        alert.informativeText = L10n.format("icloud.remove_help", entry.name)
        alert.addButton(withTitle: L10n.text("icloud.remove"))
        alert.addButton(withTitle: L10n.text("dialog.cancel"))
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            FileCommands.shared.run("icloud.remove") {
                try await Task.detached { try ICloudAvailability.request(.removeDownload, at: entry.url) }.value
                return [entry.url]
            }
        }
    }

    @objc private func manageICloudInFinder(_ sender: Any?) {
        guard let entry = commandEntries(sender).first, entry.iCloudAvailability != nil else { return }
        #if !APP_STORE
        // With My Explorer as the file viewer, revealing would come back here: the Finder opens the
        // folder instead (selecting in the Finder would need Automation permission).
        if ExplorerStyle.fileViewer.isEnabled,
           let finder = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder") {
            NSWorkspace.shared.open([entry.url.deletingLastPathComponent()], withApplicationAt: finder, configuration: NSWorkspace.OpenConfiguration())
            return
        }
        #endif
        NSWorkspace.shared.activateFileViewerSelecting([entry.url])
    }

    @objc func extractText(_ sender: Any?) {
        let entries = commandEntries(sender)
        guard !session.blocksInteraction, Self.canExtractText(entries) else { return }
        onExtractText?(entries[0].url)
    }
    private(set) var sharingTask: Task<Void, Never>?
    @objc func shareFiles(_ sender: Any?) {
        let urls = commandEntries(sender).map(\.url)
        guard !session.blocksInteraction, FileSharingController.supports(urls) else { return }
        let item = clickedEntryIndex ?? selectedEntryIndex
        var view = fileListView
        var rowRect: NSRect = .zero
        if let item {
            if viewMode == .details { rowRect = row(forEntry: item).map { table.rect(ofRow: $0) } ?? .zero }
            else { rowRect = gridIndex(forEntry: item).flatMap { grid.frame(of: $0) } ?? .zero }
        }
        if fromTree(sender) {
            // From the tree, the sharing menu points at the folder's row there.
            let outline = tree.outline
            let treeRow = (sender as? NSMenuItem)?.menu === treeMenu && outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
            view = outline
            rowRect = treeRow >= 0 ? outline.rect(ofRow: treeRow) : .zero
        }
        let anchor = rowRect.intersection(view.visibleRect)
        sharingTask?.cancel()
        sharingTask = Task {
            do {
                try await fileSharing.share(urls, relativeTo: anchor.isEmpty ? view.visibleRect : anchor, of: view)
            } catch is CancellationError {
                return
            } catch {
                errorLabel.stringValue = L10n.text("share.unavailable")
                errorLabel.toolTip = errorLabel.stringValue
                errorLabel.isHidden = false
            }
        }
    }

    @objc func pasteFiles(_ sender: Any?) {
        if let destination = pasteDestination(sender) { FileCommands.shared.claim(self); FileCommands.shared.paste(into: destination) }
    }
    @objc func moveFilesHere(_ sender: Any?) {
        if let destination = pasteDestination(sender) { FileCommands.shared.claim(self); FileCommands.shared.paste(into: destination, move: true) }
    }
    @objc func undoFileOperation(_ sender: Any?) { FileCommands.shared.claim(self); FileCommands.shared.undo() }
    @objc private func completedTableClick() { table.completedClick() }

    /// The name cell of an item (its index in `visibleEntries`), in the list or the grid.
    private func nameCell(forEntry item: Int, make: Bool = true) -> FileNameCell? {
        guard viewMode == .details else { return gridIndex(forEntry: item).flatMap { grid.nameCell(at: $0) } }
        let column = table.column(withIdentifier: NSUserInterfaceItemIdentifier("name"))
        guard column >= 0, let row = row(forEntry: item), row < table.numberOfRows else { return nil }
        return table.view(atColumn: column, row: row, makeIfNecessary: make) as? FileNameCell
    }

    /// A slow second click on the name of the only selected item renames it where it is. The
    /// point is in the coordinates of the list that was clicked: the table or the grid.
    private func renameCandidate(at point: NSPoint, item clicked: Int? = nil) -> (() -> Void)? {
        guard let item = clicked ?? entryIndex(forRow: table.row(at: point)), selectedEntryIndexes == IndexSet(integer: item),
              table.numberOfSelectedRows == 1, let cell = nameCell(forEntry: item),
              visibleEntries[item].url.isFileURL, !listHoldsPlace([visibleEntries[item]]) else { return nil }
        let label = cell.label
        var textRect = label.bounds
        textRect.size.width = min(textRect.width, label.intrinsicContentSize.width)
        if label.alignment == .center { textRect.origin.x = (label.bounds.width - textRect.width) / 2 }
        guard textRect.contains(label.convert(point, from: fileListView)) else { return nil }
        let entry = visibleEntries[item]
        let tabID = workspace.activeID
        return { [weak self] in
            guard let self, self.workspace.activeID == tabID, self.window?.isKeyWindow == true,
                  self.acceptsFileListCommands, self.window?.attachedSheet == nil,
                  !self.session.blocksInteraction,
                  self.selectedPaths() == [entry.id] else { return }
            self.beginInlineRename(entry)
        }
    }

    /// F2: the name of the selected item becomes editable where it is, as in Windows. What cannot
    /// be edited in the list goes to the rename dialog.
    private func renameSelectionInPlace() {
        guard table.numberOfSelectedRows == 1, let item = selectedEntryIndex, visibleEntries[item].url.isFileURL,
              !listHoldsPlace([visibleEntries[item]]), window?.attachedSheet == nil, !session.blocksInteraction else { renameFile(nil); return }
        reveal(item)
        fileListView.layoutSubtreeIfNeeded()
        guard nameCell(forEntry: item) != nil else { renameFile(nil); return }
        endInlineRename()
        beginInlineRename(visibleEntries[item])
    }

    private func beginInlineRename(_ entry: FileEntry) {
        let field = NSTextField(string: entry.name)
        field.font = ExplorerStyle.font(.files)
        field.usesSingleLineMode = true
        field.setAccessibilityLabel(L10n.text("dialog.name"))
        field.delegate = self
        inlineRename = (entry, field)
        activeScroll.contentView.addSubview(field)
        positionRenameField()
        guard inlineRename != nil, window?.makeFirstResponder(field) == true else { endInlineRename(); return }
        let stem = entry.isDirectory ? entry.name : (entry.name as NSString).deletingPathExtension
        (field.currentEditor() as? NSTextView)?.setSelectedRange(NSRange(location: 0, length: (stem as NSString).length))
    }

    private func positionRenameField() {
        guard let edit = inlineRename else { return }
        guard table.numberOfSelectedRows == 1, let item = selectedEntryIndex,
              visibleEntries[item].id == edit.entry.id, let cell = nameCell(forEntry: item) else { endInlineRename(); return }
        cell.label.isHidden = true
        edit.field.alignment = cell.label.alignment
        edit.field.frame = cell.label.convert(cell.label.bounds, to: activeScroll.contentView).insetBy(dx: -2, dy: -2)
    }

    private func endInlineRename() {
        table.cancelRenameClick()
        grid.cancelRenameClick()
        guard let edit = inlineRename else { return }
        inlineRename = nil
        inlineRenameIsNewFolder = false
        edit.field.delegate = nil
        edit.field.abortEditing()
        edit.field.removeFromSuperview()
        if let item = visibleEntries.firstIndex(where: { $0.id == edit.entry.id }) { nameCell(forEntry: item, make: false)?.label.isHidden = false }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        if control === address {
            if command == #selector(NSResponder.cancelOperation(_:)), !textView.hasMarkedText() {
                addressSuggestions.dismiss()
                let currentAddress = CloudAccounts.shared.address(for: deniedFolder ?? session.history.current.url)
                address.stringValue = currentAddress
                textView.string = currentAddress
                textView.selectAll(nil)
                return true
            }
            return addressSuggestions.handle(command, editor: textView) { path in
                textView.insertText(path, replacementRange: NSRange(location: 0, length: (textView.string as NSString).length))
            }
        }
        guard let edit = inlineRename, control === edit.field, !textView.hasMarkedText() else { return false }
        let confirm = command == #selector(NSResponder.insertNewline(_:))
        guard confirm || command == #selector(NSResponder.cancelOperation(_:)) else { return false }
        let name = textView.string
        let newFolder = inlineRenameIsNewFolder
        endInlineRename()
        window?.makeFirstResponder(fileListView)
        if confirm, name != edit.entry.name { FileCommands.shared.claim(self); FileCommands.shared.rename(edit.entry, to: name) }
        else if !confirm, newFolder, edit.entry.isDirectory { FileCommands.shared.discardNewFolder(edit.entry.url) }
        return true
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        if notification.object as? NSTextField === address { addressSuggestions.dismiss() }
        if let field = inlineRename?.field, notification.object as? NSTextField === field { endInlineRename() }
    }

    @objc func renameFile(_ sender: Any?) {
        let entries = changeableEntries(sender)
        if entries.count > 1 {
            guard entries.allSatisfy({ $0.url.isFileURL }), Self.oneFolder(entries), !session.blocksInteraction else { NSSound.beep(); return }
            FileCommands.shared.claim(self); FileCommands.shared.renameBatch(entries)
            return
        }
        if let entry = entries.first { FileCommands.shared.claim(self); FileCommands.shared.rename(entry) }
    }
    static func oneFolder(_ entries: [FileEntry]) -> Bool {
        Set(entries.map { $0.url.deletingLastPathComponent().standardizedFileURL.path }).count == 1
    }
    @objc func newFolder(_ sender: Any?) {
        if let folder = newItemFolder(sender) {
            showForNewItem(folder)
            FileCommands.shared.claim(self); FileCommands.shared.newFolder(in: folder)
            return
        }
        if deniedFolder == nil { FileCommands.shared.claim(self); FileCommands.shared.newFolder(in: session.history.current.url) }
    }
    /// New › Text file, PNG image, JPEG image, Markdown file (the item's identifier names the kind).
    @objc func newFileFromTemplate(_ sender: Any?) {
        guard let raw = (sender as? NSMenuItem)?.identifier?.rawValue,
              let template = NewFileTemplate(rawValue: String(raw.dropFirst("explorer.new.".count))) else { return }
        if let folder = newItemFolder(sender) {
            showForNewItem(folder)
            FileCommands.shared.claim(self); FileCommands.shared.newFile(template, in: folder)
            return
        }
        guard deniedFolder == nil else { return }
        FileCommands.shared.claim(self); FileCommands.shared.newFile(template, in: session.history.current.url)
    }

    /// The folder a New item of the tree's menu creates in (the folder clicked there); nil for the
    /// New button and the list's menu, which create in the folder the list shows.
    private func newItemFolder(_ sender: Any?) -> URL? { (sender as? NSMenuItem)?.representedObject as? URL }

    /// The list goes to the tree's folder first: the new item is then selected there with its
    /// name open for editing, as when it is made in the folder the list shows.
    private func showForNewItem(_ folder: URL) {
        if session.history.current.url.explorerIdentity != folder.explorerIdentity { navigate(.visit(folder)) }
    }

    /// "New ›": a folder first, as in Windows 11, then the kinds of file (only in a folder of this
    /// Mac). `folder` is the tree's folder; nil creates in the folder the list shows.
    func newSubmenuItem(in folder: URL? = nil) -> NSMenuItem {
        let submenu = NSMenu(title: L10n.text("command.new"))
        let entry = submenu.addItem(withTitle: L10n.text("command.new_folder"), action: #selector(newFolder(_:)), keyEquivalent: "")
        entry.target = self
        entry.identifier = NSUserInterfaceItemIdentifier("explorer.new.folder")
        entry.image = ExplorerStyle.symbol("folder.badge.plus", description: entry.title)
        if (folder ?? session.history.current.url).isFileURL { addNewFileItems(to: submenu) }
        if let folder { for item in submenu.items { item.representedObject = folder } }
        let new = NSMenuItem(title: L10n.text("command.new"), action: nil, keyEquivalent: "")
        new.identifier = NSUserInterfaceItemIdentifier(folder == nil ? "explorer.context.new" : "explorer.tree.new")
        new.image = ExplorerStyle.symbol("doc.badge.plus", description: new.title)
        new.submenu = submenu
        ExplorerStyle.configureMenu(submenu)
        return new
    }
    /// The four New file items, for the New button and the list's context menu.
    func addNewFileItems(to menu: NSMenu) {
        let icons: [NewFileTemplate: String] = [.text: "doc.text", .png: "photo", .jpeg: "photo", .markdown: "doc.richtext"]
        for template in NewFileTemplate.allCases {
            let entry = menu.addItem(withTitle: L10n.text(template.localizationKey), action: #selector(newFileFromTemplate(_:)), keyEquivalent: "")
            entry.target = self
            entry.identifier = NSUserInterfaceItemIdentifier("explorer.new." + template.rawValue)
            entry.image = ExplorerStyle.symbol(icons[template] ?? "doc", description: entry.title)
        }
    }

    /// New Folder made `url`: once the list shows it, it is selected with its name open for editing,
    /// as in Windows. Enter keeps the name typed; Escape cancels the creation (see discardNewFolder).
    func folderCreated(_ url: URL) {
        pendingFolderRename = (url.explorerIdentity, workspace.activeID, url.explorerParent.explorerIdentity, Date().addingTimeInterval(10))
    }

    /// The file commands finished: a rename typed now is no longer refused for being busy.
    func commandsBecameIdle() { beginPendingFolderRename() }

    private func beginPendingFolderRename() {
        guard let pending = pendingFolderRename else { return }
        // Made from the tree's menu, the list may still be on its way to the new item's folder.
        if pending.until > Date(), session.isLoading { return }
        guard pending.until > Date(), pending.tab == workspace.activeID,
              session.history.current.url.explorerIdentity == pending.parent else { pendingFolderRename = nil; return }
        // Not listed yet (the folder is read again after the operation), or the command not over
        // (a name typed then would be refused): the next drawing of the list, or the end of the
        // command, tries again.
        guard !session.blocksInteraction, window?.attachedSheet == nil else { return }
        guard let item = visibleEntries.firstIndex(where: { $0.id == pending.id }) else {
            // Hidden by the filter: it is not opened later, out of the blue.
            if !filter.stringValue.isEmpty, session.entries.contains(where: { $0.id == pending.id }) { pendingFolderRename = nil }
            return
        }
        pendingFolderRename = nil
        if selectedEntryIndexes != IndexSet(integer: item) || table.numberOfSelectedRows != 1 { selectEntries(IndexSet(integer: item)) }
        reveal(item)
        fileListView.layoutSubtreeIfNeeded()
        // As F2: what cannot be edited in the row goes to the rename dialog.
        guard nameCell(forEntry: item) != nil else { renameFile(nil); return }
        endInlineRename()
        beginInlineRename(visibleEntries[item])
        inlineRenameIsNewFolder = inlineRename?.entry.id == pending.id
    }
    @objc func toggleMacroRecording(_ sender: Any?) { MacroCommands.shared.toggleRecording(in: window) }

    /// The Record button shows what a click will do; the subtitle of the window says what is under way.
    @objc func macrosChanged(_ notification: Notification? = nil) { updateMacroControls() }
    private func updateMacroControls() {
        let macros = MacroCommands.shared
        let recording = macros.isRecording
        let title = L10n.text(recording ? "macro.stop_recording" : "macro.record")
        macroRecordButton.image = PremiumIcons.image(recording ? .macroStop : .macroRecord, side: 20, description: title)
        macroRecordButton.toolTip = title
        macroRecordButton.setAccessibilityLabel(title)
        macroRecordButton.isEnabled = macros.playingID == nil
        let playing = macros.playingID.flatMap { macros.library.macro($0) }
        let run = playing.map { L10n.format("macro.stop_playing", $0.name) }
            ?? macros.library.current.map { L10n.format("macro.run_named", $0.name) } ?? L10n.text("macro.run")
        macroRunButton.image = PremiumIcons.image(playing == nil ? .macroPlay : .macroStop, side: 20, description: run)
        macroRunButton.toolTip = run
        macroRunButton.setAccessibilityLabel(run)
        macroRunButton.isEnabled = !recording
        if recording { window?.subtitle = L10n.format("macro.recording", L10n.current.number(macros.recordedCount)) }
        else if let id = macros.playingID { window?.subtitle = L10n.format("macro.playing", macros.library.macro(id)?.name ?? "") }
        else { window?.subtitle = "" }
    }

    @objc func trashFiles(_ sender: Any?) { FileCommands.shared.claim(self); FileCommands.shared.trash(changeableEntries(sender)) }
    @objc func compressFiles(_ sender: Any?) {
        let entries = changeableEntries(sender)
        // A folder of the tree, or of the favorites or the recent folders open in the list, is
        // compressed next to itself, not inside the place open in the list.
        let destination = fromTree(sender) || !locationHoldsItems ? entries.first?.url.deletingLastPathComponent() : session.history.current.url
        if let destination { FileCommands.shared.claim(self); FileCommands.shared.compress(entries, in: destination) }
    }
    @objc func extractFile(_ sender: Any?) { if let entry = commandEntries(sender).first {
        // Beside the list's folder, as always; for a ZIP of the tree, or seen from inside one, beside itself.
        let here = session.history.current.url
        FileCommands.shared.claim(self)
        FileCommands.shared.extract(entry, in: fromTree(sender) || !here.isFileURL ? entry.url.deletingLastPathComponent() : here)
    } }
    @objc func properties(_ sender: Any?) {
        let entries = commandEntries(sender)
        if entries.count > 1 { FileCommands.shared.claim(self); FileCommands.shared.properties(entries) }
        else if let entry = entries.first { FileCommands.shared.claim(self); FileCommands.shared.properties(entry) }
    }
    @objc func openWith(_ sender: Any?) { FileCommands.shared.openWith(commandEntries(sender)) }
    @objc func openWithApplication(_ sender: NSMenuItem) {
        guard let application = sender.representedObject as? URL else { return }
        let entries = commandEntries(sender)
        guard OpenWithMenu.canOpen(entries) else { return }
        FileCommands.shared.open(entries.map(\.url), withApplicationAt: application)
    }
    @objc func changeDefaultApplication(_ sender: Any?) { FileCommands.shared.openWith(commandEntries(sender), changingDefault: true) }
    /// Takes items that were just deleted out of the lists at once, where they stand; the reading
    /// of the folder that follows confirms it.
    /// A deletion was confirmed and begins. With Options › Select the next item after deleting,
    /// the item after the deleted ones is selected at once, without waiting for them to go, so
    /// that Delete again deletes it while the first deletion still runs. Only while the list
    /// still has exactly those items selected; otherwise the choice of the person stands.
    func deletionStarted(_ ids: Set<String>) {
        deletionsUnderWay.formUnion(ids)
        guard ExplorerStyle.browserPreferences.selectNextAfterDeletion, !ids.isEmpty, selectedPaths() == ids,
              let first = table.selectedRowIndexes.first, let last = table.selectedRowIndexes.last else { return }
        // In rows, so a header between items is passed over.
        let free = { (row: Int) in self.entry(atRow: row).map { !self.deletionsUnderWay.contains($0.id) } ?? false }
        // What stood below; at the end of the list, what stood above.
        guard let row = ((last + 1)..<listRows.count).first(where: free)
                ?? (0..<first).reversed().first(where: free), let item = entryIndex(forRow: row) else { return }
        selectEntries(IndexSet(integer: item))
        reveal(item)
    }
    /// The deletion ended, done or not: what is still in the list may be selected again.
    func deletionEnded(_ ids: Set<String>) { deletionsUnderWay.subtract(ids) }

    func itemsRemoved(_ ids: Set<String>) {
        // A folder deleted from the tree may be the one open in the list, or hold it: the list
        // goes to the folder above it.
        if let gone = Self.ancestor(of: session.history.current.url, among: ids) {
            navigate(.visit(gone.explorerParent))
        }
        for tab in workspace.tabs where tab.id != workspace.activeID { tab.session.forget(ids) }
        guard session.forget(ids) else { return }
        let removed = IndexSet(visibleEntries.indices.filter { ids.contains(visibleEntries[$0].id) })
        guard !removed.isEmpty else { return }
        let rows = self.rows(forEntries: removed)
        // What stood next to the removed items in the order shown: the next item row below them
        // (across a header, into the next group) and the one above; collapsed items are not rows.
        let below = rows.last.flatMap { last in ((last + 1)..<listRows.count).lazy.compactMap { self.entry(atRow: $0) }.first { !ids.contains($0.id) } }
        let above = rows.first.flatMap { first in (0..<first).reversed().lazy.compactMap { self.entry(atRow: $0) }.first { !ids.contains($0.id) } }
        endInlineRename()
        rendering = true
        let grouped = !listGroups.isEmpty
        visibleEntries.removeAll { ids.contains($0.id) }
        rebuildListRows()
        // With groups, a group left empty takes its header along: the table is read again.
        if grouped || !listGroups.isEmpty { table.reloadData() } else { table.removeRows(at: rows, withAnimation: []) }
        if viewMode != .details { grid.reloadData(); syncGridSelection() }
        rendering = false
        if table.selectedRow < 0, !rows.isEmpty {
            deletionAnchor = (below: below?.id, above: above?.id, folder: session.history.current.url.explorerIdentity)
        }
        message.isHidden = !visibleEntries.isEmpty || session.errorMessage != nil
        updateStatus()
        updatePreviewSelection()
    }

    /// Shows an item's new name at once, in its new place in the order, keeping the scroll; the
    /// reading of the folder that follows confirms it.
    /// Shows a rename before it is carried out, when nothing in the list says it will fail.
    /// False leaves the list as it is, for the outcome to be shown when it comes.
    func showRename(of entry: FileEntry, as name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains(":"), name != entry.name,
              !session.blocksInteraction, session.entries.contains(where: { $0.id == entry.id }),
              !session.entries.contains(where: { $0.id != entry.id && $0.name.compare(name, options: .caseInsensitive) == .orderedSame })
        else { return false }
        itemRenamed(entry, to: name)
        return true
    }

    /// The folder, `url` itself or one above it, whose identity is among `ids`.
    static func ancestor(of url: URL, among ids: Set<String>) -> URL? {
        guard url.explorerLocalItem != nil else { return nil }
        var item = url.explorerNormalized
        while !item.explorerIsRoot, item.pathComponents.count > 1 {
            if ids.contains(item.explorerListedIdentity) { return item }
            item = item.explorerParent
        }
        return nil
    }

    func itemRenamed(_ entry: FileEntry, to name: String) {
        // A folder renamed from the tree may be the one open in the list, or hold it: the list
        // follows it to its new name.
        let current = session.history.current.url
        if let old = Self.ancestor(of: current, among: [entry.id]) {
            navigate(.visit(current.explorerRenaming(old, to: name)))
        }
        let renamed = entry.renamed(to: name)
        for tab in workspace.tabs where tab.id != workspace.activeID { tab.session.replace(entry.id, with: renamed) }
        guard !session.blocksInteraction, session.replace(entry.id, with: renamed) else { return }
        endInlineRename()
        var selection = selectedPaths()
        if selection.remove(entry.id) != nil { selection.insert(renamed.id) }
        let scroll = listOffset
        rebuildRows(selection: selection, scroll: scroll == 0 ? nil : scroll)
        if let item = visibleEntries.firstIndex(where: { $0.id == renamed.id }) { reveal(item) }
        updatePreviewSelection()
    }

    /// An operation started in another window changed these folders: the tabs showing them read
    /// them again, and the tree and the Trash window catch up.
    func foldersChanged(_ directories: Set<String>) {
        if trashBrowser?.window?.isVisible == true { trashBrowser?.refresh() }
        tree.refresh()
        for tab in workspace.tabs where !tab.pendingInitialLoad && !tab.session.isLoading &&
            directories.contains(tab.session.history.current.url.explorerIdentity) {
            tab.session.navigate(.reload)
        }
    }

    func operationFinished(urls: [URL], tabID: UUID?, refreshing directories: Set<String> = []) {
        if trashBrowser?.window?.isVisible == true { trashBrowser?.refresh() }
        tree.refresh()
        // The folder open in the list may have been moved away (cut from the tree and pasted
        // elsewhere, an undo): the list goes to the nearest folder above it that is still there.
        // Asked away from the main thread: a network volume that stopped answering must not hold
        // the window back.
        let shown = session.history.current.url
        if let open = shown.explorerLocalItem {
            let tabID = workspace.activeID
            Task { [weak self] in
                let above = await Task.detached(priority: .userInitiated) { () -> URL? in
                    guard !FileManager.default.fileExists(atPath: open.path) else {
                        // Inside a ZIP, the folder open may be gone with the ZIP still there (an undo).
                        guard let inside = ArchiveLocation.parse(shown), !inside.key.isEmpty else { return nil }
                        return await ArchiveFileSystem.nearestFolder(to: inside).flatMap { $0.explorerIdentity == shown.explorerIdentity ? nil : $0 }
                    }
                    var above = open.standardizedFileURL.deletingLastPathComponent()
                    while above.pathComponents.count > 1, !FileManager.default.fileExists(atPath: above.path) { above.deleteLastPathComponent() }
                    return above
                }.value
                guard let self, let above, self.workspace.activeID == tabID,
                      self.session.history.current.url.explorerIdentity == shown.explorerIdentity else { return }
                self.navigate(.visit(above))
            }
        }
        for tab in workspace.tabs where tab.id != workspace.activeID && !tab.pendingInitialLoad &&
            directories.contains(tab.session.history.current.url.explorerIdentity) && !tab.session.isLoading {
            tab.session.navigate(.reload)
        }
        if !directories.isEmpty {
            guard directories.contains(session.history.current.url.explorerIdentity), !session.blocksInteraction else { return }
        } else if workspace.activeID != tabID { return }
        if !session.blocksInteraction { rememberView() }
        let location = session.history.current.url
        let selected = urls.compactMap { url -> URL? in
            if url.isFileURL, location.isFileURL {
                // By path: a folder URL may or may not end in a slash.
                guard url.explorerParent.resolvingSymlinksInPath().standardizedFileURL.path == location.resolvingSymlinksInPath().standardizedFileURL.path else { return nil }
                return location.appendingPathComponent(url.lastPathComponent)
            }
            return url.explorerParent.explorerIdentity == location.explorerIdentity ? url : nil
        }
        // With nothing new to select and show (an item sent to the Trash, say), the folder is
        // read again without blocking the list or moving it; in a large folder a blocking reload
        // greys the whole list out for seconds.
        guard !selected.isEmpty else { session.refreshKeepingView(); return }
        // Already in the list (a rename shown at once): select it where it is, no blocking reload.
        let listed = Set(session.entries.map(\.id)), wanted = Set(selected.map(\.explorerIdentity))
        if wanted.isSubset(of: listed), !session.blocksInteraction {
            let items = IndexSet(visibleEntries.indices.filter { wanted.contains(visibleEntries[$0].id) })
            if let first = items.first { selectEntries(items); reveal(first) }
            // The reading that follows restores the remembered selection: remember the new one, or
            // the items selected before the operation would come back (a copy the watcher listed first).
            session.remember(selection: wanted, scrollOffset: listOffset)
            session.refreshKeepingView()
            beginPendingFolderRename()
            return
        }
        session.remember(selection: Set(selected.map(\.explorerIdentity)), scrollOffset: 0)
        session.navigate(.reload)
    }
    func copyAddressText(_ editor: NSTextView) {
        if editor.selectedRange().length > 0 {
            editor.copy(nil)
        } else if !editor.string.isEmpty {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(editor.string, forType: .string)
        }
    }

    @objc func focusAddress(_ sender: Any?) { window?.makeFirstResponder(address); address.selectText(nil) }

    /// Clicking a folder of the trail while the path is being edited is not possible (the trail
    /// is hidden then), so this only ever puts the trail back.

    @objc private func breadcrumbClicked(_ sender: BreadcrumbButton) {
        if let url = sender.destination { navigate(.visit(url)) }
    }

    @objc private func addressSubmitted(_ sender: Any?) {
        addressSuggestions.dismiss()
        if address.stringValue.lowercased().hasPrefix("smb:") {
            systemVolumes.connect(address.stringValue)
            return
        }
        // A group of the tree shows its name in the address: that name, sent as it is, stays there.
        let current = session.history.current.url
        if !locationHoldsItems, address.stringValue == CloudAccounts.shared.address(for: current) {
            navigate(.visit(current))
            window?.makeFirstResponder(fileListView)
            return
        }
        // An sftp:// address of no saved connection: the connection settings, filled in.
        if CloudAccounts.shared.resolve(address.stringValue) == nil, case .sftp(let sftp) = ServerAddress.check(address.stringValue) {
            address.stringValue = CloudAccounts.shared.address(for: current)
            onConnectSFTP?(sftp)
            return
        }
        guard let url = CloudAccounts.shared.resolve(address.stringValue) ?? AddressParser.resolve(address.stringValue, relativeTo: session.history.current.url) else {
            errorLabel.stringValue = L10n.text("error.address")
            errorLabel.isHidden = false
            return
        }
        if ArchiveLocation.resolve(url) != nil {
            navigate(.visit(url))
        } else if let (folder, file) = AddressParser.fileToReveal(url) {
            navigate(.visit(folder), revealing: file)
        } else {
            navigate(.visit(url))
        }
        window?.makeFirstResponder(fileListView)
    }

    @objc func toggleHidden(_ sender: Any?) {
        if !session.blocksInteraction { rememberView() }
        workspace.activeTab?.prepareForUserNavigation()
        session.toggleHidden()
        onSessionChange?()
        ExplorerStyle.browserPreferences.showHidden = session.showHidden
    }

    /// The installed My Suite editor that takes a double click on this file: My Notepad for plain
    /// text. Nil keeps the usual way of opening the file, which for images is the built-in viewer.
    private func suiteEditorApplication(opening entry: FileEntry) -> URL? {
        guard entry.url.isFileURL, !entry.isDirectory, !ProcessInfo.processInfo.arguments.contains("--smoke-test") else { return nil }
        for editor in SuiteEditor.allCases {
            guard let application = NSWorkspace.shared.urlForApplication(withBundleIdentifier: editor.bundleIdentifier) else { continue }
            if editor.opensByDefault(entry.url, documentTypes: SuiteEditor.documentTypes(ofApplicationAt: application)) { return application }
        }
        return nil
    }

    @objc func openSelected(_ sender: Any?) {
        guard !session.blocksInteraction else { return }
        if fromTree(sender) {
            guard let entry = commandEntries(sender).first else { return }
            if entry.isLockedSecureFolder, let vault = entry.secureFolderURL { enterSecureFolder(vault) } else { navigate(.visit(entry.url)) }
            return
        }
        guard let item = (sender is NSMenuItem ? clickedEntryIndex : nil) ?? selectedEntryIndex else { return }
        let entry = visibleEntries[item]
        if entry.isLockedSecureFolder, let vault = entry.secureFolderURL { enterSecureFolder(vault) }
        else if let place = entry.browsingURL { navigate(.visit(place)) }
        else if !entry.url.isFileURL { FileCommands.shared.openRemote(entry) }
        // isAliasFile is true for symbolic links too; a link keeps the usual way (the player gets the folder).
        else if entry.isAlias && !entry.isSymbolicLink { openAlias(entry) }
        else if let application = suiteEditorApplication(opening: entry) {
            FileCommands.shared.open([entry.url], withApplicationAt: application)
        }
        else if TextPreviewFile.mayBeTransportStream(entry.url), MediaKind.detect(entry) != nil { openTransportStreamOrSource(entry, among: visibleEntries) }
        else if MediaKind.detect(entry) != nil, let onOpenMedia {
            onOpenMedia(visibleEntries, entry.url)
        }
        else if !NSWorkspace.shared.open(entry.url) {
            errorLabel.stringValue = L10n.format("error.open_file", entry.name)
            errorLabel.isHidden = false
        }
    }

    /// The system takes `.ts` for video, and TypeScript source has that extension too. Which one
    /// this file is takes reading its first bytes, off the main thread: video goes to the viewer,
    /// source to its application. Nothing happens if the person moved on meanwhile.
    private func openTransportStreamOrSource(_ entry: FileEntry, among entries: [FileEntry]) {
        let tabID = workspace.activeID, folder = session.history.current.url.explorerIdentity
        Task { @MainActor [weak self] in
            let video = await Task.detached { TextPreviewFile.isTransportStream(entry.url) }.value
            guard let self, self.workspace.activeID == tabID, self.session.history.current.url.explorerIdentity == folder,
                  !self.session.blocksInteraction else { return }
            if video, let onOpenMedia = self.onOpenMedia { onOpenMedia(entries, entry.url) }
            else if !NSWorkspace.shared.open(entry.url) {
                self.errorLabel.stringValue = L10n.format("error.open_file", entry.name)
                self.errorLabel.isHidden = false
            }
        }
    }

    /// A shortcut opens what it points to: a folder here in the list, a file as if it were opened
    /// itself. Following it can take a while (a network volume), so it is resolved off the main
    /// thread, and nothing happens if the person moved on meanwhile.
    private func openAlias(_ entry: FileEntry) {
        let tabID = workspace.activeID, folder = session.history.current.url.explorerIdentity
        Task { @MainActor [weak self] in
            let target = await Task.detached { FileAlias.resolve(entry.url) }.value
            guard let self, self.workspace.activeID == tabID, self.session.history.current.url.explorerIdentity == folder,
                  !self.session.blocksInteraction else { return }
            switch target {
            case .folder(let url): self.navigate(.visit(url))
            case .file(let url): self.openResolvedFile(url)
            case .broken:
                self.errorLabel.stringValue = L10n.format("error.alias_broken", entry.name)
                self.errorLabel.isHidden = false
            }
        }
    }

    private func openResolvedFile(_ url: URL) {
        let entry = FileEntry(url: url, name: url.lastPathComponent, isDirectory: false)
        if let place = entry.browsingURL { navigate(.visit(place)) }
        else if let application = suiteEditorApplication(opening: entry) { FileCommands.shared.open([url], withApplicationAt: application) }
        else if TextPreviewFile.mayBeTransportStream(url), MediaKind.detect(entry) != nil { openTransportStreamOrSource(entry, among: [entry]) }
        else if MediaKind.detect(entry) != nil, let onOpenMedia { onOpenMedia([entry], url) }
        else if !NSWorkspace.shared.open(url) {
            errorLabel.stringValue = L10n.format("error.open_file", entry.name)
            errorLabel.isHidden = false
        }
    }

    @objc func openSelectedInNewTab(_ sender: Any?) {
        guard !session.blocksInteraction else { return }
        if fromTree(sender) {
            if let place = commandEntries(sender).first?.browsingURL { addTab(at: place) }
            return
        }
        guard let item = (sender is NSMenuItem ? clickedEntryIndex : nil) ?? selectedEntryIndex, let place = visibleEntries[item].browsingURL else { return }
        addTab(at: place)
    }

    @discardableResult
    func addTab(at url: URL) -> ExplorerTab {
        if !session.blocksInteraction { rememberView() }
        let preferences = ExplorerStyle.browserPreferences
        return workspace.addTab(at: url, sortKey: preferences.sortKey, sortAscending: preferences.sortAscending, showHidden: preferences.showHidden)
    }

    func openConnectedBucket(_ url: URL) {
        guard let id = RemoteLocation.parse(url)?.connectionID else { addTab(at: url); return }
        func belongs(_ tab: ExplorerTab) -> Bool {
            RemoteLocation.parse(tab.session.history.current.url)?.connectionID == id
        }
        if let current = workspace.activeTab, belongs(current) { window?.makeKeyAndOrderFront(nil); return }
        if let existing = workspace.tabs.first(where: belongs) { selectTab(id: existing.id) }
        else { addTab(at: url) }
        window?.makeKeyAndOrderFront(nil)
    }

    private func promptToDisconnect(_ id: UUID) {
        guard let window, let connection = CloudAccounts.shared.connections.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = L10n.format("cloud.disconnect_prompt", connection.name)
        alert.informativeText = L10n.text("cloud.disconnect_help")
        alert.addButton(withTitle: L10n.text("dialog.cancel"))
        alert.addButton(withTitle: L10n.text("volume.disconnect"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn, let self else { return }
            guard !FileCommands.shared.isBusy else {
                SearchTagEditor.showError(L10n.text("trash.busy"), owner: window)
                return
            }
            do {
                try CloudAccounts.shared.remove(id)
                let affected = self.workspace.tabs.filter { RemoteLocation.parse($0.session.history.current.url)?.connectionID == id }
                if !affected.isEmpty && affected.count == self.workspace.tabs.count {
                    self.addTab(at: self.sidebarHome ?? RealHome.url)
                }
                for tab in affected { self.closeTab(id: tab.id) }
                for tab in self.workspace.tabs { tab.session.forgetCloudHistory(id) }
                self.refresh(nil)
            } catch {
                SearchTagEditor.showError(L10n.text("cloud.error.io"), owner: window)
            }
        }
    }

    func selectTab(id: UUID) {
        if !session.blocksInteraction { rememberView() }
        workspace.select(id)
        window?.makeFirstResponder(fileListView)
    }

    func closeTab(id: UUID) {
        if !session.blocksInteraction { rememberView() }
        workspace.close(id)
    }

    @objc func newTab(_ sender: Any?) { addTab(at: session.history.current.url) }
    @objc func closeCurrentTab(_ sender: Any?) {
        if let id = workspace.activeID { closeTab(id: id) }
    }

    func cycleTab(backwards: Bool = false) {
        if !session.blocksInteraction { rememberView() }
        workspace.selectNext(backwards: backwards)
        window?.makeFirstResponder(fileListView)
    }

    var activeTabIsVisible: Bool {
        guard let index = workspace.tabs.firstIndex(where: { $0.id == workspace.activeID }),
              tabStrip.arrangedSubviews.indices.contains(index) else { return false }
        let view = tabStrip.arrangedSubviews[index]
        return view.visibleRect.width >= view.bounds.width - 1
    }

    var sidebarWidth: CGFloat {
        get { split.subviews.first?.frame.width ?? 230 }
        set { split.setPosition(newValue, ofDividerAt: 0) }
    }

    @objc private func tabSelected(_ sender: TabActionButton) {
        if let id = sender.tabID { selectTab(id: id) }
    }

    @objc private func tabClosed(_ sender: TabActionButton) {
        if let id = sender.tabID { closeTab(id: id) }
    }

    private func renderTabs() {
        for view in tabStrip.arrangedSubviews { tabStrip.removeArrangedSubview(view); view.removeFromSuperview() }
        var selectedSurface: NSView?
        for tab in workspace.tabs {
            var url = tab.session.history.current.url
            #if APP_STORE
            if let denied = deniedFolders[tab.id] { url = denied }
            #endif
            let title = url.isFileURL ? (url.path == "/" ? L10n.text("tree.computer") : SyncedFolders.title(for: url) ?? url.lastPathComponent) : CloudAccounts.shared.title(for: url)
            let select = TabActionButton(title: title, target: self, action: #selector(tabSelected))
            select.tabID = tab.id; select.isBordered = false
            select.lineBreakMode = .byTruncatingMiddle
            select.alignment = .left
            select.font = ExplorerStyle.font(.bars)
            let group = FolderShortcutGroup(url: url)
            let symbol = tab.session.isLoading ? "clock" : url.isFileURL ? "folder" : ArchiveLocation.parse(url) != nil ? "doc.zipper" : group == .favorites ? "star" : group == .recents ? "clock.arrow.circlepath" : "cloud"
            select.image = ExplorerStyle.symbol(symbol, description: group?.title ?? L10n.text("kind.folder"))
            select.imagePosition = .imageLeading
            select.toolTip = CloudAccounts.shared.address(for: url)
            select.setAccessibilityLabel(L10n.format(tab.id == workspace.activeID ? "tab.selected_accessibility" : "tab.accessibility", title))
            let close = TabActionButton(image: ExplorerStyle.symbol("xmark", description: L10n.text("command.close_tab"))!, target: self, action: #selector(tabClosed))
            close.tabID = tab.id; close.isBordered = false
            close.setAccessibilityLabel(L10n.format("tab.close_accessibility", title))
            close.widthAnchor.constraint(equalToConstant: 24).isActive = true
            let row = ExplorerStyle.stack([select, close], spacing: 6)
            let surface = TabSurface()
            surface.tabID = tab.id
            surface.registerForDraggedTypes(FileClipboard.dragTypes)
            surface.onDragHover = { [weak self] id in self?.springHoverTab(id) }
            surface.selected = tab.id == workspace.activeID
            if surface.selected { selectedSurface = surface }
            row.translatesAutoresizingMaskIntoConstraints = false
            surface.addSubview(row)
            NSLayoutConstraint.activate([
                surface.widthAnchor.constraint(equalToConstant: 210),
                surface.heightAnchor.constraint(equalToConstant: 32 + max(0, ExplorerStyle.preferences.fontSize(for: .bars) - 12)),
                row.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 10),
                row.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -6),
                row.centerYAnchor.constraint(equalTo: surface.centerYAnchor)
            ])
            tabStrip.addArrangedSubview(surface)
        }
        tabStrip.addArrangedSubview(newTabButton)
        let spacer = NSView(); spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tabStrip.addArrangedSubview(spacer)
        window?.contentView?.layoutSubtreeIfNeeded()
        if let selectedSurface { selectedSurface.scrollToVisible(selectedSurface.bounds) }
    }

    @objc func copyPath(_ sender: Any?) {
        guard !session.blocksInteraction else { return }
        if fromTree(sender) {
            let paths = commandEntries(sender).map { CloudAccounts.shared.address(for: $0.url) }
            guard !paths.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
            return
        }
        var indexes = selectedEntryIndexes
        if sender is NSMenuItem, let clicked = clickedEntryIndex, !indexes.contains(clicked) {
            indexes = IndexSet(integer: clicked)
        }
        let paths = indexes.map { CloudAccounts.shared.address(for: visibleEntries[$0].url) }
        guard !paths.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
    }

    @objc func focusFilter(_ sender: Any?) {
        guard filter.isEnabled, window?.attachedSheet == nil, NSApp.modalWindow == nil,
              (window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
        window?.makeFirstResponder(filter)
        filter.selectText(nil)
    }

    private func installKeyboardNavigation() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            guard self.workspace.activeTab != nil else { return event }
            self.table.cancelRenameClick()
            self.grid.cancelRenameClick()
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            let key = event.charactersIgnoringModifiers?.lowercased()
            if (flags == .control || flags == [.control, .shift]),
               self.window?.attachedSheet == nil, NSApp.modalWindow == nil,
               (self.window?.firstResponder as? NSTextView)?.hasMarkedText() != true {
                if key == "+" || key == "=" {
                    ExplorerStyle.preferences.adjustAllFontSizes(by: 1); return nil
                }
                if key == "-" {
                    ExplorerStyle.preferences.adjustAllFontSizes(by: -1); return nil
                }
            }
            if flags == .command || flags == .control {
                if key == "t" { self.newTab(nil); return nil }
                if key == "w" { self.closeCurrentTab(nil); return nil }
            }
            if event.keyCode == 48 && (flags == .control || flags == [.control, .shift]) {
                self.cycleTab(backwards: flags.contains(.shift)); return nil
            }
            if (flags == .command || flags == .control) && key == "l" { self.focusAddress(nil); return nil }
            let editor = self.window?.firstResponder as? NSTextView
            let searchShortcut = ((flags == .command || flags == .control) && key == "f")
                || (event.keyCode == 99 && flags.isEmpty) // F3
            let browserFieldEditor = editor?.delegate as? NSTextField === self.address
                || editor?.delegate as? NSTextField === self.filter
            if searchShortcut, self.filter.isEnabled, self.window?.attachedSheet == nil, NSApp.modalWindow == nil,
               editor?.hasMarkedText() != true,
               editor == nil || (browserFieldEditor && flags != .control) {
                self.focusFilter(nil)
                return nil
            }
            // The Windows editing keys with Control are the same in every text field of the
            // application (ControlEditingKeys). Here only what is particular to the address bar:
            // copying with nothing selected copies the whole path.
            if let editor, !editor.hasMarkedText(), self.window?.attachedSheet == nil, NSApp.modalWindow == nil {
                if editor === self.address.currentEditor(), flags == .control || flags == .command, key == "c",
                   editor.selectedRange().length == 0 {
                    self.copyAddressText(editor); return nil
                }
                if ControlEditingKeys.handle(event) { return nil }
            }
            // Leave other editing commands, including input-method composition, to AppKit.
            if editor != nil { return event }
            if flags == [.command, .option] && key == "v" {
                if self.acceptsFileCommands { self.moveFilesHere(nil) }
                return nil
            }
            if flags == .command || flags == .control {
                if key == "z" { FileCommands.shared.claim(self); FileCommands.shared.undo(); return nil }
                if key == "c" { if self.acceptsFileCommands { self.copyFiles(nil) }; return nil }
                if key == "x" { if self.acceptsFileCommands { self.cutFiles(nil) }; return nil }
                if key == "v" { if self.acceptsFileCommands { self.pasteFiles(nil) }; return nil }
            }
            // Shift and a key of the number row runs that macro (1 to 9, 0 for the 10th) on the
            // items selected in the list; by the key, not the symbol, which depends on the layout.
            // Not while a name is being typed to select an item ("!" may be part of it), nor while a
            // macro records (the key is recorded) or plays (its own keys never start another).
            if flags == .shift, let number = MacroCommands.number(forKeyCode: event.keyCode),
               self.acceptsFileListCommands, self.window?.attachedSheet == nil, MacroCommands.shared.state == .idle,
               !(self.viewMode == .details ? self.table.isTypingName : self.grid.isTypingName) {
                if self.selectedListEntries.isEmpty || !MacroCommands.shared.playNumber(number) { NSSound.beep() }
                return nil
            }
            // After a deletion nothing is selected; the arrows go on from where the item was,
            // not from the top of the list: down takes what stood below it, up what stood above.
            // In the grids the items also follow one another sideways: right goes on like down.
            let onward = event.keyCode == 125 || (self.viewMode != .details && event.keyCode == 124)
            let backward = event.keyCode == 126 || (self.viewMode != .details && event.keyCode == 123)
            if flags.isEmpty, onward || backward, self.acceptsFileListCommands,
               self.table.selectedRow < 0, let anchor = self.deletionAnchor {
                self.deletionAnchor = nil
                let wanted = onward ? (anchor.below ?? anchor.above) : (anchor.above ?? anchor.below)
                if anchor.folder == self.session.history.current.url.explorerIdentity, let wanted,
                   let item = self.visibleEntries.firstIndex(where: { $0.id == wanted }) {
                    self.selectEntries(IndexSet(integer: item))
                    self.reveal(item)
                    return nil
                }
            }
            if event.keyCode == 120 && flags.isEmpty {
                if self.treeHasFocus { self.renameFile(nil) }
                else if self.acceptsFileListCommands { self.renameSelectionInPlace() }
                return nil
            }
            if event.keyCode == 117 && flags.isEmpty {
                if self.acceptsFileCommands { self.trashFiles(nil) }
                return nil
            }
            if flags == .option {
                switch event.keyCode {
                case 123: self.goBack(nil); return nil
                case 124: self.goForward(nil); return nil
                case 126: self.goUp(nil); return nil
                default: break
                }
            }
            if event.keyCode == 96 && flags.isEmpty { self.refresh(nil); return nil }
            // The Control shortcuts for what the menus offer with Command: new folder, refresh
            // and, with Option+Return, the properties of the selection.
            if flags == [.control, .shift], key == "n" {
                if !self.session.blocksInteraction { self.newFolder(nil) }
                return nil
            }
            if flags == .control, key == "r" { self.refresh(nil); return nil }
            if flags == .option, event.keyCode == 36 || event.keyCode == 76 {
                if self.acceptsFileCommands { self.properties(nil) }
                return nil
            }
            // Command+A too: the App Shortcuts of the system can take it away from the menu.
            if (flags == .control || flags == .command) && key == "a" {
                if self.acceptsFileListCommands { self.table.selectAll(nil) }
                return nil
            }
            return event
        }
    }

    #if !APP_STORE
    @objc private func protectFolder(_ sender: NSMenuItem) {
        if let url = changeableEntries(sender).first?.url { secureFolders?.protect(url) }
    }

    @objc private func unlockVault(_ sender: NSMenuItem) {
        if let url = commandEntries(sender).first?.secureFolderURL { enterSecureFolder(url) }
    }

    @objc private func lockVault(_ sender: NSMenuItem) {
        if let url = commandEntries(sender).first?.secureFolderURL { secureFolders?.lock(url) }
    }

    @objc private func resetVault(_ sender: NSMenuItem) {
        if let url = commandEntries(sender).first?.secureFolderURL { secureFolders?.reset(url) }
    }
    #endif

    /// The Trash window, as opened from the tree.
    @discardableResult
    func showTrash() -> TrashBrowserController {
        let browser = trashBrowser ?? TrashBrowserController()
        trashBrowser = browser
        browser.showWindow(nil)
        browser.refresh()
        return browser
    }

    /// Protected folders are about to be locked (`roots`: the folders they are open as). What
    /// shows their content lets go; a tab that was inside goes to the folder above, where the
    /// protected folder gets selected once it is locked, and Back and Forward skip the places inside.
    func concealSecureFolders(_ roots: [URL]) {
        searchWindow?.close(); searchWindow = nil
        vaultPresentationGeneration += 1
        // A ZIP open as a folder goes with the protected folder it is in.
        func inside(_ url: URL) -> URL? { url.explorerLocalItem.flatMap { item in roots.first { SecureFolderCommands.contains(item, in: $0) } } }
        for sheet in window?.sheets ?? [] {
            if let url = sheet.representedURL, inside(url) != nil {
                window?.endSheet(sheet, returnCode: .cancel)
            }
        }
        if let review = gitReview, inside(review.repositoryRoot) != nil {
            review.close()
            gitReview = nil
        }
        var moved = false
        for tab in workspace.tabs {
            let history = tab.session.history
            let places = [history.current.url] + (tab.session.loadingURL.map { [$0] } ?? []) + (history.back + history.forward).map(\.url)
            guard let root = places.lazy.compactMap(inside).first else { continue }
            let home = inside(history.current.url) ?? tab.session.loadingURL.flatMap(inside) ?? root
            // Locked, the row is the folder's package; until then, the folder itself.
            let package = SecureFolderMounts.shared.vault(ofMountPoint: home)
                ?? home.deletingLastPathComponent().appendingPathComponent(home.lastPathComponent + ".myexplorervault", isDirectory: true)
            if tab.id == workspace.activeID { endInlineRename(); moved = true }
            if tab.session.leave(where: { inside($0) != nil }, to: home.deletingLastPathComponent(),
                                 selecting: [package.explorerIdentity, home.explorerIdentity]) != nil {
                lockedFolderSelections[tab.id] = package
            }
        }
        if moved {
            window?.makeFirstResponder(fileListView)
            if quickLookPanelIsOurs { QLPreviewPanel.shared().orderOut(nil) }
        }
        contextEntries.removeAll()
        previewPane.closePreview()
        galleryStage.show(nil, name: "", local: false)
        updateGalleryStage()
        tree.conceal(roots)
        // The Trash window watches the Trash of each open folder.
        trashBrowser?.conceal(roots)
    }

    /// Protected folders were opened, locked or renamed: the folders that list them are read
    /// again (one row each: the package while locked, the folder while open), and a tab that left
    /// a folder being locked selects it.
    func secureFoldersChanged() {
        renderVaultLock()
        tree.refresh()
        // The Trash of a protected folder shows while the folder is open.
        if trashBrowser?.window?.isVisible == true { trashBrowser?.refresh() }
        let selections = lockedFolderSelections
        lockedFolderSelections.removeAll()
        for tab in workspace.tabs where !tab.pendingInitialLoad && tab.session.history.current.url.isFileURL {
            if let package = selections[tab.id], SecureFolderMounts.shared.mountPoint(ofVault: package) == nil {
                if tab.id == workspace.activeID { filter.stringValue = "" }
                tab.filterQuery = ""
                tab.session.navigate(.reload, selecting: [package.explorerIdentity])
            } else {
                tab.session.refreshKeepingView()
            }
        }
    }

    /// An open protected folder took a new name: the tabs inside follow it, and their histories
    /// leave the places under the old name.
    func secureFolderRenamed(from old: URL, to new: URL) {
        func renamed(_ url: URL) -> URL? {
            guard SecureFolderCommands.contains(url, in: old, resolving: false) else { return nil }
            return URL(fileURLWithPath: new.path + url.standardizedFileURL.path.dropFirst(old.standardizedFileURL.path.count), isDirectory: true)
        }
        for tab in workspace.tabs {
            let target = renamed(tab.session.history.current.url)
            tab.session.leave(where: { renamed($0) != nil }, to: target ?? new, selecting: [])
        }
    }

    func prepareForLanguageChange() {
        searchWindow?.close(); searchWindow = nil
        trashBrowser?.close(); trashBrowser = nil
        systemVolumes.stop()
        addressSuggestions.dismiss()
        gitReview?.close()
        gitState.stop()
        savePresentation()
        restoringLayout = true // The retired window must not overwrite its replacement.
        previewPane.closePreview()
        sharingTask?.cancel(); sharingTask = nil
        fileSharing.closePicker()
        onClose = nil // Closing a replaced window must not quit the application.
        if !session.blocksInteraction { rememberView() }
        onSessionChange = nil
        workspace.onChange = nil
        workspace.onWillAutoRefresh = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
    }

    func windowDidResignKey(_ notification: Notification) { addressSuggestions.dismiss(); endInlineRename(); grid.redrawSelection() }
    func windowDidBecomeKey(_ notification: Notification) { grid.redrawSelection() }

    /// The first time the window shows, AppKit hands the keyboard to the first control of its
    /// key loop, the address field. Nobody asked for that: the list takes it back, so the
    /// address shows the trail. The key loop itself stays AppKit's, for Tab to walk the controls.
    private var gaveListTheKeyboard = false
    private func addressTookKeyboard() {
        guard !gaveListTheKeyboard else { return }
        gaveListTheKeyboard = true
        let cause = NSApp.currentEvent?.type
        guard cause != .leftMouseDown, cause != .keyDown else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.address.currentEditor() != nil, self.window?.attachedSheet == nil else { return }
            self.window?.makeFirstResponder(self.fileListView)
        }
    }

    func windowWillClose(_ notification: Notification) {
        // The Quick Look panel goes with its window, as in the Finder.
        if quickLookPanelIsOurs { QLPreviewPanel.shared().orderOut(nil) }
        tree.stopNetwork()
        // A drag under way forgets where it began: nothing to put back in a closed window.
        springTrail = nil
        endSpringLoading(dropped: true)
        searchWindow?.close(); searchWindow = nil
        trashBrowser?.close(); trashBrowser = nil
        systemVolumes.stop()
        addressSuggestions.dismiss()
        endInlineRename()
        gitState.stop()
        savePresentation()
        previewPane.closePreview()
        sharingTask?.cancel(); sharingTask = nil
        fileSharing.closePicker()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
        onClose?(workspace.activeTab?.session.history.current.url ?? lastLocation)
    }

    @objc private func showOptions(_ sender: Any?) { onShowOptions?() }

    func restorePresentation(from previous: ExplorerWindowController) {
        restoringLayout = true
        defer { restoringLayout = false; schedulePresentationSave() }
        let editor = previous.window?.firstResponder as? NSTextView
        let textSelection = editor?.selectedRange()
        window?.contentView?.layoutSubtreeIfNeeded()
        split.setPosition(previous.split.subviews.first?.frame.width ?? 230, ofDividerAt: 0)
        previewPaneWidth = previous.previewPaneWidth
        for (index, column) in previous.table.tableColumns.enumerated() {
            let current = table.column(withIdentifier: column.identifier)
            if current >= 0 {
                table.moveColumn(current, toColumn: index)
                table.tableColumns[index].width = column.width
            }
        }
        renderSession()
        if viewMode != .details {
            if previous.viewMode == viewMode { restoreGridOffset(previous.listOffset, selection: nil) }
        } else if previous.viewMode == .details, table.rowHeight != previous.table.rowHeight {
            let offset = previous.fileScroll.contentView.bounds.minY / previous.table.rowHeight * table.rowHeight
            fileScroll.contentView.scroll(to: NSPoint(x: 0, y: max(-fileScroll.contentView.contentInsets.top, offset)))
            fileScroll.reflectScrolledClipView(fileScroll.contentView)
        }
        if editor?.delegate as? NSTextField === previous.address {
            address.stringValue = previous.address.stringValue
            window?.makeFirstResponder(address)
        } else if editor?.delegate as? NSTextField === previous.filter {
            window?.makeFirstResponder(filter)
        } else { window?.makeFirstResponder(fileListView) }
        if let textSelection, let restoredEditor = window?.firstResponder as? NSTextView {
            restoredEditor.setSelectedRange(textSelection)
        }
    }

    /// Renders the application's own content view, without accessing other windows or the desktop.
    func savePreview(to url: URL) throws {
        guard let view = window?.contentView else { return }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return }
        try png.write(to: url)
    }
}

extension ExplorerWindowController: @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { quickLookItems.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        quickLookItems.indices.contains(index) ? quickLookItems[index] as NSURL : nil
    }

    /// Keys pressed while the panel is in front move in the list (arrows) or close it (space).
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        fileListView.keyDown(with: event)
        return true
    }

    /// The panel grows from, and shrinks back to, the item's icon in the list.
    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
        guard let url = item?.previewItemURL, let index = visibleEntries.firstIndex(where: { $0.url == url }),
              let row = row(forEntry: index), viewMode == .details, let window else { return .zero }
        let rect = table.frameOfCell(atColumn: 0, row: row)
        guard table.visibleRect.intersects(rect) else { return .zero }
        let icon = NSRect(x: rect.minX, y: rect.minY, width: min(rect.height, rect.width), height: rect.height)
        return window.convertToScreen(table.convert(icon, to: nil))
    }
}
