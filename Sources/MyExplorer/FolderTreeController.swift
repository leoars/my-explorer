// SPDX-License-Identifier: Apache-2.0
import AppKit
import ExplorerCore
import ExplorerClipboard

@MainActor
final class FolderOutlineView: NSOutlineView {
    var contextMenuForRow: ((Int) -> NSMenu?)?
    var onDragEnded: (() -> Void)?
    private var dragInside = false { didSet { if oldValue && !dragInside { onDragEnded?() } } }
    /// True only while a drag hovers the tree with the button still held, so a missed
    /// end-of-drag event can never leave manual expansion blocked.
    var dragActive: Bool { dragInside && NSEvent.pressedMouseButtons != 0 }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        dragInside = true
        return super.draggingEntered(sender)
    }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        dragInside = false
        super.draggingExited(sender)
    }
    override func draggingEnded(_ sender: any NSDraggingInfo) {
        dragInside = false
        // The method is optional and NSOutlineView does not implement it on every macOS: calling
        // it unchecked ended every drag released over the tree with a crash.
        if NSOutlineView.instancesRespond(to: #selector(NSDraggingDestination.draggingEnded(_:))) {
            super.draggingEnded(sender)
        }
    }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        dragInside = false
        return super.performDragOperation(sender)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        return contextMenuForRow?(row(at: point))
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 109, event.modifierFlags.contains(.shift),
           selectedRow >= 0, let menu = contextMenuForRow?(selectedRow) {
            let rect = rect(ofRow: selectedRow)
            menu.popUp(positioning: nil, at: NSPoint(x: rect.minX + 20, y: rect.maxY), in: self)
        } else { super.keyDown(with: event) }
    }
}

@MainActor
final class FolderNode: NSObject {
    let url: URL
    var title: String
    let symbol: String
    var volume: VolumeMount?
    var savedSearch: ExplorerSavedSearch?
    /// A server of the Network group, or the line saying why it has none.
    var networkServer: NetworkDiscovery.Server?
    var networkStatus: NetworkBrowser.State?
    /// Not a folder: a search, a tag, a server or a status line. Nothing is dropped on it,
    /// dragged from it or kept as a favorite.
    var isVirtual: Bool { savedSearch != nil || networkServer != nil || networkStatus != nil }
    /// A tag of the Tags section: it searches the Mac for the tag (as a search not kept), and a
    /// tag seen on items (not a system colour) can be taken out of the section.
    var tag: FinderTag?
    var isSeenTag = false
    var volumeLink = false
    /// The package of the protected folder this row stands for: the row is the package while
    /// locked (nothing under it, nothing dropped on it), and the folder itself while open.
    var secureFolder: URL?
    var secureFolderOpen = false
    var isLockedSecureFolder: Bool { secureFolder != nil && !secureFolderOpen }
    let isGroup: Bool
    var children: [FolderNode]?
    var loading = false
    var needsRefresh = false
    var failure: DirectoryFailure?
    var request = 0
    var task: Task<Void, Never>?
    var refreshTask: Task<Void, Never>?
    var watcher: DirectoryWatcher?

    init(url: URL, title: String? = nil, symbol: String = "folder", isGroup: Bool = false) {
        self.url = url
        self.title = title ?? url.lastPathComponent
        self.symbol = symbol
        self.isGroup = isGroup
    }

    func stopObserving() {
        request += 1
        task?.cancel(); task = nil
        refreshTask?.cancel(); refreshTask = nil
        watcher?.stop(); watcher = nil
        loading = false
        needsRefresh = false
        children?.forEach { $0.stopObserving() }
    }
}

@MainActor
final class FolderTreeController: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
    let outline = FolderOutlineView()
    let scrollView = NSScrollView()
    var onNavigate: ((URL) -> Void)?
    var onDisconnectCloud: ((UUID) -> Void)?
    var onRemoveMount: ((VolumeMount) -> Void)?
    var onVolumeProperties: ((URL, VolumeMount?) -> Void)?
    var onShowTrash: (() -> Void)?
    private let trashRoot = FolderNode(url: URL(string: "myexplorer-trash:///")!, title: L10n.text("trash.title"), symbol: "trash", isGroup: true)
    var onManageCloud: (() -> Void)?
    /// Called whenever the selection of the tree changes, for the commands that act on it; true
    /// when the tree itself moved it (following the list), false when the person did.
    var onSelectionChange: ((Bool) -> Void)?
    /// The menu of file commands for a folder of the tree, built by the window as for the list.
    var fileMenuForFolder: ((FileEntry, Bool) -> NSMenu?)?
    /// Whether a folder may be a favorite: a real folder of this Mac, not a protected folder's package.
    var canBeFavorite: ((URL) -> Bool)?
    /// "New ›" for a folder of the tree whose menu is not the list's: a volume, a cloud connection.
    var newMenuForFolder: ((URL) -> NSMenuItem?)?
    /// The places that are always there, from the home folder to the Trash.
    private var fixedRoots: [FolderNode]
    /// The person's favorite folders and the folders opened most recently, above the places. As
    /// Quick access in Windows 11, each group is one row: its folders show in the list, not under it.
    let favoritesRoot = FolderNode(url: FolderShortcutGroup.favorites.url, title: L10n.text("tree.favorites"), symbol: "favorite", isGroup: true)
    let recentsRoot = FolderNode(url: FolderShortcutGroup.recents.url, title: L10n.text("tree.recents"), symbol: "recent", isGroup: true)
    private var shortcutsShown: [FolderNode] = []
    /// The recent folders in the order the list shows them (`FolderShortcutGroup.recents`): a folder
    /// opened again keeps its place while the app runs; nil before any tree was built.
    private(set) static var recentsAsShown: [URL]?
    /// How many of the fixed places are folders of the person, above the computer.
    private static let personalPlaces = 7
    /// iCloud Drive and the Dropbox folder, when this Mac has them: after the person's own folders.
    private var syncedShown: [FolderNode] = []
    private let home: URL
    private var roots: [FolderNode] {
        shortcutsShown + fixedRoots.prefix(Self.personalPlaces) + syncedShown + fixedRoots.dropFirst(Self.personalPlaces)
    }
    /// The folder the list last showed, for the places that turn up after it.
    private var lastShown: URL?
    private let mobileRoot = FolderNode(url: URL(string: "myexplorer-devices:///")!, title: L10n.text("devices.title"), symbol: "iphone", isGroup: true)
    private var mobileDevices: AppleMobileDevices?
    var onSavedSearch: ((ExplorerSavedSearch) -> Void)?
    private let searchLibrary = ExplorerSearchLibrary()
    private let searchRoot = FolderNode(url: URL(string: "myexplorer-search:///")!,
                                        title: L10n.text("search.saved"), symbol: "folder.badge.gearshape", isGroup: true)
    private let tagsRoot = FolderNode(url: URL(string: "myexplorer-tags:///")!, title: L10n.text("tags.title"), symbol: "tag", isGroup: true)
    private var tagsShown: [FinderTag] = []
    private let networkRoot = FolderNode(url: URL(string: "myexplorer-network:///")!, title: L10n.text("network.title"), symbol: "network", isGroup: true)
    let networkBrowser = NetworkBrowser()
    private var networkShown: ([NetworkDiscovery.Server], NetworkBrowser.State)?
    /// A server of the Network group was clicked, or one of its services chosen.
    var onConnectServer: ((URL) -> Void)?
    private let cloudRoot: FolderNode
    private var hidden = false
    private var generation = 0
    private var selecting = false
    /// Hover time over one folder before a drag expands it; AppKit's own spring-loading is far too eager.
    static let dragExpandDelay: TimeInterval = 1.0
    /// Tall enough for the tree's font and for icons the same size as the file list's.
    private static var rowHeight: CGFloat {
        max(30, ExplorerStyle.preferences.fontSize(for: .tree) + 12, FileTypeIcon.listIconSide + 7)
    }
    /// The folder the tree is opening its way to, while branches are still being read.
    private var revealTarget: URL?
    private var dragHoverNode: FolderNode?
    private var dragHoverTimer: Timer?
    private var dragExpansionAllowed = false
    private var gitSnapshot: GitStatusSnapshot?
    private var gitRoots: Set<String> = []
    func updateGit(snapshot: GitStatusSnapshot?, roots: Set<String>) {
        gitSnapshot = snapshot; gitRoots = roots
        outline.reloadData(forRowIndexes: IndexSet(integersIn: 0..<outline.numberOfRows), columnIndexes: IndexSet(integer: 0))
    }

    init(home: URL) {
        self.home = home
        cloudRoot = FolderNode(url: URL(string: "myexplorer-cloud:///")!, title: L10n.text("cloud.title"), symbol: "cloud.fill", isGroup: true)
        fixedRoots = [
            FolderNode(url: home, title: L10n.text("tree.home"), symbol: "house"),
            FolderNode(url: home.appendingPathComponent("Desktop"), title: L10n.text("tree.desktop"), symbol: "desktopcomputer"),
            FolderNode(url: home.appendingPathComponent("Downloads"), title: L10n.text("tree.downloads"), symbol: "arrow.down.circle"),
            FolderNode(url: home.appendingPathComponent("Documents"), title: L10n.text("tree.documents"), symbol: "doc"),
            FolderNode(url: home.appendingPathComponent("Pictures"), title: L10n.text("tree.pictures"), symbol: "photo.fill"),
            FolderNode(url: home.appendingPathComponent("Music"), title: L10n.text("tree.music"), symbol: "music.note"),
            FolderNode(url: home.appendingPathComponent("Movies"), title: L10n.text("tree.videos"), symbol: "film.fill"),
            FolderNode(url: URL(fileURLWithPath: "/"), title: L10n.text("tree.computer"), symbol: "internaldrive"),
            FolderNode(url: URL(fileURLWithPath: "/Volumes"), title: L10n.text("tree.volumes"), symbol: "externaldrive")
        ]
        fixedRoots.append(networkRoot)
        fixedRoots.append(cloudRoot)
        fixedRoots.append(searchRoot)
        fixedRoots.append(tagsRoot)
        fixedRoots.append(mobileRoot)
        fixedRoots.append(trashRoot)
        super.init()
        outline.contextMenuForRow = { [weak self] row in self?.contextMenu(for: row) }
        outline.onDragEnded = { [weak self] in self?.cancelDragHover() }
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("folders"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.rowHeight = Self.rowHeight
        outline.indentationPerLevel = 16
        outline.style = .plain
        outline.backgroundColor = .windowBackgroundColor
        outline.dataSource = self
        outline.delegate = self
        outline.registerForDraggedTypes(FileClipboard.dragTypes)
        outline.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.setAccessibilityLabel(L10n.text("tree.accessibility"))
        scrollView.documentView = outline
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        outline.setAccessibilityIdentifier("explorer.tree")
        reloadCloudConnections()
        reloadSavedSearches()
        reloadTags()
        networkBrowser.onChange = { [weak self] discovery, state in self?.showNetwork(discovery.servers, state: state) }
        showNetwork([], state: .searching)
        reloadShortcuts()
        // What another window already found shows at once.
        showSyncedFolders(SyncedFolderFinder.shared.folders(home: home))
        NotificationCenter.default.addObserver(self, selector: #selector(syncedFoldersChanged), name: SyncedFolderFinder.didChange, object: nil)
        reloadSyncedFolders()
        CloudAccounts.shared.onChange = { [weak self] in self?.reloadCloudConnections() }
        NotificationCenter.default.addObserver(self, selector: #selector(seenTagsChanged), name: SeenTags.changed, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(shortcutsChanged), name: FolderShortcuts.didChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(presenceChanged), name: FolderPresence.didChange, object: nil)
        // The person may have turned iCloud Drive on, or installed Dropbox, in the meantime.
        NotificationCenter.default.addObserver(self, selector: #selector(applicationBecameActive), name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    @objc private func shortcutsChanged(_ notification: Notification) {
        guard notification.object as AnyObject? === ExplorerStyle.folderShortcuts else { return }
        reloadShortcuts()
    }

    @objc private func presenceChanged(_ notification: Notification) { reloadShortcuts() }

    @objc private func applicationBecameActive(_ notification: Notification) { reloadSyncedFolders() }

    /// Looks for iCloud Drive and Dropbox again; the answer comes with a notification.
    func reloadSyncedFolders() { SyncedFolderFinder.shared.look(home: home) }

    @objc private func syncedFoldersChanged(_ notification: Notification) {
        showSyncedFolders(SyncedFolderFinder.shared.folders(home: home))
    }

    /// A place that is still there keeps its node, and with it what is open under it.
    private func showSyncedFolders(_ found: [SyncedFolder]) {
        guard found.map(\.url.explorerIdentity) != syncedShown.map(\.url.explorerIdentity)
            || found.map(\.title) != syncedShown.map(\.title) else { return }
        let nodes = found.map { folder in
            let node = syncedShown.first { $0.url.explorerIdentity == folder.url.explorerIdentity }
                ?? FolderNode(url: folder.url, symbol: folder.service == .dropbox ? "cloud.dropbox" : "cloud.fill")
            node.title = folder.title
            return node
        }
        for node in syncedShown where !nodes.contains(where: { $0 === node }) { node.stopObserving() }
        let added = nodes.filter { node in !syncedShown.contains { $0 === node } }
        changeRoots { syncedShown = nodes }
        // The folder open in the list may be in a place that only now has a row: until then the tree
        // could only select nothing, or a folder on the way to it.
        guard let lastShown, lastShown.isFileURL, added.contains(where: { Self.contains($0.url, lastShown) }) else { return }
        let selected = outline.item(atRow: outline.selectedRow) as? FolderNode
        if selected.map({ !$0.isGroup && !$0.isVirtual && $0.url.isFileURL && Self.contains($0.url, lastShown) }) ?? true { show(lastShown) }
    }

    /// Changes which places are at the top of the tree, keeping the selection.
    private func changeRoots(_ change: () -> Void) {
        let selectedNode = outline.item(atRow: outline.selectedRow) as? FolderNode
        let selectedURL = selectedNode?.url
        selecting = true
        change()
        // Before the tree is on screen it has no rows to redo; reloading the whole outline then
        // would also leave its one column at its first, narrow width.
        if outline.window != nil { outline.reloadData() } else { outline.reloadItem(nil, reloadChildren: true) }
        selecting = false
        restoreSelection(selectedNode, url: selectedURL)
    }

    /// Shows or hides the two groups as the preferences say.
    ///
    /// The recent folders do not change places while they are in use: a folder opened again stays
    /// where it is (walking down the list with the keyboard, or opening one folder after another,
    /// would otherwise make the rows jump), and only folders new to the group go on top. The full
    /// order comes back when the app starts again.
    func reloadShortcuts() {
        let shortcuts = ExplorerStyle.folderShortcuts
        let recents = FolderShortcutGroup.stableRecents(shortcuts.visibleRecents(exists: FolderPresence.shared.exists),
                                                        shown: Self.recentsAsShown ?? [])
        Self.recentsAsShown = recents
        // An empty favorites group stays, as the place to drop folders on; an empty recents one goes.
        let shown = (shortcuts.showFavorites ? [favoritesRoot] : []) + (shortcuts.showRecents && !recents.isEmpty ? [recentsRoot] : [])
        guard shown.map(ObjectIdentifier.init) != shortcutsShown.map(ObjectIdentifier.init) else { return }
        changeRoots { shortcutsShown = shown }
    }

    /// Selects again, after a branch was read again, the row that was selected: the same node
    /// while it is still in the tree, and otherwise the folder wherever it shows.
    private func restoreSelection(_ node: FolderNode?, url: URL?) {
        if let node, outline.row(forItem: node) >= 0 {
            selecting = true
            outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: node)), byExtendingSelection: false)
            selecting = false
        } else if let url { selectIfVisible(url) }
    }

    /// The name the Finder shows for a folder (Documents in the person's language, say). Asked of
    /// the system only inside the home folder: elsewhere, a volume that stopped answering could hold
    /// the window back.
    static func displayName(_ url: URL) -> String {
        if url.path == "/" { return L10n.text("tree.computer") }
        if let title = SyncedFolders.title(for: url) { return title }
        let home = RealHome.url.standardizedFileURL.path
        guard url.path.hasPrefix(home + "/") || url.path == home else { return url.lastPathComponent }
        let name = FileManager.default.displayName(atPath: url.path)
        return name.isEmpty ? url.lastPathComponent : name
    }

    /// The folder selected in the tree, for the file commands; see `folder(for:)`.
    var selectedFolder: (entry: FileEntry, isPlace: Bool)? {
        (outline.item(atRow: outline.selectedRow) as? FolderNode).flatMap(folder(for:))
    }

    /// A folder of the tree as an item the file commands can act on, as they would in the list:
    /// a folder of this Mac or of a cloud connection, but not a group, a saved search, the Trash,
    /// a volume, the computer or a connection itself. `isPlace` marks the places at the top of
    /// the tree (the home folder, Documents, ...): they can be copied and looked at, but not moved,
    /// renamed or deleted from there.
    private func folder(for node: FolderNode) -> (entry: FileEntry, isPlace: Bool)? {
        guard !node.isGroup, !node.isVirtual, node.volume == nil, !node.volumeLink,
              node !== trashRoot, node !== mobileRoot else { return nil }
        if let inside = ArchiveLocation.parse(node.url) {
            // A ZIP is a file for the commands; what is in it, a folder.
            guard inside.key.isEmpty else { return (FileEntry(url: node.url, name: node.url.lastPathComponent, isDirectory: true, kind: "Folder"), false) }
            return (FileEntry(url: inside.archive, name: inside.archive.lastPathComponent, isDirectory: false, kind: "ZIP"), false)
        }
        if node.url.isFileURL {
            // The computer and the list of volumes keep their own menu.
            guard node.url.path != "/", node.url.standardizedFileURL.path != "/Volumes" else { return nil }
        } else {
            guard let location = RemoteLocation.parse(node.url), !location.key.isEmpty else { return nil }
        }
        // A place is protected wherever it shows: at the top or inside the home folder.
        return (FileEntry(url: node.url, name: node.url.lastPathComponent, isDirectory: true, kind: "Folder",
                          secureFolderURL: node.secureFolder, isOpenSecureFolder: node.secureFolderOpen), isPlace(node.url))
    }

    /// Whether the folder is one of the places at the top of the tree (the home folder, Documents...).
    func isPlace(_ url: URL) -> Bool {
        (fixedRoots + syncedShown).contains { !$0.isGroup && $0.url.isFileURL && $0.url.explorerIdentity == url.explorerIdentity }
    }

    func saveSearch(_ search: ExplorerSavedSearch) throws {
        try searchLibrary.add(search)
        reloadSavedSearches()
    }

    private func reloadSavedSearches() {
        searchRoot.children = searchLibrary.searches.map { search in
            let node = FolderNode(url: searchRoot.url.appendingPathComponent(search.id.uuidString), title: search.title, symbol: "magnifyingglass")
            node.savedSearch = search
            return node
        }
        selecting = true
        outline.reloadItem(searchRoot, reloadChildren: true)
        if searchRoot.children?.isEmpty == false { expandFromCode { outline.expandItem(searchRoot) } }
        selecting = false
    }

    /// The Tags section: the seven system colours, in the Finder's order and named in the
    /// current language, then the tags seen on items, by name. Read again only when that changes,
    /// so scrolling the list (which notes tags) does not reload the tree.
    private func reloadTags() {
        let seen = FinderTagStyle.seen.tags.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let system = FinderTagStyle.systemColors.map { FinderTag(name: FinderTagStyle.name($0), color: $0) }
        guard system + seen != tagsShown || tagsRoot.children == nil else { return }
        tagsShown = system + seen
        func node(_ tag: FinderTag, seen: Bool) -> FolderNode {
            let name = tag.name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? UUID().uuidString
            let node = FolderNode(url: tagsRoot.url.appendingPathComponent((seen ? "seen-" : "color-") + name), title: tag.name, symbol: "tag")
            var spec = ExplorerSearchSpec(folder: RealHome.url)
            spec.scope = .computer
            spec.tag = tag.name
            node.savedSearch = ExplorerSavedSearch(title: tag.name, spec: spec)
            node.tag = tag; node.isSeenTag = seen
            return node
        }
        tagsRoot.children = system.map { node($0, seen: false) } + seen.map { node($0, seen: true) }
        selecting = true
        outline.reloadItem(tagsRoot, reloadChildren: true)
        selecting = false
    }

    @objc private func seenTagsChanged(_ notification: Notification) { reloadTags() }

    // MARK: Network

    /// The servers found, by name; with none, one grey line: still looking, nothing found, or
    /// no Local Network permission (a click opens System Settings).
    func showNetwork(_ servers: [NetworkDiscovery.Server], state: NetworkBrowser.State) {
        if let shown = networkShown, shown.0 == servers, shown.1 == state, networkRoot.children != nil { return }
        networkShown = (servers, state)
        if servers.isEmpty {
            let key = state == .denied ? "network.denied" : state == .searching ? "network.searching" : "network.none"
            let line = FolderNode(url: networkRoot.url.appendingPathComponent("status"), title: L10n.text(key), symbol: "info")
            line.networkStatus = state
            networkRoot.children = [line]
        } else {
            networkRoot.children = servers.map { server in
                let name = server.name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? UUID().uuidString
                let node = FolderNode(url: networkRoot.url.appendingPathComponent(name), title: server.name, symbol: "server")
                node.networkServer = server
                return node
            }
        }
        selecting = true
        outline.reloadItem(networkRoot, reloadChildren: true)
        selecting = false
    }

    /// The group open: look for servers (macOS asks for the Local Network permission the first
    /// time); closed, or the window gone: stop.
    func outlineViewItemDidExpand(_ notification: Notification) {
        guard notification.userInfo?["NSObject"] as AnyObject? === networkRoot else { return }
        networkBrowser.start()
    }
    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard notification.userInfo?["NSObject"] as AnyObject? === networkRoot else { return }
        networkBrowser.stop()
    }
    func stopNetwork() { networkBrowser.stop() }

    private func networkMenu(for node: FolderNode) -> NSMenu? {
        guard let server = node.networkServer, server.addresses.count > 1 else { return nil }
        let menu = NSMenu()
        for address in server.addresses {
            let item = menu.addItem(withTitle: L10n.format("network.connect_with", Self.serviceName(address.service)), action: #selector(connectChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = address.url
        }
        ExplorerStyle.configureMenu(menu)
        return menu
    }
    @objc private func connectChosen(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        onConnectServer?(url)
    }
    static func serviceName(_ service: NetworkDiscovery.Service) -> String {
        switch service {
        case .smb: "SMB"
        case .nfs: "NFS"
        case .webdavSecure: "WebDAV (HTTPS)"
        case .webdav: "WebDAV"
        case .ftp: "FTP"
        }
    }

    /// Smoke test only: the group as shown, a click on one of its lines, and a server's menu.
    var networkForSmoke: [FolderNode] { networkRoot.children ?? [] }
    func activateNetworkForSmoke(_ node: FolderNode) { activateNetwork(node) }
    func networkMenuForSmoke(_ node: FolderNode) -> NSMenu? { networkMenu(for: node) }
    var networkGroupForSmoke: FolderNode { networkRoot }
    var cloudGroupForSmoke: FolderNode { cloudRoot }

    private func activateNetwork(_ node: FolderNode) {
        if let server = node.networkServer, let url = server.preferred { onConnectServer?(url); return }
        if node.networkStatus == .denied, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func removeSeenTag(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        FinderTagStyle.seen.remove(name)
    }

    /// Smoke test only: the section as shown, and a click on one of its tags.
    var tagsForSmoke: [(tag: FinderTag, seen: Bool)] { (tagsRoot.children ?? []).compactMap { node in node.tag.map { ($0, node.isSeenTag) } } }
    func openTagForSmoke(_ name: String) {
        guard let node = tagsRoot.children?.first(where: { $0.tag?.name == name }), let search = node.savedSearch else { return }
        onSavedSearch?(search)
    }
    func tagMenuForSmoke(_ name: String) -> NSMenu? {
        guard let node = tagsRoot.children?.first(where: { $0.tag?.name == name }) else { return nil }
        return tagMenu(for: node)
    }

    private func tagMenu(for node: FolderNode) -> NSMenu? {
        guard node.isSeenTag, let tag = node.tag else { return nil }
        let menu = NSMenu()
        let item = menu.addItem(withTitle: L10n.text("tags.remove"), action: #selector(removeSeenTag(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = tag.name
        ExplorerStyle.configureMenu(menu)
        return menu
    }

    @objc private func forgetSavedSearch(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        do { try searchLibrary.remove(id); reloadSavedSearches() }
        catch { if let window = outline.window { SearchTagEditor.showError(error.localizedDescription, owner: window) } }
    }

    private func contextMenu(for row: Int) -> NSMenu? {
        if row >= 0, let node = outline.item(atRow: row) as? FolderNode,
           let location = RemoteLocation.parse(node.url), location.key.isEmpty {
            // A connection: open it, keep it as a favorite, or disconnect it.
            let menu = NSMenu()
            if let new = newMenuForFolder?(node.url) { menu.addItem(new); menu.addItem(.separator()) }
            let open = menu.addItem(withTitle: L10n.text("command.open"), action: #selector(openNode(_:)), keyEquivalent: "")
            open.target = self
            open.representedObject = node.url
            open.image = ExplorerStyle.symbol("arrow.up.forward.square", description: open.title)
            if let favorite = favoriteItem(for: node) { menu.addItem(favorite) }
            let copy = menu.addItem(withTitle: L10n.text("command.copy_path"), action: #selector(copyNodePath(_:)), keyEquivalent: "")
            copy.target = self
            copy.representedObject = node.url
            copy.image = ExplorerStyle.symbol("doc.on.clipboard", description: copy.title)
            menu.addItem(.separator())
            let item = menu.addItem(withTitle: L10n.text("volume.disconnect"), action: #selector(disconnectCloud(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = location.connectionID
            ExplorerStyle.configureMenu(menu)
            return menu
        }
        if row >= 0, let node = outline.item(atRow: row) as? FolderNode, node.tag != nil { return tagMenu(for: node) }
        if row >= 0, let node = outline.item(atRow: row) as? FolderNode, node.networkServer != nil || node.networkStatus != nil { return networkMenu(for: node) }
        if row >= 0, let search = (outline.item(atRow: row) as? FolderNode)?.savedSearch {
            let menu = NSMenu()
            let item = menu.addItem(withTitle: L10n.text("search.forget"), action: #selector(forgetSavedSearch(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = search.id
            return menu
        }
        guard row >= 0, let node = outline.item(atRow: row) as? FolderNode, !node.isGroup else { return nil }
        // An ordinary folder gets the same commands as in the list.
        if let folder = folder(for: node), let menu = fileMenuForFolder?(folder.entry, folder.isPlace) { return menu }
        let favorite = favoriteItem(for: node)
        guard node.volume != nil || node.url.path == "/" && node.url.isFileURL else {
            guard let favorite else { return nil }
            let menu = NSMenu()
            menu.addItem(favorite)
            ExplorerStyle.configureMenu(menu)
            return menu
        }
        let menu = NSMenu()
        if node.volume != nil, let new = newMenuForFolder?(node.url) { menu.addItem(new); menu.addItem(.separator()) }
        if let favorite { menu.addItem(favorite); menu.addItem(.separator()) }
        let item = menu.addItem(withTitle: L10n.text("command.properties"), action: #selector(volumeProperties(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = (node.url, node.volume)
        if let mount = node.volume, let removal = mount.removal {
            let remove = menu.addItem(withTitle: L10n.text(removal == .eject ? "volume.eject" : "volume.disconnect"),
                                      action: #selector(removeMount(_:)), keyEquivalent: "")
            remove.representedObject = mount
            remove.target = self
        }
        ExplorerStyle.configureMenu(menu)
        return menu
    }

    /// "Add to favorites" or "Remove from favorites", for a folder that can be one.
    private func favoriteItem(for node: FolderNode) -> NSMenuItem? {
        guard !node.isVirtual, !node.isGroup, canBeFavorite?(node.url) ?? false else { return nil }
        let isFavorite = ExplorerStyle.folderShortcuts.isFavorite(node.url)
        let item = NSMenuItem(title: L10n.text(isFavorite ? "favorites.remove" : "favorites.add"),
                              action: #selector(toggleFavorite(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = node.url
        item.image = ExplorerStyle.symbol(isFavorite ? "star.slash" : "star", description: item.title)
        return item
    }

    @objc private func toggleFavorite(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        let shortcuts = ExplorerStyle.folderShortcuts
        if shortcuts.isFavorite(url) { shortcuts.removeFavorite(url) } else { shortcuts.addFavorite(url) }
    }

    @objc private func copyNodePath(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(CloudAccounts.shared.address(for: url), forType: .string)
    }

    @objc private func openNode(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { onNavigate?(url) }
    }

    /// Smoke test only: the context menu of a tree row.
    func contextMenuForSmoke(_ node: FolderNode) -> NSMenu? { contextMenu(for: outline.row(forItem: node)) }
    var cloudConnectionsForSmoke: [FolderNode] { cloudRoot.children ?? [] }

    @objc private func disconnectCloud(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID { onDisconnectCloud?(id) }
    }

    @objc private func removeMount(_ sender: NSMenuItem) {
        if let mount = sender.representedObject as? VolumeMount { onRemoveMount?(mount) }
    }

    @objc private func volumeProperties(_ sender: NSMenuItem) {
        guard let (url, mount) = sender.representedObject as? (URL, VolumeMount?) else { return }
        onVolumeProperties?(url, mount)
    }

    private func reloadCloudConnections() {
        let previous = Dictionary((cloudRoot.children ?? []).map { ($0.url.explorerIdentity, $0) }, uniquingKeysWith: { first, _ in first })
        cloudRoot.children = CloudAccounts.shared.connections.map { connection in
            let url = RemoteLocation.url(connectionID: connection.id)
            let node = previous[url.explorerIdentity] ?? FolderNode(url: url, symbol: "cloud.\(connection.provider.rawValue)")
            node.title = connection.name
            return node
        }
        selecting = true
        outline.reloadItem(cloudRoot, reloadChildren: true)
        if !(cloudRoot.children?.isEmpty ?? true) { expandFromCode { outline.expandItem(cloudRoot) } }
        selecting = false
    }

    func setShowHidden(_ value: Bool) {
        guard hidden != value else { return }
        hidden = value
        resetListing()
    }

    /// Protected folders are about to be locked (`folders`: where they are open): their branches
    /// close and let go of what they read; the rest of the tree stays as it is.
    func conceal(_ folders: [URL]) {
        func close(_ node: FolderNode) {
            guard !node.isGroup, let item = node.url.explorerLocalItem,
                  folders.contains(where: { SecureFolderCommands.contains(item, in: $0, resolving: false) }) else {
                node.children?.forEach(close)
                return
            }
            selecting = true
            outline.collapseItem(node, collapseChildren: true)
            node.stopObserving()
            node.children = nil
            outline.reloadItem(node, reloadChildren: true)
            selecting = false
        }
        roots.forEach(close)
    }

    func resetListing() {
        generation += 1
        roots.forEach { $0.stopObserving() }
        for root in roots { root.children = nil; root.loading = false; root.failure = nil }
        reloadCloudConnections()
        reloadSavedSearches()
        tagsShown = []; reloadTags()
        networkShown = nil; showNetwork(networkBrowser.discovery.servers, state: networkBrowser.state)
        selecting = true
        outline.collapseItem(nil, collapseChildren: true)
        outline.reloadData()
        selecting = false
        reloadShortcuts()
        reloadSyncedFolders()
    }

    func relocalize() {
        let keys = ["tree.home", "tree.desktop", "tree.downloads", "tree.documents", "tree.pictures", "tree.music", "tree.videos", "tree.computer", "tree.volumes"]
        for (node, key) in zip(fixedRoots, keys) { node.title = L10n.text(key) }
        favoritesRoot.title = L10n.text("tree.favorites")
        recentsRoot.title = L10n.text("tree.recents")
        mobileDevices?.relocalize()
        mobileRoot.title = L10n.text("devices.title")
        searchRoot.title = L10n.text("search.saved")
        tagsRoot.title = L10n.text("tags.title")
        networkRoot.title = L10n.text("network.title")
        networkShown = nil; showNetwork(networkBrowser.discovery.servers, state: networkBrowser.state)
        reloadTags()
        cloudRoot.title = L10n.text("cloud.title")
        trashRoot.title = L10n.text("trash.title")
        outline.setAccessibilityLabel(L10n.text("tree.accessibility"))
        outline.rowHeight = Self.rowHeight
        outline.reloadData(forRowIndexes: IndexSet(integersIn: 0..<outline.numberOfRows), columnIndexes: IndexSet(integer: 0))
    }

    /// Follows the folder open in the list: selects it and, when the option is on, first opens the
    /// branches that lead to it.
    func show(_ url: URL) {
        lastShown = url
        // A folder can appear in several branches. Keep the selected occurrence when it
        // already represents the open folder.
        if let selected = outline.item(atRow: outline.selectedRow) as? FolderNode,
           selected.url.explorerIdentity == url.explorerIdentity {
            revealTarget = nil
            return
        }
        if ExplorerStyle.browserPreferences.expandTreeToOpenFolder, url.explorerLocalItem != nil {
            revealTarget = url
            continueReveal()
        } else {
            revealTarget = nil
            selectIfVisible(url)
        }
    }

    /// The path of a place on the way down the tree; inside a ZIP, it goes on from the ZIP's.
    private static func place(_ url: URL) -> String {
        ArchiveLocation.parse(url).map { URL(fileURLWithPath: $0.archive.path + "/" + $0.key).path } ?? url.standardizedFileURL.path
    }
    private static func contains(_ ancestor: URL, _ url: URL) -> Bool {
        let base = place(ancestor), path = place(url)
        return path == base || path.hasPrefix(base == "/" ? "/" : base + "/")
    }

    /// One step of the way to `revealTarget`: expands the deepest loaded ancestor and waits for its
    /// folders when they are still being read; `load` calls back here when they arrive.
    private func continueReveal() {
        guard let target = revealTarget else { return }
        // Start from the most specific location of the tree that holds the folder (Documents before
        // the home folder, the home folder before the computer).
        let candidates = roots.filter { !$0.isGroup && !$0.isVirtual && $0.url.isFileURL && Self.contains($0.url, target) }
        guard var node = candidates.max(by: { $0.url.standardizedFileURL.path.count < $1.url.standardizedFileURL.path.count }) else {
            revealTarget = nil
            selectIfVisible(target)
            return
        }
        while Self.place(node.url) != Self.place(target) {
            if !outline.isItemExpanded(node) {
                guard outline.isExpandable(node) else { break }
                expandFromCode { outline.expandItem(node) }
                // Not expanded yet means its folders are still being read: resume from `load`.
                if !outline.isItemExpanded(node) { if node.loading { return } else { break } }
            }
            guard let next = node.children?.first(where: { Self.contains($0.url, target) }) else { break }
            node = next
        }
        revealTarget = nil
        let row = outline.row(forItem: node)
        guard row >= 0 else { selectIfVisible(target); return }
        selecting = true
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        selecting = false
        outline.scrollRowToVisible(row)
    }

    /// Selects the folder's row. The favorites or the recent folders opened in the list select
    /// their group.
    func selectIfVisible(_ url: URL) {
        selecting = true
        defer { selecting = false }
        if let group = FolderShortcutGroup(url: url) {
            let node = group == .favorites ? favoritesRoot : recentsRoot
            let row = outline.row(forItem: node)
            if row >= 0 { outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) } else { outline.deselectAll(nil) }
            return
        }
        // The overview of the cloud connections is the Cloud storage group itself.
        if url.scheme == RemoteLocation.scheme, url.host == nil || url.host == "" {
            let row = outline.row(forItem: cloudRoot)
            if row >= 0 { outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) } else { outline.deselectAll(nil) }
            return
        }
        for row in 0..<outline.numberOfRows {
            guard let node = outline.item(atRow: row) as? FolderNode, !node.isGroup,
                  node.url.explorerIdentity == url.explorerIdentity else { continue }
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            return
        }
        outline.deselectAll(nil)
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? FolderNode)?.children?.count ?? (item == nil ? roots.count : 0)
    }
    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        guard let node = item as? FolderNode, !node.isGroup, !node.isVirtual, !node.url.explorerIsRoot else { return nil }
        // A ZIP is dragged as the file it is.
        if let inside = ArchiveLocation.parse(node.url) {
            return inside.key.isEmpty ? FileClipboard.pasteboardWriter(for: inside.archive)
                : FileClipboard.pasteboardWriter(for: node.url, name: node.url.lastPathComponent, directory: true, promises: RemoteDragPromises.shared)
        }
        // A folder of a cloud or of a server: its name is the last part of its key.
        let name = RemoteLocation.parse(node.url)?.key.split(separator: "/").last.map(String.init)
        return FileClipboard.pasteboardWriter(for: node.url, name: name, directory: true, promises: RemoteDragPromises.shared)
    }
    func outlineView(_ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?,
                     proposedChildIndex index: Int) -> NSDragOperation {
        trackDragHover(info)
        if (item as? FolderNode) === trashRoot {
            guard !trashCandidates(info).isEmpty else { return [] }
            outlineView.setDropItem(trashRoot, dropChildIndex: NSOutlineViewDropOnItemIndex)
            return .move
        }
        if (item as? FolderNode) === favoritesRoot {
            // Folders dropped on the group are added at the end (a copy of the shortcut, never of
            // the folder); the favorites are put in order in the list.
            let folders = favoriteCandidates(info).filter { !ExplorerStyle.folderShortcuts.isFavorite($0) }
            guard !folders.isEmpty else { return [] }
            outlineView.setDropItem(favoritesRoot, dropChildIndex: NSOutlineViewDropOnItemIndex)
            let allowed = FileDrop.allowedOperations(for: info)
            return allowed.contains(.copy) ? .copy : allowed.contains(.move) ? .move : []
        }
        guard let node = item as? FolderNode, !node.isGroup, !node.isVirtual, !node.isLockedSecureFolder else { return [] }
        outlineView.setDropItem(node, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return FileDrop.operation(for: FileDrop.readURLs(from: info), to: node.url,
                                  allowed: FileDrop.transferOperations(for: info))
    }
    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        if (item as? FolderNode) === trashRoot {
            let urls = trashCandidates(info)
            guard !urls.isEmpty else { return false }
            FileCommands.shared.claim(outlineView.window?.windowController as? ExplorerWindowController)
            FileCommands.shared.trash(urls.map { FileEntry(url: $0, name: $0.lastPathComponent, isDirectory: $0.hasDirectoryPath) })
            return true
        }
        if (item as? FolderNode) === favoritesRoot {
            let shortcuts = ExplorerStyle.folderShortcuts
            let folders = favoriteCandidates(info).filter { !shortcuts.isFavorite($0) }
            guard !folders.isEmpty else { return false }
            return shortcuts.placeFavorites(folders, at: shortcuts.favorites.count)
        }
        guard let node = item as? FolderNode, !node.isGroup, !node.isVirtual, !node.isLockedSecureFolder else { return false }
        let urls = FileDrop.readURLs(from: info)
        let action = FileDrop.operation(for: urls, to: node.url, allowed: FileDrop.transferOperations(for: info))
        guard action == .copy || action == .move else { return false }
        FileCommands.shared.claim(outlineView.window?.windowController as? ExplorerWindowController)
        return FileCommands.shared.transfer(urls, to: node.url, move: action == .move)
    }

    private func trashCandidates(_ info: any NSDraggingInfo) -> [URL] {
        guard let source = info.draggingSource as? NSView,
              let browser = source.window?.windowController as? ExplorerWindowController,
              source === browser.table || source === browser.grid,
              info.draggingSourceOperationMask.contains(.move) else { return [] }
        let urls = FileClipboard.readURLs(from: info.draggingPasteboard, allowPrivateLocalReferences: true)
        guard urls.allSatisfy({ $0.isFileURL && !$0.explorerIsRoot && !browser.tree.isPlace($0) }) else { return [] }
        return urls
    }

    /// The dragged items that can be favorites: folders of this Mac.
    private func favoriteCandidates(_ info: any NSDraggingInfo) -> [URL] {
        FileDrop.readURLs(from: info).filter { $0.isFileURL && (canBeFavorite?($0) ?? false) }
    }

    private func cancelDragHover() {
        dragHoverTimer?.invalidate()
        dragHoverTimer = nil
        dragHoverNode = nil
    }

    /// Expands a folder only after the drag rests on that same row for `dragExpandDelay`.
    private func trackDragHover(_ info: any NSDraggingInfo) {
        let row = outline.row(at: outline.convert(info.draggingLocation, from: nil))
        let node = row >= 0 ? outline.item(atRow: row) as? FolderNode : nil
        guard node !== dragHoverNode else { return }
        cancelDragHover()
        dragHoverNode = node
        guard let node, outline.isExpandable(node), !outline.isItemExpanded(node) else { return }
        let timer = Timer(timeInterval: Self.dragExpandDelay, repeats: false) { [weak self, weak node] _ in
            MainActor.assumeIsolated {
                guard let self, let node, self.outline.dragActive, self.dragHoverNode === node else { return }
                self.dragHoverTimer = nil
                self.expandFromCode { self.outline.expandItem(node) }
            }
        }
        dragHoverTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func expandFromCode(_ body: () -> Void) {
        let previous = dragExpansionAllowed
        dragExpansionAllowed = true
        body()
        dragExpansionAllowed = previous
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let node = item as? FolderNode { return node.children![index] }
        return roots[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        if let node = item as? FolderNode, node === mobileRoot || node === favoritesRoot || node === recentsRoot || node.isVirtual
            || node.isLockedSecureFolder { return false }
        // Empty folders can receive new children; keep them retryable and observable.
        return (item as? FolderNode).map { $0 !== trashRoot && !$0.volumeLink } ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, shouldExpandItem item: Any) -> Bool {
        guard let node = item as? FolderNode else { return false }
        // While a drag hovers the tree, only our delayed hover timer (or a pending reload) may expand.
        if outline.dragActive && !dragExpansionAllowed { return false }
        if node === trashRoot || node === mobileRoot || node === favoritesRoot || node === recentsRoot || node.isVirtual || node.volumeLink
            || node.isLockedSecureFolder { return false }
        if node.isGroup { return true }
        if node.children != nil {
            let stale = node.url.explorerLocalItem != nil && node.watcher == nil
            observe(node)
            if stale { load(node, expand: false) }
            return true
        }
        guard !node.loading else { return false }
        load(node, expand: true)
        return false
    }

    func outlineView(_ outlineView: NSOutlineView, shouldCollapseItem item: Any) -> Bool {
        (item as? FolderNode)?.stopObserving()
        return true
    }

    private func observe(_ node: FolderNode) {
        guard node.url.isFileURL else { return }
        guard node.watcher == nil else { return }
        let watcher = DirectoryWatcher()
        node.watcher = watcher
        watcher.watch(node.url) { [weak self, weak node] in
            guard let self, let node, self.outline.isItemExpanded(node) || node.loading, node.refreshTask == nil else { return }
            node.refreshTask = Task { [weak self, weak node] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, let self, let node else { return }
                node.refreshTask = nil
                guard self.outline.isItemExpanded(node) || node.loading else { return }
                self.load(node, expand: !self.outline.isItemExpanded(node))
            }
        }
    }

    private func expandedNodes(under nodes: [FolderNode]) -> [FolderNode] {
        nodes.flatMap { node in
            (outline.isItemExpanded(node) ? [node] : []) + expandedNodes(under: node.children ?? [])
        }
    }

    private static func showsLock(_ failure: DirectoryFailure?) -> Bool {
        #if APP_STORE
        return failure?.reason == .permission
        #else
        return false
        #endif
    }

    /// After folder access changes (App Store build), reads again every folder that had failed,
    /// without expanding it: a folder now granted gets its normal icon, one still refused its lock.
    func retryFailures() {
        func visit(_ node: FolderNode) {
            if node.failure != nil, !node.isGroup, node.url.isFileURL {
                node.failure = nil
                outline.reloadItem(node)
                if outline.row(forItem: node) >= 0 { load(node, expand: false) }
            }
            node.children?.forEach(visit)
        }
        roots.forEach(visit)
    }

    /// Refresh expanded nodes and invalidate collapsed caches without losing valid expansion identities.
    func refresh() {
        func refreshNode(_ node: FolderNode) {
            if node.isGroup { node.children?.forEach { refreshNode($0) }; return }
            if outline.isItemExpanded(node) {
                load(node, expand: false)
                node.children?.forEach { refreshNode($0) }
            } else {
                node.stopObserving()
                node.children = nil
            }
        }
        roots.forEach { refreshNode($0) }
    }

    private func load(_ node: FolderNode, expand: Bool) {
        // Watcher installation and rapid events may request another read while open() is
        // blocked. Keep one active read per node and reconcile once after it completes.
        guard !node.loading else { node.needsRefresh = true; return }
        node.task?.cancel()
        node.request += 1
        let nodeRequest = node.request
        node.loading = true
        observe(node)
        let request = generation, showHidden = hidden, url = node.url
        node.task = Task { [weak self, weak node] in
            do {
                let entries = try await ApplicationDirectoryReader(purpose: .background).entries(at: url, showHidden: showHidden)
                var mounts: [String: VolumeMount] = [:]
                if url.isFileURL && url.path == "/Volumes" {
                    mounts = await Task.detached(priority: .utility) {
                        var found: [String: VolumeMount] = [:]
                        for entry in entries where entry.canNavigate {
                            if let mount = try? VolumeMount.identify(at: entry.url) { found[entry.id] = mount }
                        }
                        return found
                    }.value
                }
                guard let self, let node, request == self.generation, nodeRequest == node.request else { return }
                let expanded = self.expandedNodes(under: [node])
                let selectedNode = self.outline.item(atRow: self.outline.selectedRow) as? FolderNode
                let selectedURL = selectedNode?.url
                let previous = Dictionary((node.children ?? []).map { ($0.url.explorerIdentity, $0) }, uniquingKeysWith: { first, _ in first })
                // Directory symlinks remain navigable in Details, but never recursively expand the tree.
                // A protected folder has one row here too: locked, its package under the folder's name.
                node.children = entries.filter { ($0.canNavigate || $0.isLockedSecureFolder && $0.isDirectory && !$0.isSymbolicLink)
                        && (!$0.isSymbolicLink || mounts[$0.id] != nil) || $0.browsingURL != nil && !$0.isDirectory }
                    .map { entry in
                        let place = entry.browsingURL ?? entry.url, inZip = ArchiveLocation.parse(place)
                        let child = previous[place.explorerIdentity]
                            ?? FolderNode(url: place, symbol: inZip?.key.isEmpty == true ? "archive" : "folder")
                        child.volume = mounts[entry.id]
                        child.volumeLink = entry.isSymbolicLink
                        child.secureFolder = entry.secureFolderURL
                        child.secureFolderOpen = entry.isOpenSecureFolder
                        if entry.isLockedSecureFolder { child.title = entry.displayName(showExtensions: true) }
                        return child
                    }
                let remaining = Set(node.children?.map { $0.url.explorerIdentity } ?? [])
                for child in previous.values where !remaining.contains(child.url.explorerIdentity) { child.stopObserving() }
                node.loading = false
                node.failure = nil
                if expand || !expanded.isEmpty { self.observe(node) }
                self.selecting = true
                self.outline.reloadItem(node, reloadChildren: true)
                self.expandFromCode {
                    if expand { self.outline.expandItem(node) }
                    for item in expanded where item === node || self.outline.row(forItem: item) >= 0 {
                        self.outline.expandItem(item)
                        // A ZIP has no watcher: it is read again with the folder that holds it.
                        if item.watcher == nil && item !== node && item.url.explorerLocalItem != nil {
                            self.observe(item)
                            self.load(item, expand: false)
                        }
                    }
                }
                self.selecting = false
                self.restoreSelection(selectedNode, url: selectedURL)
                if self.outline.isItemExpanded(node) { self.observe(node) }
                if node.needsRefresh {
                    node.needsRefresh = false
                    self.load(node, expand: false)
                }
                self.continueReveal()
            } catch {
                guard let self, let node, request == self.generation, nodeRequest == node.request else { return }
                node.loading = false
                node.needsRefresh = false
                node.failure = DirectoryFailure(path: url.explorerIdentity, error: error)
                self.outline.reloadItem(node)
            }
        }
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? FolderNode else { return nil }
        let cell = (outlineView.makeView(withIdentifier: NSUserInterfaceItemIdentifier("folder"), owner: self)
                    as? FileNameCell) ?? FileNameCell()
        cell.identifier = NSUserInterfaceItemIdentifier("folder")
        cell.label.stringValue = node.title
        cell.label.font = ExplorerStyle.font(.tree)
        cell.label.textColor = .labelColor
        let icon: ExplorerIcon
        switch node.symbol {
        case "magnifyingglass", "folder.badge.gearshape": icon = .search
        case "house": icon = .home
        case "desktopcomputer": icon = .desktop
        case "arrow.down.circle": icon = .downloads
        case "doc": icon = .document
        case "photo.fill": icon = .image
        case "music.note": icon = .audio
        case "film.fill": icon = .video
        case "iphone": icon = .iphone
        case "internaldrive": icon = .computer
        case "externaldrive": icon = .disk
        case "trash": icon = .trash
        case "cloud.s3": icon = .cloudOrange
        case "cloud.azure", "cloud.dropbox": icon = .cloudBlue
        case "cloud.gcs": icon = .cloudGreen
        case "cloud.sftp": icon = .computer
        case "cloud.fill": icon = .cloud
        case "favorite": icon = .favorite
        case "recent": icon = .recent
        case "archive": icon = .archive
        default: icon = .folder
        }
        // Same icon size as the file list, so the two panes read as one.
        let side = FileTypeIcon.listIconSide
        cell.setIconSize(side)
        cell.icon.imageScaling = .scaleProportionallyUpOrDown
        cell.icon.imageAlignment = .alignCenter
        if let tag = node.tag {
            cell.icon.image = Self.tagIcon(tag.color, side: side, description: node.title)
            cell.icon.contentTintColor = nil
        } else if node === networkRoot || node.networkServer != nil || node.networkStatus != nil {
            let name = node === networkRoot ? "network" : node.networkServer != nil ? (node.networkServer?.model?.lowercased().contains("mac") == true ? "desktopcomputer" : "server.rack") : "info.circle"
            let symbol = ExplorerStyle.symbol(name, description: node.title)
            cell.icon.image = symbol?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: side * 0.7, weight: .regular)) ?? symbol
            cell.icon.contentTintColor = .secondaryLabelColor
            cell.label.textColor = node.networkStatus != nil ? .secondaryLabelColor : .labelColor
        } else if node === tagsRoot {
            let symbol = ExplorerStyle.symbol("tag", description: node.title)
            cell.icon.image = symbol?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: side * 0.7, weight: .regular)) ?? symbol
            cell.icon.contentTintColor = .secondaryLabelColor
        } else if node.secureFolder != nil, node.failure == nil {
            cell.icon.image = FileTypeIcon.secureFolderImage(open: node.secureFolderOpen, side: side)
            cell.icon.contentTintColor = nil
        } else if node.failure == nil {
            cell.icon.image = PremiumIcons.image(icon, side: side, description: node.title)
            cell.icon.contentTintColor = nil
        } else if Self.showsLock(node.failure) {
            // The sandbox refused the folder (App Store build): a lock, not a warning; the tooltip
            // and the list explain it and offer to grant access.
            let lock = ExplorerStyle.symbol("lock.fill", description: node.title)
            cell.icon.image = lock?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: side * 0.8, weight: .regular)) ?? lock
            cell.icon.contentTintColor = .secondaryLabelColor
        } else {
            let warning = ExplorerStyle.symbol("exclamationmark.triangle.fill", description: node.title)
            cell.icon.image = warning?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: side, weight: .regular)) ?? warning
            cell.icon.contentTintColor = .systemOrange
        }
        cell.shortcutBadge.isHidden = true
        GitDecoration.apply(to: cell, url: node.url, directory: true, snapshot: gitSnapshot, roots: gitRoots,
            baseTooltip: L10n.directoryError(node.failure) ?? CloudAccounts.shared.address(for: node.url))
        return cell
    }

    /// A coloured dot, as the Finder marks its tags; an outline for a tag without colour.
    private static func tagIcon(_ color: FinderTagColor, side: CGFloat, description: String) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { bounds in
            let dot = side * 0.45
            let rect = NSRect(x: (bounds.width - dot) / 2, y: (bounds.height - dot) / 2, width: dot, height: dot)
            let path = NSBezierPath(ovalIn: rect.insetBy(dx: 0.75, dy: 0.75))
            if let fill = FinderTagStyle.nsColor(color) { fill.setFill(); path.fill() }
            else { NSColor.secondaryLabelColor.setStroke(); path.lineWidth = 1.5; path.stroke() }
            return true
        }
        image.accessibilityDescription = description
        return image
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        onSelectionChange?(selecting)
        guard !selecting, let node = outline.item(atRow: outline.selectedRow) as? FolderNode else { return }
        revealTarget = nil
        if node === trashRoot {
            selecting = true; outline.deselectAll(nil); selecting = false
            onShowTrash?()
            return
        }
        if node === mobileRoot {
            selecting = true; outline.deselectAll(nil); selecting = false
            if mobileDevices == nil { mobileDevices = AppleMobileDevices() }
            mobileDevices?.showWindow(nil)
            return
        }
        if node === searchRoot || node === tagsRoot || node === networkRoot { outline.expandItem(node); return }
        if node.networkServer != nil || node.networkStatus != nil {
            selecting = true; outline.deselectAll(nil); selecting = false
            activateNetwork(node)
            return
        }
        // As Quick access in Windows: the group opens in the list, with its folders.
        if node === favoritesRoot || node === recentsRoot {
            onNavigate?(node.url)
            return
        }
        if let saved = node.savedSearch { onSavedSearch?(saved); return }
        if node.isGroup { onNavigate?(node.url); return }
        onNavigate?(node.url)
    }
}
