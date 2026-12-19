// SPDX-License-Identifier: Apache-2.0
import AppKit
import ExplorerCore
import ExplorerAutomation
import ExplorerClipboard
import UniformTypeIdentifiers

@MainActor
final class FileCommands: NSObject, NSWindowDelegate {
    static let shared = FileCommands()
    weak var owner: ExplorerWindowController?
    /// The window a command comes from: each operation reports its results (selection, renames,
    /// the new folder) to the window it was started in.
    func claim(_ browser: ExplorerWindowController?) {
        guard let browser else { return }
        owner = browser
    }
    /// The operations under way, oldest first. Several run at the same time, as in Windows; the
    /// operation gate makes those on the same items take turns.
    private(set) var jobs: [FileJob] = []
    var isBusy: Bool { !jobs.isEmpty }
    /// The oldest operation under way: waiting on it again and again waits for them all.
    var task: Task<Void, Never>? { jobs.first?.task }
    private(set) var shuttingDown = false
    var interruptionStore = OperationInterruptionStore()
    var hasPendingDecision: Bool { jobs.contains { $0.decision != nil } }
    /// Called once, when the last operation under way ends.
    var onIdle: (() -> Void)?
    private var cutPaths = Set<String>() { didSet { if cutPaths != oldValue { announceCut() } } }
    private var cutChangeCount: Int? { didSet { if cutChangeCount != oldValue { announceCut() } } }
    /// The items cut show their icon faded in every window, as in Windows, until they are pasted
    /// or something else goes to the clipboard.
    static let cutDidChange = Notification.Name("FileCommands.cutDidChange")
    private var cutAnnouncement = false
    func isMarkedCut(_ id: String) -> Bool {
        cutChangeCount != nil && cutChangeCount == pasteboard.changeCount && cutPaths.contains(id)
    }
    private func announceCut() {
        guard !cutAnnouncement else { return }
        cutAnnouncement = true
        // Both values change together: one redraw.
        DispatchQueue.main.async {
            self.cutAnnouncement = false
            NotificationCenter.default.post(name: Self.cutDidChange, object: self)
        }
    }
    /// Another app put something on the clipboard: the cut is over.
    func clipboardMayHaveChanged() {
        guard let count = cutChangeCount, count != pasteboard.changeCount else { return }
        cutPaths = []; cutChangeCount = nil
    }
    var pasteboard: NSPasteboard = .general
    private let clipboard = FileClipboard()
    private(set) var clipboardTask: Task<Void, Never>?
    private var pendingPaste: Task<Void, Never>?
    private var copyGeneration = 0
    private(set) var undoKind: LocalTransferKind?
    private var operationsPanel: FileOperationsPanel?
    /// One question at a time over the operations window; the others wait their turn.
    private var askingQuestion = false
    private var questionTurns: [CheckedContinuation<Void, Never>] = []
    /// The window's commands wait for their turn on items another operation is using.
    private nonisolated static var files: SharedFileOperations { AppAutomation.commands }
    var pasteURLs: [URL] {
        FileClipboard.readURLs(from: pasteboard)
    }
    func canCut(_ entries: [FileEntry]) -> Bool {
        guard !shuttingDown, let first = entries.first, CloudAccounts.shared.allows(entries.map(\.url), [.download, .rename]) else { return false }
        if first.url.isFileURL { return entries.allSatisfy { $0.url.isFileURL } }
        // On an SFTP server: items of one connection, moved within it by renaming.
        if let id = SFTPBrowsing.container(of: first.url) {
            return entries.allSatisfy { SFTPBrowsing.container(of: $0.url) == id && SFTPBrowsing.key(of: $0.url)?.isEmpty == false }
        }
        guard let location = RemoteLocation.parse(first.url),
              CloudAccounts.shared.connections.contains(where: { $0.id == location.connectionID && $0.provider == .s3 }) else { return false }
        return entries.allSatisfy { entry in
            guard !entry.isDirectory, let source = RemoteLocation.parse(entry.url) else { return false }
            return source.connectionID == location.connectionID && !source.key.isEmpty && !source.key.hasSuffix("/")
        }
    }
    private func isCut(_ urls: [URL]) -> Bool {
        cutChangeCount == pasteboard.changeCount && Set(urls.map(\.explorerIdentity)) == cutPaths
    }
    func canPaste(into directory: URL) -> Bool {
        guard !shuttingDown, clipboardTask == nil else { return false }
        let urls = pasteURLs
        guard !urls.isEmpty else { return false }
        return canTransfer(urls, to: directory, move: isCut(urls))
    }
    /// Between a ZIP and this Mac or another ZIP, rather than within one ZIP.
    func crossesArchive(_ urls: [URL], to directory: URL) -> Bool {
        let place = ArchiveLocation.parse(directory)?.archive, sources = urls.map { ArchiveLocation.parse($0)?.archive }
        guard place != nil || directory.isFileURL, zip(urls, sources).allSatisfy({ $0.isFileURL || $1 != nil }) else { return false }
        return sources.contains { $0 != place }
    }
    func canTransfer(_ urls: [URL], to directory: URL, move: Bool) -> Bool {
        guard !shuttingDown, !urls.isEmpty, CloudAccounts.shared.allows([directory], .upload),
              CloudAccounts.shared.allows(urls, .download) else { return false }
        // SFTP: copies between this Mac and a server, moves only within one connection (as renames).
        // The inside of a ZIP takes copies and moves from this Mac and from a ZIP too.
        let server = SFTPBrowsing.container(of: directory)
        if server != nil || urls.contains(where: { SFTPBrowsing.handles($0) }) {
            if move, !crossesArchive(urls, to: directory) {
                guard let server, let target = SFTPBrowsing.key(of: directory) else { return false }
                return urls.allSatisfy { url in
                    guard SFTPBrowsing.container(of: url) == server, let source = SFTPBrowsing.key(of: url), !source.isEmpty else { return false }
                    return !target.hasPrefix(source.hasSuffix("/") ? source : source + "/") && target != source
                }
            }
            if let inside = ArchiveLocation.parse(directory) {
                // Not the ZIP into itself, nor a folder that holds it.
                return urls.allSatisfy { source in
                    // Nor a folder of the ZIP into itself, or an item where it already is.
                    guard let from = ArchiveLocation.parse(source) else { return false }
                    return !move || from.archive != inside.archive || !from.key.isEmpty && !inside.key.hasPrefix(from.key.hasSuffix("/") ? from.key : from.key + "/")
                        && source.explorerParent.explorerIdentity != directory.explorerIdentity
                } || urls.allSatisfy {
                    $0.isFileURL && !(inside.archive.path + "/").hasPrefix($0.standardizedFileURL.path + "/")
                }
            }
            if server != nil { return urls.allSatisfy(\.isFileURL) }
            return directory.isFileURL && urls.allSatisfy { move ? ArchiveLocation.parse($0) != nil : SFTPBrowsing.handles($0) }
        }
        if move {
            if directory.isFileURL { return urls.allSatisfy(\.isFileURL) }
            guard let target = RemoteLocation.parse(directory),
                  CloudAccounts.shared.connections.contains(where: { $0.id == target.connectionID && $0.provider == .s3 }) else { return false }
            return SharedFileOperations.canMoveS3Files(urls, to: directory)
        }
        return directory.isFileURL ? (urls.allSatisfy(\.isFileURL) || urls.allSatisfy { RemoteLocation.parse($0) != nil }) :
            RemoteLocation.parse(directory) != nil && urls.allSatisfy(\.isFileURL)
    }
    /// An open protected folder, or a folder with one inside, is not copied, moved, renamed or
    /// deleted whole (its mounted volume would go along): the message says to lock it first.
    private func refusesOpenProtectedFolder(_ urls: [URL]) -> Bool {
        guard let held = urls.first(where: { $0.isFileURL && SecureFolderService.holdsOpenFolder($0) }) else { return false }
        let open = SecureFolderMounts.shared.open.first { SecureFolderCommands.contains($0.mountPoint, in: held) }
        presentError(message: L10n.format("vault.lock_first", (open?.mountPoint ?? held).lastPathComponent))
        return true
    }
    @discardableResult
    func copy(_ entries: [FileEntry], cut: Bool) -> Task<Void, Never>? {
        guard !shuttingDown, !entries.isEmpty, !refusesOpenProtectedFolder(entries.map(\.url)), !cut || canCut(entries),
              CloudAccounts.shared.allows(entries.map(\.url), .download) else { return nil }
        clipboardTask?.cancel()
        pendingPaste?.cancel(); pendingPaste = nil
        copyGeneration += 1
        let generation = copyGeneration
        let pending = Task {
            let written = await clipboard.write(urls: entries.map(\.url), to: pasteboard)
            guard !shuttingDown, generation == copyGeneration else { return }
            if written, pasteboard.changeCount == clipboard.lastWriteChangeCount,
               FileClipboard.readURLs(from: pasteboard) == entries.map(\.url) {
                cutPaths = cut ? Set(entries.map(\.id)) : []
                cutChangeCount = cut ? pasteboard.changeCount : nil
            }
            clipboardTask = nil
            if !written, clipboard.lastFailure == .rejectedFiles { presentError(key: "clipboard.rejected") }
        }
        clipboardTask = pending
        return pending
    }
    func paste(into directory: URL, move: Bool = false) {
        guard !shuttingDown else { return }
        if let preparing = clipboardTask {
            let generation = copyGeneration
            pendingPaste?.cancel()
            pendingPaste = Task {
                await preparing.value
                guard !shuttingDown, !Task.isCancelled, generation == copyGeneration,
                      pasteboard.changeCount == clipboard.lastWriteChangeCount else { return }
                pendingPaste = nil
                paste(into: directory, move: move)
            }
            return
        }
        guard canPaste(into: directory) else { return }
        let urls = pasteURLs
        guard !urls.isEmpty else { return }
        let moving = move || isCut(urls)
        transfer(urls, to: directory, move: moving, consumesClipboard: true)
    }
    /// Duplicate: each item copied into its own folder, numbered ("name (2)"); the copies end
    /// selected, as after a paste, and Undo takes them back.
    func duplicate(_ entries: [FileEntry]) {
        let urls = entries.map(\.url).filter(\.isFileURL)
        guard !shuttingDown, !urls.isEmpty, !refusesOpenProtectedFolder(urls) else { return }
        // The selection may come from a search: every item goes back into its own folder.
        let groups = Dictionary(grouping: urls) { $0.deletingLastPathComponent() }
        run("command.duplicate", control: LocalTransferControl()) { job in
            var copies: [URL] = []
            for (parent, items) in groups {
                copies += try await Self.files.transferLocal(items, to: parent, move: false,
                    resolveConflict: { conflict in await self.resolveConflict(conflict, job: job) },
                    progress: { progress in Task { @MainActor in self.updateProgress(progress, job: job) } }, control: job.control!)
            }
            return copies
        }
    }
    /// Make Shortcut: an alias next to each item ("name - Shortcut.ext"). A failure halfway leaves the
    /// shortcuts already made, and the folders are read again so that they show.
    func makeAliases(_ entries: [FileEntry]) {
        let urls = entries.map(\.url).filter(\.isFileURL)
        guard !shuttingDown, !urls.isEmpty, !refusesOpenProtectedFolder(urls) else { return }
        let format = L10n.text("alias.name_format")
        let folders = Set(urls.map { $0.deletingLastPathComponent().explorerIdentity })
        run("command.make_alias", refreshing: folders) { _ in try await Self.files.makeAliases(urls, format: format) }
    }
    /// Starts the transfer; false when it cannot be made from here.
    @discardableResult
    func transfer(_ urls: [URL], to directory: URL, move: Bool, consumesClipboard: Bool = false) -> Bool {
        guard canTransfer(urls, to: directory, move: move), !refusesOpenProtectedFolder(urls) else { return false }
        let clipboardCount = pasteboard.changeCount
        if SFTPBrowsing.handles(directory) || urls.contains(where: { SFTPBrowsing.handles($0) }) {
            let affected = Set((urls.map(\.explorerParent) + [directory]).map(\.explorerIdentity))
            // Out of a ZIP, or moved between it and this Mac or another ZIP.
            if crossesArchive(urls, to: directory), move || directory.isFileURL {
                let report = MoveReport(urls)
                return run(move ? "operation.move" : "cloud.transfer.title", refreshing: move ? affected : [directory.explorerIdentity]) { job in
                    do {
                        let done = try await Self.files.transferArchive(urls, to: directory, move: move, report: report, using: SFTPBrowsing.transfers,
                            resolveConflict: { conflict in await self.resolveConflict(conflict, job: job) },
                            progress: { progress in Task { @MainActor in self.updateProgress(progress, job: job) } })
                        if consumesClipboard { await self.finishMovedClipboard(urls, move: move, changeCount: clipboardCount, remaining: report.remaining) }
                        return done
                    } catch {
                        if consumesClipboard { await self.finishMovedClipboard(urls, move: move, changeCount: clipboardCount, remaining: report.remaining) }
                        throw error
                    }
                } != nil
            }
            if move {
                return run("operation.move", refreshing: affected) { job in
                    let moved = try await Self.files.changingArchives(.move, writing: urls + [directory]) { journal in
                        try await SFTPBrowsing.transfers.recording(journal).move(urls, to: directory, resolveConflict: { conflict in
                            await self.resolveConflict(conflict, job: job)
                        })
                    }
                    if consumesClipboard { await self.finishMovedClipboard(urls, move: true, changeCount: clipboardCount, remaining: []) }
                    return moved
                } != nil
            }
            return run("cloud.transfer.title", refreshing: [directory.explorerIdentity]) { job in
                try await Self.files.changingArchives(.copy, reading: urls, writing: [directory]) { journal in
                    try await SFTPBrowsing.transfers.recording(journal).copy(urls, to: directory, resolveConflict: { conflict in
                        await self.resolveConflict(conflict, job: job)
                    }, progress: { progress in
                        Task { @MainActor in self.updateProgress(progress, job: job) }
                    })
                }
            } != nil
        }
        if directory.isFileURL && urls.allSatisfy(\.isFileURL) {
            return run(move ? "operation.move" : "command.paste_files", control: LocalTransferControl()) { job in
                do {
                    let result = try await Self.files.transferLocal(urls, to: directory, move: move,
                        resolveConflict: { conflict in await self.resolveConflict(conflict, job: job) },
                        progress: { progress in Task { @MainActor in self.updateProgress(progress, job: job) } }, control: job.control!)
                    if consumesClipboard { await self.finishMovedClipboard(urls, move: move, changeCount: clipboardCount) }
                    return result
                } catch {
                    if consumesClipboard { await self.finishMovedClipboard(urls, move: move, changeCount: clipboardCount) }
                    throw error
                }
            } != nil
        } else if move {
            let affectedDirectories = Set((urls.map(\.explorerParent) + [directory]).map(\.explorerIdentity))
            return run("operation.move", refreshing: affectedDirectories) { _ in
                do {
                    let moved = try await Self.files.moveS3Files(urls, to: directory)
                    if consumesClipboard { await self.finishMovedClipboard(urls, move: true, changeCount: clipboardCount, remaining: []) }
                    return moved
                } catch let partial as S3MoveBatchFailure {
                    if consumesClipboard {
                        let remaining = Array(urls.dropFirst(partial.completed.count))
                        await self.finishMovedClipboard(urls, move: true, changeCount: clipboardCount, remaining: remaining)
                    }
                    throw partial
                }
            } != nil
        } else {
            return run("cloud.transfer.title") { job in
                return try await Self.files.copy(urls, to: directory, resolveConflict: { conflict in
                    await self.resolveConflict(conflict, job: job)
                }, progress: { progress in
                    Task { @MainActor in self.updateProgress(progress, job: job) }
                })
            } != nil
        }
    }
    private func finishMovedClipboard(_ sources: [URL], move: Bool, changeCount: Int, remaining unconfirmedSources: [URL]? = nil) async {
        guard !shuttingDown, move, clipboardTask == nil, pasteboard.changeCount == changeCount,
              Set(pasteURLs.map(\.explorerIdentity)) == Set(sources.map(\.explorerIdentity)) else { return }
        let wasCut = cutChangeCount == changeCount
        let remaining = unconfirmedSources ?? sources.filter { (try? FileManager.default.attributesOfItem(atPath: $0.path)) != nil }
        if remaining.isEmpty {
            cutPaths = []; cutChangeCount = nil
            pasteboard.clearContents()
        }
        else if remaining.count != sources.count {
            let generation = copyGeneration
            if await clipboard.write(urls: remaining, to: pasteboard), !shuttingDown, generation == copyGeneration, clipboardTask == nil,
               pasteboard.changeCount == clipboard.lastWriteChangeCount,
               FileClipboard.readURLs(from: pasteboard) == remaining {
                cutPaths = wasCut ? Set(remaining.map(\.explorerIdentity)) : []
                cutChangeCount = wasCut ? pasteboard.changeCount : nil
            }
        }
    }
    var undoTitle: String {
        switch undoKind {
        case .copy: L10n.text("command.undo_copy")
        case .move: L10n.text("command.undo_move")
        case .trash: L10n.text("command.undo_trash")
        case .change: L10n.text("command.undo_change")
        case nil: L10n.text("command.undo_files")
        }
    }
    /// Takes back the operation that finished last. It waits for none: the others must be over.
    func undo() {
        guard !shuttingDown, !isBusy, undoKind != nil else { return }
        run("command.undo_files", refreshingResultParents: true, control: LocalTransferControl()) { job in
            let restored = try await Self.files.undoLocal(resolveTrashConflict: { await self.resolveConflict($0, restoring: true, job: job) }, progress: { progress in
                Task { @MainActor in self.updateProgress(progress, job: job) }
            }, control: job.control!)
            // What was unlocked to go to the Trash comes back locked, as it was: only the same item
            // (moving to the Trash and back is a rename, so its inode and device stay).
            var back: [UnlockedItem] = []
            for url in restored {
                var info = stat()
                guard lstat(url.path, &info) == 0 else { continue }
                let item = UnlockedItem(url: url, inode: info.st_ino, device: info.st_dev)
                let known = await MainActor.run { () -> Bool in
                    guard let key = self.lockedBeforeTrash.first(where: { $0.value.inode == item.inode && $0.value.device == item.device })?.key else { return false }
                    self.lockedBeforeTrash.removeValue(forKey: key)
                    return true
                }
                if known { back.append(item) }
            }
            _ = await Self.relockRemaining(back)
            return restored
        }
    }
    /// Items unlocked to go to the Trash, by their path there, until an Undo brings them back
    /// (this session; emptied when nothing is left to undo).
    private var lockedBeforeTrash: [String: UnlockedItem] = [:]
    struct UnlockedItem: Sendable { let url: URL; let inode: UInt64; let device: Int32 }
    /// For the smoke test: the plan made after the unlock stops, as a cancel would.
    nonisolated(unsafe) static var stopAfterUnlockForSmoke = false

    /// Locks again each item still where it was, the same item and unlocked; returns the others
    /// (gone, as to the Trash). Not cancelled with the operation, so a cancel or a quit leaves
    /// nothing unlocked that the person did not ask for.
    private nonisolated static func relockRemaining(_ items: [UnlockedItem]) async -> [UnlockedItem] {
        guard !items.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) { () -> [UnlockedItem] in
            var gone: [UnlockedItem] = []
            for item in items {
                var info = stat()
                guard lstat(item.url.path, &info) == 0, info.st_ino == item.inode, info.st_dev == item.device else { gone.append(item); continue }
                guard info.st_flags & UInt32(UF_IMMUTABLE) == 0 else { continue }
                try? await files.setFinderFields(item.url, locked: true, comment: nil, inode: item.inode, device: item.device)
            }
            return gone
        }.value
    }
    /// After the Trash, whatever the outcome: what stayed is locked again, what went is kept for Undo.
    private nonisolated func settleUnlocked(_ items: [UnlockedItem]) async {
        let gone = await Self.relockRemaining(items)
        guard !gone.isEmpty else { return }
        await MainActor.run { for item in gone { self.lockedBeforeTrash[item.url.explorerIdentity] = item } }
    }

    /// "“x” is locked. Move it to the Trash anyway?", as the Finder asks.
    private func confirmLockedTrash(_ locked: [URL], job: FileJob) async -> Bool {
        guard !shuttingDown, !Task.isCancelled else { return false }
        let alert = NSAlert(); alert.alertStyle = .warning
        let language = L10n.current
        alert.messageText = locked.count == 1 ? L10n.format("deletion.locked.one", locked[0].lastPathComponent)
            : language.text("deletion.locked.other", language.number(locked.count))
        alert.informativeText = L10n.text("deletion.locked.detail")
        alert.addButton(withTitle: L10n.text("deletion.locked.continue"))
        alert.addButton(withTitle: L10n.text("deletion.locked.stop"))
        return await ask(alert, job: job) == .alertFirstButtonReturn
    }
    func resumeAfterCancelledQuit() { shuttingDown = false; copiesSettled = false }

    func prepareToQuit() {
        guard !shuttingDown else { return }
        shuttingDown = true
        copyGeneration += 1
        pendingPaste?.cancel(); pendingPaste = nil
        clipboardTask?.cancel(); clipboardTask = nil; clipboard.cancelPendingWrite()
        for job in jobs { job.control?.cancel(); job.task?.cancel(); dismissDecision(of: job) }
        for turn in questionTurns { turn.resume() }
        questionTurns.removeAll()
        if let window = owner?.window, let sheet = window.attachedSheet {
            window.endSheet(sheet, returnCode: .cancel)
            sheet.orderOut(nil)
        }
        hidePanel(); operationsPanel = nil
    }
    func openRemote(_ entry: FileEntry) {
        guard !shuttingDown, !entry.url.isFileURL, !entry.isDirectory,
              !entry.name.isEmpty, entry.name != ".", entry.name != "..", !entry.name.contains("/"), !entry.name.utf8.contains(0) else { return }
        run("cloud.open_copy") { job in
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MyExplorer-Open-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let destination = directory.appendingPathComponent(entry.name)
            do {
                if ArchiveLocation.parse(entry.url) != nil {
                    // The same file again: the copy already open in its app, unless one side changed.
                    if let known = await self.currentCopy(of: entry.url) {
                        try? FileManager.default.removeItem(at: directory)
                        await self.showCopy(known.file)
                        return []
                    }
                    let copy = try await ArchiveOpenedCopy.open(entry.url, to: destination) { done, total in
                        Task { @MainActor in
                            self.updateBytes(CloudTransferProgress(completedBytes: done, totalBytes: total), name: entry.name, job: job)
                        }
                    }
                    await MainActor.run { self.openedCopies.append(copy); self.copiesSettled = false }
                } else if await SFTPBrowsing.handles(entry.url) {
                    try await SFTPBrowsing.download(entry.url, to: destination) { done, total in
                        Task { @MainActor in
                            self.updateBytes(CloudTransferProgress(completedBytes: done, totalBytes: total), name: entry.name, job: job)
                        }
                    }
                } else {
                    guard let location = RemoteLocation.parse(entry.url) else { throw CloudFailure(.invalidConfiguration) }
                    let client = try await CloudAccounts.shared.client(id: location.connectionID)
                    _ = try await client.download(key: location.key, to: destination, progress: { progress in
                        Task { @MainActor in self.updateBytes(progress, name: entry.name, job: job) }
                    })
                }
                try Task.checkCancellation()
                await self.showCopy(destination)
                return []
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }
    }
    private func showCopy(_ file: URL) {
        guard !shuttingDown else { return }
        if let opened = openedCopyForSmoke { opened(file); return }
        _ = NSWorkspace.shared.open(file)
    }

    // MARK: Files of a ZIP open in other apps

    /// The copies opened from ZIPs since My Explorer started.
    private(set) var openedCopies: [ArchiveOpenedCopy] = []
    private var checkingCopies = false, settlingCopies = false
    private var copyCheck: Task<Void, Never>?
    /// Every change was offered, and nothing was opened since: quitting loses none.
    private var copiesSettled = false
    var hasUnsettledCopies: Bool { !openedCopies.isEmpty && !copiesSettled }

    private func currentCopy(of place: URL) async -> ArchiveOpenedCopy? {
        for copy in openedCopies where copy.place.explorerIdentity == place.explorerIdentity {
            if await copy.isCurrent() { return copy }
        }
        return nil
    }
    /// An item of this Mac or of a ZIP was renamed here: the opened copies keep their place.
    private func copiesFollow(_ item: URL, to name: String) {
        for index in openedCopies.indices { openedCopies[index].renamed(item, to: name) }
    }
    private func keep(_ copy: ArchiveOpenedCopy) {
        if let index = openedCopies.firstIndex(where: { $0.id == copy.id }) { openedCopies[index] = copy }
    }
    private func copy(_ id: UUID) -> ArchiveOpenedCopy? { openedCopies.first { $0.id == id } }

    /// Back from another app, which may have saved a file opened from a ZIP: each one changed is
    /// offered. Looked at again shortly after, for an app that saves as it is left.
    func openedCopiesMayHaveChanged() {
        guard !shuttingDown, !checkingCopies, !openedCopies.isEmpty else { return }
        // Every window says the app is back: one check for all.
        copyCheck?.cancel()
        copyCheck = Task {
            guard !Task.isCancelled else { return }
            var asked = Set<UUID>()
            _ = await self.offerOpenedCopies(&asked)
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            _ = await self.offerOpenedCopies(&asked)
        }
    }
    /// Offers to write each changed copy back, but those already `asked` about. False when one could
    /// not be, or was left undecided.
    private func offerOpenedCopies(_ asked: inout Set<UUID>) async -> Bool {
        guard !checkingCopies else { return false }
        checkingCopies = true
        defer { checkingCopies = false }
        var settled = true
        let quitting = settlingCopies
        for id in openedCopies.map(\.id) where !asked.contains(id) {
            guard !shuttingDown, settlingCopies == quitting else { return false }
            guard var copy = copy(id) else { continue }
            let changed = await copy.hasChanges()
            // It may have been renamed while its contents were read.
            if let index = openedCopies.firstIndex(where: { $0.id == id }) { openedCopies[index].learn(from: copy) }
            guard changed else { continue }
            asked.insert(id)
            let outcome = UpdateOutcome()
            guard let job = updateArchive(id, outcome) else { return false }
            await job.task?.value
            if !outcome.settled { settled = false }
        }
        return settled
    }
    /// Before quitting: what was not put in a ZIP by then never is. False to stay open.
    func settleOpenedCopies() async -> Bool {
        settlingCopies = true
        defer { settlingCopies = false }
        // As quitting does: what is under way stops, and its questions do not hold this one back.
        for job in jobs { cancel(job) }
        while checkingCopies { try? await Task.sleep(for: .milliseconds(50)) }
        var asked = Set<UUID>()
        copiesSettled = await offerOpenedCopies(&asked)
        return copiesSettled
    }

    @MainActor private final class UpdateOutcome { var settled = false }
    private struct ArchiveUpdateFailure: PresentableFailure { let presentableMessage: String }

    private func updateArchive(_ id: UUID, _ outcome: UpdateOutcome) -> FileJob? {
        guard let place = copy(id)?.place, let archive = ArchiveLocation.parse(place)?.archive else { return nil }
        return run("zip.update.title", refreshing: [place.explorerParent.explorerIdentity]) { job in
            let missing = await self.copy(id)?.isMissing() == true
            let alert = await MainActor.run {
                let alert = NSAlert()
                alert.messageText = L10n.format(missing ? "zip.update.missing" : "zip.update.question", place.lastPathComponent, archive.lastPathComponent)
                alert.informativeText = L10n.text(missing ? "zip.update.missing_note" : "zip.update.note")
                alert.addButton(withTitle: L10n.text(missing ? "zip.update.add" : "zip.update.confirm"))
                alert.addButton(withTitle: L10n.text("zip.update.skip"))
                return alert
            }
            guard let answer = await self.ask(alert, job: job) else { throw CancellationError() }
            guard var copy = await self.copy(id) else { return [] }
            guard answer == .alertFirstButtonReturn else {
                copy.decline()
                await MainActor.run { [copy] in self.keep(copy); outcome.settled = true }
                return []
            }
            do {
                try await Self.files.changingArchives(.change, writing: [copy.place]) { journal in
                    // As it is now: a rename may have gone first.
                    guard var copy = await self.copy(id) else { return }
                    _ = try await copy.writeBack(journal: journal, adding: missing) { conflict in await self.resolveConflict(conflict, job: job) }
                    await self.keep(copy)
                }
                await MainActor.run { outcome.settled = true }
                return []
            } catch {
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                // Said once, with where the file is; offered again when it is saved again.
                if let now = await self.copy(id) { copy = now }
                copy.decline()
                if let recovery = (error as? LocalTransferFailure), !recovery.recoveryLocations.isEmpty {
                    await MainActor.run { [copy] in self.keep(copy) }
                    throw recovery
                }
                let message = await MainActor.run { [copy] in
                    self.keep(copy)
                    return L10n.format("zip.update.failed", copy.place.lastPathComponent) + "\n" + copy.file.path
                }
                throw ArchiveUpdateFailure(presentableMessage: message)
            }
        }
    }

    // MARK: Items of a cloud or of a server dragged to another app

    private struct Promised { let source: URL, name: String, destination: URL, done: @Sendable (Error?) -> Void }
    private var promised: [Promised] = []
    /// Another app (the Finder) took an item of a cloud or of a server and says where it goes.
    /// The items of one drag arrive one by one: they are gathered for a moment and make one
    /// operation, with its row in the operations window.
    func deliverPromised(_ source: URL, name: String, to destination: URL, done: @escaping @Sendable (Error?) -> Void) {
        guard !shuttingDown, destination.isFileURL, CloudAccounts.shared.allows([source], .download) else {
            done(CocoaError(.userCancelled)); return
        }
        promised.append(Promised(source: source, name: name, destination: destination, done: done))
        guard promised.count == 1 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.startPromised() }
    }
    private func startPromised() {
        let batch = promised
        promised = []
        guard !batch.isEmpty else { return }
        let pending = PromisedAnswers(batch.map(\.done))
        let folders = Set(batch.map { $0.destination.deletingLastPathComponent().explorerIdentity })
        let servers = Set(batch.indices.filter { SFTPBrowsing.handles(batch[$0].source) })
        let job = run("cloud.transfer.title", refreshing: folders) { job in
            defer { pending.finish(CocoaError(.userCancelled)) }
            // Downloaded whole to a folder of the app's own, then moved to the place and name the
            // other app chose: nothing unfinished shows there.
            let staging = FileManager.default.temporaryDirectory.appendingPathComponent("MyExplorer-Drag-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: staging) }
            // Items of the same name (from different folders) go in rounds, each in its own folder.
            var rounds: [[Int]] = []
            for index in batch.indices {
                if let round = rounds.firstIndex(where: { round in !round.contains { batch[$0].name == batch[index].name } }) {
                    rounds[round].append(index)
                } else { rounds.append([index]) }
            }
            var delivered: [URL] = []
            for (number, round) in rounds.enumerated() {
                let folder = staging.appendingPathComponent(String(number), isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                let sources = round.map { batch[$0].source }
                let progress: @Sendable (StorageTransferProgress) -> Void = { progress in
                    Task { @MainActor in self.updateProgress(progress, job: job) }
                }
                if round.contains(where: servers.contains) {
                    _ = try await Self.files.guarded(reading: sources, writing: [folder]) {
                        try await SFTPBrowsing.transfers.copy(sources, to: folder, resolveConflict: { conflict in
                            await self.resolveConflict(conflict, job: job)
                        }, progress: progress)
                    }
                } else {
                    _ = try await Self.files.copy(sources, to: folder, resolveConflict: { conflict in
                        await self.resolveConflict(conflict, job: job)
                    }, progress: progress)
                }
                try Task.checkCancellation()
                for index in round {
                    let item = batch[index]
                    do {
                        try FileManager.default.moveItem(at: folder.appendingPathComponent(item.name), to: item.destination)
                        delivered.append(item.destination)
                        pending.answer(index, nil)
                    } catch {
                        // Left out by the copy (a link to a folder on a server), or the place is gone.
                        pending.answer(index, error)
                    }
                }
            }
            return delivered
        }
        if job == nil { pending.finish(CocoaError(.userCancelled)) }
    }
    func rename(_ entry: FileEntry) {
        guard !shuttingDown, entry.url.isFileURL || SFTPBrowsing.handles(entry.url) else { return }
        askName(title: "command.rename", initial: entry.editableName) { name in
            self.rename(entry, to: name)
        }
    }
    /// Several items of one folder: the batch rename sheet, then the renames in two steps.
    func renameBatch(_ entries: [FileEntry]) {
        guard !shuttingDown, let window = owner?.window, let folder = entries.first?.url.deletingLastPathComponent(),
              entries.allSatisfy({ $0.url.isFileURL }), !refusesOpenProtectedFolder(entries.map(\.url)) else { return }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let dialog = BatchRenameDialog(sources: entries.map(\.url), names: names)
        batchRenameDialog = dialog
        dialog.begin(on: window) { plan in self.renameBatch(plan) }
    }
    /// The open sheet, for the graphical tests.
    private(set) var batchRenameDialog: BatchRenameDialog?
    func renameBatch(_ plan: BatchRenamePlan) {
        guard !shuttingDown, plan.canRun, let folder = plan.changes.first?.source.deletingLastPathComponent() else { return }
        run("command.rename", refreshing: [folder.explorerIdentity]) { _ in
            try await Self.files.renameBatch(plan) {
                for change in plan.changes { await self.copiesFollow(change.source, to: change.target.lastPathComponent) }
            }
        }
    }
    func rename(_ entry: FileEntry, to name: String) {
        guard !shuttingDown else { return }
        // A locked protected folder is renamed by its name alone; its package keeps the extension.
        let name = entry.fileName(forTypedName: name)
        if entry.isOpenSecureFolder, let vault = entry.secureFolderURL {
            // Open: the folder and its package take the new name together.
            if name != entry.name { owner?.secureFolders?.rename(vault, to: name) }
            return
        }
        guard !refusesOpenProtectedFolder([entry.url]) else { return }
        // The new name shows at once, before the file system answers; a rename that fails puts
        // the old one back.
        let shown = owner?.showRename(of: entry, as: name) == true
        if SFTPBrowsing.handles(entry.url) {
            // On the server: a name in use is a conflict, never replaced.
            run("command.rename", refreshing: [entry.url.explorerParent.explorerIdentity]) { job in
                do {
                    let url = try await Self.files.changingArchives(.change, writing: [entry.url]) { journal in
                        let url = try await SFTPBrowsing.transfers.recording(journal).rename(entry.url, to: name)
                        await self.copiesFollow(entry.url, to: url.lastPathComponent)
                        return url
                    }
                    await MainActor.run { if !shown { job.owner?.itemRenamed(entry, to: url.lastPathComponent) } }
                    return [url]
                } catch {
                    if shown { await MainActor.run { job.owner?.itemRenamed(entry.renamed(to: name), to: entry.name) } }
                    throw error
                }
            }
            return
        }
        run("command.rename") { job in
            do {
                let url = try await Self.files.rename(entry.url, to: name) { await self.copiesFollow(entry.url, to: $0.lastPathComponent) }
                await MainActor.run {
                    if !shown { job.owner?.itemRenamed(entry, to: url.lastPathComponent) }
                    else if url.lastPathComponent != name { job.owner?.itemRenamed(entry.renamed(to: name), to: url.lastPathComponent) }
                }
                return [url]
            } catch {
                if shown { await MainActor.run { job.owner?.itemRenamed(entry.renamed(to: name), to: entry.name) } }
                throw error
            }
        }
    }
    func canCreateFolder(in directory: URL) -> Bool {
        guard !shuttingDown else { return false }
        if directory.isFileURL || ArchiveLocation.parse(directory) != nil { return true }
        guard let location = RemoteLocation.parse(directory), CloudAccounts.shared.allows([directory], .makeFolder) else { return false }
        return CloudAccounts.shared.connections.contains { $0.id == location.connectionID && [.s3, .sftp].contains($0.provider) }
    }

    func newFolder(in directory: URL) {
        guard canCreateFolder(in: directory) else { return }
        // On this Mac, as in Windows: the folder is made at once with the first free default name
        // ("New folder", "New folder (2)", ...), and the window selects it with its name open for
        // editing. A cloud folder cannot be renamed afterwards, so its name is asked first.
        if SFTPBrowsing.handles(directory) {
            // On a server too, made at once and renamed in the row, as on this Mac.
            let base = L10n.text("folder.default")
            run("command.new_folder", refreshing: [directory.explorerIdentity]) { job in
                let url = try await Self.files.makeFolder(in: directory, named: base, using: SFTPBrowsing.transfers)
                await MainActor.run { job.owner?.folderCreated(url) }
                return [url]
            }
            return
        }
        guard !directory.isFileURL else {
            let base = L10n.text("folder.default")
            run("command.new_folder") { job in
                let url = try await Self.makeFolder(in: directory, base: base)
                await MainActor.run { job.owner?.folderCreated(url) }
                return [url]
            }
            return
        }
        askName(title: "command.new_folder", initial: L10n.text("folder.default")) { name in
            self.run("command.new_folder") { _ in [try await Self.files.newFolder(in: directory, name: name)] }
        }
    }

    /// New › Text file, PNG image, JPEG image, Markdown file: only in a folder of this Mac.
    func canCreateFile(in directory: URL) -> Bool { !shuttingDown && directory.isFileURL }

    /// As New Folder on this Mac: the file is made at once with the first free default name
    /// ("New text file.txt", "New text file (2).txt"...), and the window opens its name for
    /// editing. Escape keeps the file, as in Windows.
    func newFile(_ template: NewFileTemplate, in directory: URL) {
        guard canCreateFile(in: directory) else { return }
        let base = L10n.text(template.localizationKey + ".name")
        run("command.new") { job in
            let contents = try template.contents()
            var suffix = 1
            let url: URL
            while true {
                let name = (suffix == 1 ? base : "\(base) (\(suffix))") + "." + template.pathExtension
                do { url = try await Self.files.newFile(in: directory, name: name, contents: contents); break }
                catch let failure as FileMutationFailure where failure.reason == .conflict && suffix < 10_000 { suffix += 1 }
            }
            await MainActor.run { job.owner?.folderCreated(url) }
            return [url]
        }
    }

    /// Escape while naming the folder New Folder made cancels the creation: the folder goes away
    /// while it is still empty, and otherwise stays as it is, without an error.
    func discardNewFolder(_ url: URL) {
        if !shuttingDown, ArchiveLocation.parse(url) != nil {
            run("command.new_folder", refreshing: [url.explorerParent.explorerIdentity]) { _ in
                try await Self.files.discardArchiveFolder(url, using: SFTPBrowsing.transfers)
                return []
            }
            return
        }
        if !shuttingDown, SFTPBrowsing.handles(url) {
            // Escape: the folder goes, only while still empty (a folder with something in it stays).
            run("command.new_folder", refreshing: [url.explorerParent.explorerIdentity]) { _ in
                try await Self.files.guarded(writing: [url]) {
                    guard let location = RemoteLocation.parse(url) else { return }
                    try await SFTPBrowsing.sessions.write(location.connectionID, interactive: true) { session in
                        let path = try SFTPPaths.absolute(key: location.key, root: session.root)
                        guard try await session.fileSystem.list(path).isEmpty else { return }
                        try await session.fileSystem.delete(path, recursive: false)
                    }
                }
                return []
            }
            return
        }
        guard !shuttingDown, url.isFileURL else { return }
        run("command.new_folder", refreshing: [url.explorerParent.explorerIdentity]) { _ in
            try await Self.files.removeNewFolder(url)
            return []
        }
    }

    /// Makes `base`, or `base (2)`, `base (3)`... when the name is taken.
    private nonisolated static func makeFolder(in directory: URL, base: String) async throws -> URL {
        var suffix = 1
        while true {
            do { return try await files.newFolder(in: directory, name: suffix == 1 ? base : "\(base) (\(suffix))") }
            catch let failure as FileMutationFailure where failure.reason == .conflict && suffix < 10_000 { suffix += 1 }
        }
    }
    func trash(_ entries: [FileEntry]) {
        guard !shuttingDown, !entries.isEmpty, CloudAccounts.shared.allows(entries.map(\.url), .delete),
              !refusesOpenProtectedFolder(entries.map(\.url)) else { return }
        if entries.contains(where: { SFTPBrowsing.handles($0.url) }) { deleteOnServer(entries); return }
        run("command.delete") { job in
            var plan = try await AppAutomation.deletion.plan(sources: entries.map(\.url), recursive: true, entryLimit: Self.deletionLimit)
            let throttle = ProgressThrottle(interval: 0.05)
            guard await self.confirmDeletion(count: plan.itemCount, job: job) else { await AppAutomation.deletion.discard(planID: plan.id); throw CancellationError() }
            // Items the person locked (as in the Finder) are asked about, after the confirmation;
            // a folder with a locked item inside goes as it is. Stop changes nothing.
            let urls = entries.map(\.url).filter(\.isFileURL)
            let locked = await Task.detached { urls.filter(FinderMetadata.isLockedOnlyByPerson) }.value
            var unlocked: [UnlockedItem] = []
            if !locked.isEmpty {
                guard await self.confirmLockedTrash(locked, job: job) else { await AppAutomation.deletion.discard(planID: plan.id); throw CancellationError() }
                await AppAutomation.deletion.discard(planID: plan.id)
                do {
                    // All or none: if one cannot be unlocked, those before it are locked again.
                    for url in locked {
                        var info = stat()
                        guard lstat(url.path, &info) == 0 else { throw StorageDeletionFailure(.changed) }
                        try await Self.files.setFinderFields(url, locked: false, comment: nil, inode: info.st_ino, device: info.st_dev)
                        unlocked.append(UnlockedItem(url: url, inode: info.st_ino, device: info.st_dev))
                    }
                    if Self.stopAfterUnlockForSmoke { throw CancellationError() }
                    // Planned again: the unlock changed the items the first plan had read.
                    plan = try await AppAutomation.deletion.plan(sources: entries.map(\.url), recursive: true, entryLimit: Self.deletionLimit)
                } catch { _ = await Self.relockRemaining(unlocked); throw error }
            }
            let ids = Set(entries.map(\.id))
            await MainActor.run { job.owner?.deletionStarted(ids) }
            do { try await self.deleteConfirmed(plan, entries: entries, job: job, throttle: throttle) }
            catch {
                await MainActor.run { job.owner?.deletionEnded(ids) }
                await self.settleUnlocked(unlocked)
                throw error
            }
            await MainActor.run { job.owner?.deletionEnded(ids) }
            await self.settleUnlocked(unlocked)
            return []
        }
    }
    /// The confirmed deletion of `entries`, with the administrator's password when it is needed.
    private nonisolated func deleteConfirmed(_ plan: StorageDeletionPlan, entries: [FileEntry], job: FileJob, throttle: ProgressThrottle) async throws {
        do {
            _ = try await Self.files.executeDeletion(planID: plan.id, using: AppAutomation.deletion, recordUndo: true,
                // At most 20 updates a second: smooth to watch, while one hop to the main thread per
                // item would slow a large deletion.
                progress: { completed, total in
                    guard throttle.due(final: completed == total) else { return }
                    await MainActor.run { self.updateCount(completed, of: total, job: job) }
                },
                authorizationCheck: { _ in !Task.isCancelled })
        } catch let failure as StorageDeletionFailure where failure.reason == .permissionDenied {
            #if APP_STORE
            throw failure
            #else
            // As the Finder: what this user may not move goes after the administrator's password.
            let remaining = entries.map(\.url).filter { $0.isFileURL && (try? $0.checkResourceIsReachable()) == true }
            // Unless nothing in the file system forbids the move: then macOS privacy refused it,
            // and the password is no answer.
            if remaining.contains(where: { !AdministratorTrash.ownershipBlocks($0) }) {
                let gone = Set(entries.filter { !remaining.contains($0.url) }.map(\.id))
                if !gone.isEmpty { await MainActor.run { job.owner?.itemsRemoved(gone) } }
                throw DeletionPrivacyRefusal()
            }
            let outcome = await MainActor.run { AdministratorTrash.move(remaining) }
            switch outcome {
            case .moved(let moved):
                let gone = Set(entries.filter { !remaining.contains($0.url) || moved.contains($0.url) }.map(\.id))
                await MainActor.run { job.owner?.itemsRemoved(gone) }
                if moved.count < remaining.count { throw StorageDeletionFailure(.permissionDenied, completed: moved) }
                return
            case .cancelled:
                let gone = Set(entries.filter { !remaining.contains($0.url) }.map(\.id))
                await MainActor.run { job.owner?.itemsRemoved(gone) }
                throw CancellationError()
            case .failed: throw failure
            }
            #endif
        }
        let gone = Set(entries.map(\.id))
        await MainActor.run { job.owner?.itemsRemoved(gone) }
    }
    /// How many items one deletion from the window may hold: the most the move to the Trash accepts
    /// (`LocalTransferRecovery`). Automation keeps its own, smaller limit.
    static let deletionLimit = 100_000
    /// Items of one name ("Report.pdf", "Report.docx") go to "Report.zip", added to it when it is
    /// already there; items of different names go to a new ZIP of their own, never into another.
    func compress(_ entries: [FileEntry], in directory: URL) {
        guard !shuttingDown, !entries.isEmpty, directory.isFileURL, entries.allSatisfy({ $0.url.isFileURL }),
              !refusesOpenProtectedFolder(entries.map(\.url)) else { return }
        let urls = entries.map(\.url)
        let stem = ArchiveNaming.sharedStem(of: entries.map { ($0.name, $0.isDirectory) })
        if let stem {
            let zip = directory.appendingPathComponent(stem + ".zip")
            if ArchiveNaming.canHold(urls, in: zip) {
                run("command.compress") { _ in [try await Self.files.compressOrAdd(urls, to: zip)] }
                return
            }
        }
        let destination = availableURL(name: stem ?? L10n.text("archive.default"), ext: "zip", in: directory)
        run("command.compress") { _ in [try await Self.files.compress(urls, to: destination)] }
    }
    func extract(_ entry: FileEntry, in directory: URL) {
        guard !shuttingDown, entry.url.isFileURL, directory.isFileURL else { return }
        let destination = availableURL(name: entry.url.deletingPathExtension().lastPathComponent, ext: nil, in: directory)
        run("command.extract") { _ in [try await Self.files.extract(entry.url, to: destination)] }
    }
    private func availableURL(name: String, ext: String?, in directory: URL) -> URL {
        var candidate = directory.appendingPathComponent(name + (ext.map { ".\($0)" } ?? ""))
        var suffix = 2
        while (try? FileManager.default.attributesOfItem(atPath: candidate.path)) != nil {
            candidate = directory.appendingPathComponent("\(name) (\(suffix))" + (ext.map { ".\($0)" } ?? ""))
            suffix += 1
        }
        return candidate
    }
    private func askName(title: String, initial: String, accepted: @escaping @MainActor (String) -> Void) {
        guard !shuttingDown, let window = owner?.window else { return }
        let alert = NSAlert()
        alert.messageText = L10n.text(title)
        alert.addButton(withTitle: L10n.text("dialog.confirm"))
        alert.addButton(withTitle: L10n.text("dialog.cancel"))
        let field = NSTextField(string: initial)
        field.frame = NSRect(x: 0, y: 0, width: 360, height: 28)
        field.setAccessibilityLabel(L10n.text("dialog.name"))
        alert.accessoryView = field
        alert.beginSheetModal(for: window) { response in
            if !self.shuttingDown, response == .alertFirstButtonReturn { accepted(field.stringValue) }
        }
        alert.window.makeFirstResponder(field)
        field.selectText(nil)
    }
    /// Several items, as in Windows: how many, their kind when they share one, the size of them all
    /// (what is in the folders included, added up away from the main thread) and what they hold.
    func properties(_ entries: [FileEntry]) {
        guard entries.count > 1 else { if let entry = entries.first { properties(entry) }; return }
        guard !shuttingDown, let window = owner?.window else { return }
        let language = L10n.current
        let title = language.text("status.items.\(language.pluralCategory(entries.count))", language.number(entries.count))
        let kinds = Set(entries.map { language.fileKind($0) })
        let parents = Set(entries.map { $0.url.explorerParent.explorerIdentity })
        let location = parents.count == 1 ? CloudAccounts.shared.address(for: entries[0].url.explorerParent) : nil
        let local = entries.filter { $0.url.isFileURL && !$0.isSymbolicLink }
        var size = language.text("properties.calculating"), contents = size
        let (scroll, text) = PropertiesWindow.detailsView()
        func render() {
            let details = [
                (L10n.text("column.kind"), kinds.count == 1 ? kinds.first! : L10n.text("properties.multiple_kinds")),
                (L10n.text("column.size"), size),
                (L10n.text("properties.contents"), contents)
            ] + (location.map { [(L10n.text("properties.path"), $0)] } ?? [])
            text.string = details.map { $0.0 + "\n" + $0.1 }.joined(separator: "\n\n")
        }
        render()
        // What the listing already knows (cloud items, links) counts as it is; local folders are walked.
        let known = entries.filter { !local.contains($0) }
        let knownTotal = known.reduce(DirectorySize.Total(bytes: 0, files: 0, folders: 0)) { total, entry in
            var total = total
            if entry.isDirectory && !entry.isSymbolicLink { total.folders += 1 } else { total.files += 1; total.bytes += entry.size ?? 0 }
            return total
        }
        let items = local.map { ($0.url, $0.isDirectory, $0.size) }
        let work = Task.detached(priority: .utility) { () -> DirectorySize.Total? in
            var total = knownTotal
            for (url, isDirectory, listed) in items {
                if Task.isCancelled { return nil }
                guard isDirectory else {
                    total.files += 1
                    total.bytes += listed ?? Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                    continue
                }
                guard let inside = DirectorySize.total(of: url, isCancelled: { Task.isCancelled }) else { return nil }
                // A package (an app, say) counts as one file, as inside a folder.
                if (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true { total.files += 1 }
                else { total.folders += 1 + inside.folders; total.files += inside.files }
                total.bytes += inside.bytes
            }
            return total
        }
        Task { [weak text] in
            let total = await work.value
            guard !work.isCancelled, text != nil else { return }
            size = total.map { language.bytes($0.bytes) } ?? "—"
            contents = total.map { total in
                language.text("properties.contents_format",
                    language.text("properties.files.\(language.pluralCategory(total.files))", language.number(total.files)),
                    language.text("properties.folders.\(language.pluralCategory(total.folders))", language.number(total.folders)))
            } ?? "—"
            render()
        }
        present(PropertiesWindow(name: title, icon: NSImage(named: NSImage.multipleDocumentsName), details: text, content: [scroll],
                                 extras: [], cancels: false) { _ in work.cancel() }, over: window)
    }
    /// Properties is a window of its own, as in Windows and in the Finder: it can be moved, the
    /// folder behind stays usable, and several can be open. Kept here until each one closes.
    private func present(_ properties: PropertiesWindow, over window: NSWindow) {
        propertiesWindows.append(properties)
        properties.closed = { [weak self, weak properties] in self?.propertiesWindows.removeAll { $0 === properties } }
        properties.showWindow(nil)
        properties.window?.makeKeyAndOrderFront(nil)
    }
    private var propertiesWindows: [PropertiesWindow] = []
    /// The Properties window opened last and still open, for the graphical tests.
    var propertiesWindow: PropertiesWindow? { propertiesWindows.last }
    func properties(_ entry: FileEntry) {
        guard !shuttingDown, let window = owner?.window else { return }
        let icon = entry.url.isFileURL ? NSWorkspace.shared.icon(forFile: entry.url.path) : NSWorkspace.shared.icon(for: UTType(filenameExtension: entry.url.pathExtension) ?? .data)
        // A local folder (or package) has its size added up away from the main thread while the
        // window is open; a file's size is already known from the listing, or read once here.
        let measuresFolder = entry.isDirectory && entry.url.isFileURL && !entry.isSymbolicLink
        var size = entry.size.map { L10n.current.bytes($0) } ?? "—"
        var contents = L10n.text("properties.calculating")
        if measuresFolder { size = contents }
        var tagsText = ""
        // An SFTP item shows its permission bits, asked of the server ("rwxr-xr-x").
        let isSFTP = SFTPBrowsing.isSFTP(entry.url)
        var permissions = L10n.text("properties.calculating")
        let (scroll, text) = PropertiesWindow.detailsView()
        func render() {
            let details = [
                (L10n.text("column.kind"), L10n.current.fileKind(entry)),
                (L10n.text("column.size"), size)
            ] + (measuresFolder ? [(L10n.text("properties.contents"), contents)] : []) + [
                (L10n.text("column.modified"), entry.modified.map(L10n.current.date) ?? "—")
            ] + (isSFTP ? [(L10n.text("properties.permissions"), permissions)] : []) + [
                (L10n.text("properties.path"), CloudAccounts.shared.address(for: entry.url))
            ]
            text.string = details.map { $0.0 + "\n" + $0.1 }.joined(separator: "\n\n") + tagsText
            propertiesTextForSmoke = text.string
        }
        render()
        var measuring: Task<DirectorySize.Total?, Never>?
        if isSFTP {
            Task { [weak text] in
                let item = try? await SFTPBrowsing.item(entry.url)
                guard text != nil else { return }
                permissions = item?.permissionText ?? "—"
                render()
            }
        }
        if measuresFolder || (entry.size == nil && entry.url.isFileURL && !entry.isDirectory) {
            let url = entry.url
            let work = Task.detached(priority: .utility) { () -> DirectorySize.Total? in
                if measuresFolder { return DirectorySize.total(of: url, isCancelled: { Task.isCancelled }) }
                return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { DirectorySize.Total(bytes: Int64($0), files: 1, folders: 0) }
            }
            measuring = work
            Task { [weak text] in
                let total = await work.value
                guard !work.isCancelled, text != nil else { return }
                size = total.map { L10n.current.bytes($0.bytes) } ?? "—"
                contents = total.map { total in
                    let language = L10n.current
                    return language.text("properties.contents_format",
                        language.text("properties.files.\(language.pluralCategory(total.files))", language.number(total.files)),
                        language.text("properties.folders.\(language.pluralCategory(total.folders))", language.number(total.folders)))
                } ?? "—"
                render()
            }
        }
        let editableItem = entry.url.isFileURL && !entry.isLockedSecureFolder && !entry.isSymbolicLink
        // Locked and Comments, as in the Finder's Get Info: read away from the main thread, written
        // when the window closes (except Cancel), and only if the item is still the one shown.
        let finder = editableItem ? PropertiesFinderFields() : nil
        if let finder {
            finder.load(entry.url)
            propertiesFields = finder
        }
        if editableItem {
            Task { [weak text] in
                let tags = try? await Task.detached(priority: .utility) { try FinderTags.read(entry.url) }.value
                guard let tags, !tags.isEmpty, text != nil else { return }
                tagsText = "\n\n" + L10n.text("search.tags") + "\n" + tags.joined(separator: ", ")
                render()
            }
        }
        // With Cancel, Escape and the close button are Cancel; without it (nothing to edit) they
        // close as Confirm does.
        let properties = PropertiesWindow(name: entry.name, icon: icon, details: text,
                                          content: [scroll] + (finder.map { [$0.locked, $0.commentsTitle, $0.commentsScroll] } ?? []),
                                          extras: editableItem ? [L10n.text("permissions.title"), L10n.text("search.tags_edit")] : [],
                                          cancels: editableItem) { [weak self, weak window] response in
            measuring?.cancel()
            guard let self else { return }
            if let finder, self.propertiesFields === finder { self.propertiesFields = nil }
            guard editableItem, response != PropertiesWindow.cancel else { return }
            // What follows hangs on the folder's window; without it, on whichever is in front.
            guard let window = window.flatMap({ $0.isVisible ? $0 : nil }) ?? self.owner?.window else { return }
            // Saved before a sheet takes the window.
            if let finder { self.saveFinderFields(finder, entry: entry, window: window) }
            if response == .alertSecondButtonReturn { PermissionsDialog.present(for: entry, in: window) }
            if response == .alertThirdButtonReturn { SearchTagEditor.present(urls: [entry.url], owner: window) }
        }
        properties.window?.representedURL = entry.url
        present(properties, over: window)
    }
    /// The text of the last Properties window, for the graphical tests.
    private(set) var propertiesTextForSmoke = ""
    /// The Locked box and the Comments field of the open Properties window, for the graphical tests.
    private(set) var propertiesFields: PropertiesFinderFields?

    private func saveFinderFields(_ finder: PropertiesFinderFields, entry: FileEntry, window: NSWindow) {
        guard let loaded = finder.loaded else { return }
        let lock = finder.locked.state == .on, comment = finder.comment.string
        let changesLock = !loaded.systemLocked && lock != loaded.locked, changesComment = comment != loaded.comment
        guard changesLock || changesComment else { return }
        let url = entry.url
        run("command.properties", refreshing: [url.explorerParent.explorerIdentity]) { _ in
            try await Self.files.setFinderFields(url, locked: changesLock ? lock : nil, comment: changesComment ? comment : nil,
                                                 inode: loaded.inode, device: loaded.device)
            return [url]
        }
    }
    /// Opens local files in a specific application, reporting a failure like the other commands.
    func open(_ urls: [URL], withApplicationAt application: URL) {
        guard !shuttingDown, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return }
        if let count = openCountForSmoke { openCountForSmoke = count + 1; return }
        NSWorkspace.shared.open(urls, withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if error != nil { Task { @MainActor in self.presentError(key: "error.operation") } }
        }
    }
    /// "Other…" (and "Change the Default for .ext…", `changingDefault`): an app picked in a panel.
    /// With "Always open" ticked, the default changes first and the files open after, even when
    /// the change fails; changing the default alone opens nothing.
    func openWith(_ entries: [FileEntry], changingDefault: Bool = false) {
        guard !shuttingDown, let window = owner?.window, OpenWithMenu.canOpen(entries) else { return }
        let kind = OpenWithMenu.sharedKind(entries)
        if changingDefault && kind == nil { return }
        let picker = NSOpenPanel()
        picker.title = L10n.text(changingDefault ? "open_with.menu" : "command.open_with")
        picker.allowedContentTypes = [.applicationBundle]
        picker.directoryURL = URL(fileURLWithPath: "/Applications")
        picker.canChooseDirectories = false
        var always: NSButton?
        if let kind {
            if changingDefault {
                picker.message = L10n.format("open_with.change_message", kind.ext)
                picker.prompt = L10n.text("open_with.change_button")
            } else {
                let box = NSButton(checkboxWithTitle: L10n.format("open_with.always", kind.ext), target: nil, action: nil)
                box.state = .off
                box.sizeToFit()
                let holder = NSView(frame: NSRect(x: 0, y: 0, width: box.frame.width + 40, height: box.frame.height + 16))
                box.setFrameOrigin(NSPoint(x: 20, y: 8))
                holder.addSubview(box)
                picker.accessoryView = holder
                picker.isAccessoryViewDisclosed = true
                always = box
            }
        }
        openWithPanel = picker; openWithAlways = always
        let urls = entries.map(\.url)
        picker.beginSheetModal(for: window) { response in
            self.openWithPanel = nil; self.openWithAlways = nil
            guard !self.shuttingDown, response == .OK, let application = self.openWithChoiceForSmoke ?? picker.url else { return }
            let changes = changingDefault || always?.state == .on
            guard changes, let kind else { self.open(urls, withApplicationAt: application); return }
            Task { @MainActor in
                await self.changeDefault(to: application, for: kind)
                if !changingDefault { self.open(urls, withApplicationAt: application) }
            }
        }
    }
    /// The open "Other…" panel and its "Always open" box; read only by the smoke test.
    private(set) var openWithPanel: NSOpenPanel?
    private(set) var openWithAlways: NSButton?
    /// Smoke test only (`testOpenWith`), nil otherwise: the app the panel answers with, and a
    /// count of the opens asked for, which then open nothing.
    var openWithChoiceForSmoke: URL?
    var openCountForSmoke: Int?
    /// Smoke test only: the downloaded copy of a remote file, instead of opening it in an app.
    var openedCopyForSmoke: ((URL) -> Void)?
    /// Smoke test only: answers the operations' questions (conflicts, confirmations), and what they said.
    var answerForSmoke: ((NSAlert) -> NSApplication.ModalResponse)?
    var askedForSmoke: [String] = []
    /// Smoke test only: the errors that would have been shown, instead of the sheets.
    var errorsForSmoke: [String]?
    func cancelAllForSmoke() { for job in jobs { cancel(job) } }

    func changeDefault(to application: URL, for kind: (type: UTType, ext: String)) async {
        do { try await OpenWithMenu.setting.setDefaultApplication(application, for: kind.type) }
        catch {
            let failure = error as NSError
            // macOS asks the person to confirm the change; a "no" there is no error to report.
            if Self.isUserCancel(failure) { return }
            presentError(message: L10n.format("open_with.change_failed", OpenWithMenu.app(application).name, kind.ext),
                         details: L10n.format("open_with.error_code", "\(failure.domain) \(failure.code)"))
        }
    }
    static func isUserCancel(_ error: NSError) -> Bool {
        (error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError)
            || (error.domain == NSOSStatusErrorDomain && error.code == Int(userCanceledErr))
    }
    /// Compatibility for callers that need no handle on their operation.
    @discardableResult
    func run(_ title: String, refreshing directories: Set<String> = [], refreshingResultParents: Bool = false,
             operation: @escaping @Sendable () async throws -> [URL]) -> FileJob? {
        run(title, refreshing: directories, refreshingResultParents: refreshingResultParents) { _ in try await operation() }
    }
    /// Starts an operation of its own, beside any under way: it reports to the window it came
    /// from and has its row in the operations window.
    @discardableResult
    func run(_ title: String, refreshing directories: Set<String> = [], refreshingResultParents: Bool = false,
             control: LocalTransferControl? = nil, operation: @escaping @Sendable (FileJob) async throws -> [URL]) -> FileJob? {
        guard !shuttingDown else { return nil }
        let job = FileJob(titleKey: title, owner: owner, control: control)
        job.row.onCancel = { [weak self, weak job] in if let job { self?.cancel(job) } }
        job.row.onPause = { [weak self, weak job] in if let job { self?.togglePause(job) } }
        jobs.append(job)
        showProgress(job)
        func refresh(_ urls: [URL]) {
            guard !shuttingDown else { return }
            let hasRemoteResults = refreshingResultParents && urls.contains { !$0.isFileURL }
            let resultParents = hasRemoteResults ? urls.map { $0.explorerParent.explorerIdentity } : []
            job.owner?.operationFinished(urls: urls, tabID: job.tabID, refreshing: directories.union(resultParents))
            // The other windows: folders this Mac watches update by themselves; cloud folders are read again.
            let changed = directories.union(resultParents)
            for case let browser as ExplorerWindowController in NSApp.windows.map(\.windowController)
                where browser !== job.owner && browser.window?.isVisible == true {
                browser.foldersChanged(changed)
            }
        }
        job.task = Task {
            do {
                refresh(try await operation(job))
            } catch {
                let restored = refreshingResultParents ? (error as? LocalTransferFailure)?.completed : nil
                refresh(restored ?? (error as? S3MoveBatchFailure)?.completed ?? [])
                if self.shuttingDown || self.settlingCopies && job.cancelling { self.recordInterruption(error, operation: title) }
                else if let failure = error as? LocalTransferFailure {
                    if !failure.recoveryLocations.isEmpty {
                        self.presentError(job: job, key: "operation.recovery", details: failure.recoveryLocations.map(\.path).joined(separator: "\n"))
                    } else if !failure.completed.isEmpty { self.presentError(job: job, key: "operation.partial") }
                    else {
                        switch failure.reason {
                        case .changed: self.presentError(job: job, key: "undo.changed")
                        case .trashUnavailable: self.presentError(job: job, key: "undo.trash_unavailable")
                        case .copyVerificationFailed: self.presentError(job: job, key: "operation.copy_verification_failed")
                        case .conflict: self.presentError(job: job, key: "error.conflict")
                        case .recursive: self.presentError(job: job, key: "error.recursive")
                        case .locked: self.presentError(job: job, key: "error.locked_move")
                        case .cancelled: break
                        default: self.presentError(job: job, key: "error.operation")
                        }
                    }
                } else if let failure = error as? ArchiveFailure {
                    if failure.reason != .cancelled { self.presentError(job: job, key: "archive.error.\(failure.reason.rawValue)") }
                } else if let failure = error as? FileMutationFailure {
                    if failure.completed > 0 { self.presentError(job: job, key: "operation.partial") }
                    else {
                        switch failure.reason {
                        case .conflict: self.presentError(job: job, key: "error.conflict")
                        case .invalidName: self.presentError(job: job, key: "error.invalid_name")
                        case .recursive: self.presentError(job: job, key: "error.recursive")
                        case .io: self.presentError(job: job, key: "error.operation")
                        case .cancelled: break
                        }
                    }
                } else if error is DeletionPrivacyRefusal {
                    #if APP_STORE
                    self.presentError(job: job, key: "deletion.permission_denied")
                    #else
                    self.presentPrivacyRefusal(job: job)
                    #endif
                } else if let failure = error as? StorageDeletionFailure {
                    if !failure.completed.isEmpty || !failure.indeterminate.isEmpty { self.presentError(job: job, key: "deletion.partial") }
                    else if failure.reason == .changed { self.presentError(job: job, key: "deletion.changed") }
                    else if failure.reason == .permissionDenied { self.presentError(job: job, key: "deletion.permission_denied") }
                    else if failure.reason == .limitExceeded { self.presentError(job: job, message: L10n.format("deletion.limitExceeded", L10n.current.number(Self.deletionLimit))) }
                    else if failure.reason != .cancelled, let reason = failure.cloudReason { self.presentError(job: job, key: "cloud.error.\(reason.rawValue)") }
                    else if failure.reason != .cancelled { self.presentError(job: job, key: "error.operation") }
                } else if let failure = error as? BatchRenameFailure {
                    let folder = failure.stranded.first?.deletingLastPathComponent().lastPathComponent ?? ""
                    self.presentError(job: job, message: L10n.format("batch.rename.stranded", L10n.current.number(failure.stranded.count), folder),
                                      details: failure.stranded.map(\.lastPathComponent).joined(separator: "\n"))
                } else if let failure = error as? SharedFileFailure {
                    if !failure.completed.isEmpty { self.presentError(job: job, key: "operation.partial") }
                    else if failure.reason != .cancelled { self.presentError(job: job, key: failure.reason == .conflict ? "error.conflict" : "error.operation") }
                } else if let batch = error as? S3MoveBatchFailure {
                    self.presentError(job: job, key: "operation.partial", details: self.s3MoveDetails(for: batch.cause))
                } else if let failure = error as? S3MoveFailure {
                    self.presentError(job: job, key: self.s3MoveMessage(failure), details: failure.sourceKey + " → " + failure.destinationKey)
                } else if let failure = error as? StorageTransferFailure {
                    if failure.reason == .cancelled { self.presentError(job: job, key: "cloud.cancel_notice") }
                    else if failure.completedCount > 0 { self.presentError(job: job, key: "operation.partial") }
                    else if let reason = failure.cloudReason { self.presentError(job: job, key: "cloud.error.\(reason.rawValue)") }
                    else { self.presentError(job: job, key: failure.reason == .limitExceeded ? "storage.error.limitExceeded" : failure.reason == .conflictChanged ? "error.conflict" : "error.operation") }
                } else if let recovery = (error as? RemoteTransferFailure)?.recovery {
                    self.presentError(job: job, key: "operation.recovery", details: recovery.recoveryLocations.map(\.path).joined(separator: "\n"))
                } else if let failure = error as? RemoteTransferFailure {
                    refresh(failure.completed)
                    switch failure.reason {
                    case .cancelled:
                        if failure.completedItems > 0 { self.presentError(job: job, message: L10n.format("sftp.transfer.stopped", L10n.current.number(failure.completedItems))) }
                    case .skippedLinks:
                        let zip = (failure.completed.first ?? job.owner?.session.history.current.url).flatMap(ArchiveLocation.parse) != nil
                        self.presentError(job: job, message: L10n.text(zip ? "zip.transfer.links" : "sftp.transfer.links"), details: failure.skipped.joined(separator: "\n"))
                    case .conflict: self.presentError(job: job, key: "error.conflict")
                    case .limitExceeded: self.presentError(job: job, key: "storage.error.limitExceeded")
                    case .unsupported: self.presentError(job: job, key: "error.operation")
                    case .failed:
                        let reason = failure.underlying.map { SFTPMessages.text(for: $0) } ?? L10n.text("error.operation")
                        self.presentError(job: job, message: failure.completedItems > 0
                            ? reason + "\n" + L10n.format("sftp.transfer.stopped", L10n.current.number(failure.completedItems)) : reason)
                    }
                } else if let failure = error as? PresentableFailure {
                    self.presentError(job: job, message: failure.presentableMessage)
                } else if let failure = error as? CloudFailure {
                    if failure.reason != .cancelled { self.presentError(job: job, key: "cloud.error.\(failure.reason.rawValue)") }
                } else if !(error is CancellationError) { self.presentError(job: job, key: "error.operation") }
            }
            // Undo follows the operation that finished last, whichever it was.
            if self.shuttingDown { self.undoKind = nil }
            else { self.undoKind = await Self.files.localUndoKind() }
            if self.undoKind == nil { self.lockedBeforeTrash.removeAll() }
            self.finish(job)
        }
        return job
    }

    private func finish(_ job: FileJob) {
        job.reveal?.cancel(); job.reveal = nil
        operationsPanel?.remove(job.row)
        jobs.removeAll { $0 === job }
        if jobs.isEmpty { hidePanel(); operationsPanel = nil }
        job.owner?.commandsBecameIdle()
        if jobs.isEmpty { let idle = onIdle; onIdle = nil; idle?() }
    }
    func window(_ window: NSWindow, willPositionSheet sheet: NSWindow, using rect: NSRect) -> NSRect {
        DialogPlacement.sheetAnchor(sheet, in: window)
    }

    private func revealPanel(for job: FileJob) {
        job.reveal?.cancel(); job.reveal = nil
        guard !shuttingDown, jobs.contains(where: { $0 === job }) else { return }
        let panel = operationsPanel ?? FileOperationsPanel(delegate: self)
        operationsPanel = panel
        panel.add(job.row)
        guard !panel.window.isVisible else { return }
        // Attached to the window it works for: always in front of it, moving with it, and still
        // in view while another application is active, without floating over other applications.
        if let parent = job.owner?.window, parent.isVisible, panel.window.parent == nil { parent.addChildWindow(panel.window, ordered: .above) }
        panel.window.makeKeyAndOrderFront(nil)
    }
    private func hidePanel() {
        guard let panel = operationsPanel?.window else { return }
        panel.parent?.removeChildWindow(panel)
        panel.close()
    }
    private func showProgress(_ job: FileJob) {
        // Most operations end at once: a row shown and closed within the same instant is only a
        // flash over the window. It appears when the operation lasts, or has something to ask.
        job.reveal = Task { [weak self, weak job] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self, let job else { return }
            self.revealPanel(for: job)
        }
    }
    private func due(_ job: FileJob, final: Bool) -> Bool {
        guard !shuttingDown, !job.cancelling, jobs.contains(where: { $0 === job }),
              final || Date().timeIntervalSince(job.lastUpdate) >= 0.05 else { return false }
        job.lastUpdate = Date()
        return true
    }
    private func updateBytes(_ progress: CloudTransferProgress, name: String, job: FileJob) {
        guard due(job, final: progress.completedBytes == progress.totalBytes) else { return }
        job.show(bytes: progress.completedBytes, of: progress.totalBytes, name: name)
    }
    private func updateProgress(_ progress: StorageTransferProgress, job: FileJob) {
        guard due(job, final: progress.completedItems == progress.totalItems) else { return }
        job.show(bytes: progress.bytesCompleted, of: progress.totalBytes, name: progress.currentSource?.lastPathComponent ?? "")
        job.show(items: progress.completedItems, of: progress.totalItems)
    }
    /// Items done out of the total, for operations that count items rather than bytes.
    private func updateCount(_ completed: Int, of total: Int, job: FileJob) {
        guard total > 0, due(job, final: completed == total) else { return }
        job.row.setProgress(Double(completed), of: Double(total))
        job.show(items: completed, of: total)
    }

    /// The questions of several operations come one at a time over the operations window.
    private func questionTurn() async {
        guard askingQuestion else { askingQuestion = true; return }
        await withCheckedContinuation { questionTurns.append($0) }
    }
    private func endQuestionTurn() {
        if questionTurns.isEmpty { askingQuestion = false } else { questionTurns.removeFirst().resume() }
    }
    /// Asks `alert` for `job` over the operations window; nil when the job stopped meanwhile.
    private func ask(_ alert: NSAlert, job: FileJob) async -> NSApplication.ModalResponse? {
        await questionTurn()
        defer { endQuestionTurn() }
        guard !shuttingDown, !Task.isCancelled, !job.cancelling else { return nil }
        if let answer = answerForSmoke {
            askedForSmoke.append(alert.messageText + "\n" + alert.informativeText)
            return answer(alert)
        }
        revealPanel(for: job)
        guard let panel = operationsPanel?.window else { return nil }
        // The question says which operation asks it when several are under way.
        if jobs.count > 1 { alert.informativeText = L10n.text(job.titleKey) + "\n\n" + alert.informativeText }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<NSApplication.ModalResponse?, Never>) in
                let decision = FileCommandDecision(continuation)
                job.decision = (alert, { decision.resolve(nil) })
                alert.beginSheetModal(for: panel) { response in
                    if job.decision?.alert === alert { job.decision = nil }
                    decision.resolve(self.shuttingDown ? nil : response)
                }
            }
        } onCancel: { Task { @MainActor in self.dismissDecision(of: job) } }
    }
    /// Deleting on an SFTP server is for good: always asked, whatever the option says. From a ZIP it
    /// can be taken back with Undo, and is asked as on this Mac.
    private func deleteOnServer(_ entries: [FileEntry]) {
        guard entries.allSatisfy({ SFTPBrowsing.handles($0.url) }) else { return }
        let urls = entries.map(\.url)
        run("command.delete", refreshing: Set(urls.map { $0.explorerParent.explorerIdentity })) { job in
            guard await self.confirmServerDeletion(count: urls.count, inArchive: urls.allSatisfy { ArchiveLocation.parse($0) != nil }, job: job) else { throw CancellationError() }
            let ids = Set(urls.map(\.explorerIdentity))
            await MainActor.run { job.owner?.deletionStarted(ids) }
            do {
                _ = try await Self.files.changingArchives(.trash, writing: urls) { journal in
                    try await SFTPBrowsing.transfers.recording(journal).delete(urls) { done, total in
                        Task { @MainActor in job.show(items: done, of: total) }
                    }
                }
            } catch {
                await MainActor.run { job.owner?.deletionEnded(ids) }
                throw error
            }
            await MainActor.run { job.owner?.itemsRemoved(ids); job.owner?.deletionEnded(ids) }
            return []
        }
    }
    private func confirmServerDeletion(count: Int, inArchive: Bool, job: FileJob) async -> Bool {
        guard !shuttingDown, !Task.isCancelled else { return false }
        if inArchive, !ExplorerStyle.browserPreferences.confirmDeletion { return true }
        let alert = NSAlert(); alert.alertStyle = inArchive ? .warning : .critical
        alert.messageText = L10n.text("deletion.confirm")
        alert.informativeText = L10n.text(inArchive ? "zip.delete.undo" : "sftp.delete.final") + "\n" + L10n.format("deletion.count", L10n.current.number(count))
        alert.addButton(withTitle: L10n.text("dialog.cancel"))
        alert.addButton(withTitle: L10n.text("command.delete"))
        return await ask(alert, job: job) == .alertSecondButtonReturn
    }
    private func confirmDeletion(count: Int, job: FileJob) async -> Bool {
        guard !shuttingDown, !Task.isCancelled else { return false }
        guard ExplorerStyle.browserPreferences.confirmDeletion else { return true }
        let alert = NSAlert(); alert.alertStyle = .warning
        alert.messageText = L10n.text("deletion.confirm")
        alert.informativeText = L10n.text("deletion.warning") + "\n" + L10n.format("deletion.count", L10n.current.number(count))
        alert.addButton(withTitle: L10n.text("dialog.cancel"))
        alert.addButton(withTitle: L10n.text("command.delete"))
        return await ask(alert, job: job) == .alertSecondButtonReturn
    }
    /// For an operation that has no row of its own (tests): the newest one under way asks.
    func resolveConflict(_ conflict: StorageConflict, restoring: Bool = false) async -> StorageConflictChoice {
        guard let job = jobs.last else { return .cancel }
        return await resolveConflict(conflict, restoring: restoring, job: job)
    }
    func resolveConflict(_ conflict: StorageConflict, restoring: Bool = false, job: FileJob) async -> StorageConflictChoice {
        guard !shuttingDown, !Task.isCancelled else { return .cancel }
        let alert = NSAlert()
        alert.messageText = L10n.text("cloud.conflict.title")
        alert.informativeText = L10n.format("cloud.conflict.message", CloudAccounts.shared.address(for: conflict.destination))
        let keys = restoring ? ["cancel", "keep_both"] : [conflict.isDirectory ? "merge" : "replace", "keep_both", "skip", "cancel"]
        for key in keys { alert.addButton(withTitle: L10n.text("cloud.conflict.\(key)")) }
        guard let response = await ask(alert, job: job) else { return .cancel }
        let choices: [StorageConflictChoice] = restoring ? [.cancel, .keepBoth] : [.replace, .keepBoth, .skip, .cancel]
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return choices.indices.contains(index) ? choices[index] : .cancel
    }
    private func dismissDecision(of job: FileJob) {
        guard let decision = job.decision else { return }
        job.decision = nil
        // Resume independently of AppKit's delayed sheet completion, and only once.
        decision.cancel()
        decision.alert.window.sheetParent?.endSheet(decision.alert.window, returnCode: .cancel)
        decision.alert.window.orderOut(nil)
    }
    private func s3MoveMessage(_ failure: S3MoveFailure) -> String {
        switch failure.reason {
        case .copyUnconfirmed: "s3.move.copy_unconfirmed"
        case .sourceRetained: "s3.move.source_retained"
        case .deleteUnconfirmed: "s3.move.delete_unconfirmed"
        }
    }
    private func s3MoveDetails(for error: any Error) -> String? {
        if let failure = error as? S3MoveFailure {
            return L10n.text(s3MoveMessage(failure)) + "\n" + failure.sourceKey + " → " + failure.destinationKey
        }
        if let failure = error as? CloudFailure { return L10n.text("cloud.error.\(failure.reason.rawValue)") }
        return nil
    }

    private func recordInterruption(_ error: any Error, operation: String) {
        if let failure = error as? LocalTransferFailure {
            if failure.reason == .recoveryRequired || !failure.recoveryLocations.isEmpty {
                interruptionStore.append(code: .recoveryRequired, recoveryLocations: failure.recoveryLocations)
            } else if !failure.completed.isEmpty { interruptionStore.append(code: .partialOperation) }
        } else if let failure = error as? FileMutationFailure, failure.completed > 0 {
            interruptionStore.append(code: .partialOperation)
        } else if let failure = error as? StorageDeletionFailure,
                  !failure.completed.isEmpty || !failure.indeterminate.isEmpty {
            interruptionStore.append(code: .deletionPartial)
        } else if let failure = error as? SharedFileFailure, !failure.completed.isEmpty {
            interruptionStore.append(code: .partialOperation)
        } else if error is S3MoveFailure || error is S3MoveBatchFailure {
            interruptionStore.append(code: .partialOperation)
        } else if let failure = error as? StorageTransferFailure {
            if failure.completedCount > 0 { interruptionStore.append(code: .partialOperation) }
            if failure.reason == .cancelled { interruptionStore.append(code: .cloudCancellationUncertain) }
        } else if let failure = error as? CloudFailure, failure.reason == .cancelled, operation != "cloud.open_copy" {
            interruptionStore.append(code: .cloudCancellationUncertain)
        } else if error is CancellationError, operation == "cloud.transfer.title" {
            interruptionStore.append(code: .cloudCancellationUncertain)
        }
    }
    func relocalize() {
        operationsPanel?.relocalize()
        for job in jobs { job.relocalize() }
    }
    /// The Pause button of a row; without one, the newest operation that can pause.
    @objc func togglePause(_ sender: Any?) {
        if let job = jobs.last(where: { $0.control != nil }) { togglePause(job) }
    }
    func togglePause(_ job: FileJob) {
        guard !shuttingDown, let control = job.control, !job.cancelling else { return }
        if control.isPaused { control.resume() } else { control.pause() }
        job.row.pause?.title = L10n.text(control.isPaused ? "operation.resume" : "operation.pause")
    }
    /// Stops every operation under way (quitting, ejecting); a row's Cancel stops only its own.
    @objc func cancel(_ sender: Any?) {
        for job in jobs { cancel(job) }
    }
    func cancel(_ job: FileJob) {
        job.control?.cancel()
        job.task?.cancel()
        dismissDecision(of: job)
        job.cancelling = true
        job.show()
        job.row.cancel.isEnabled = false
        job.row.pause?.isEnabled = false
    }
    private func presentError(key: String, details: String? = nil) {
        presentError(message: L10n.text(key), details: details)
    }
    private func presentError(job: FileJob, key: String, details: String? = nil) {
        presentError(message: L10n.text(key), details: details, window: job.owner?.window)
    }
    private func presentError(job: FileJob, message: String, details: String? = nil) {
        presentError(message: message, details: details, window: job.owner?.window)
    }
    #if !APP_STORE
    /// macOS privacy kept the app from moving items to the Trash (Full Disk Access missing, or
    /// granted to another build of the app): the way out is in System Settings, not a password.
    private func presentPrivacyRefusal(job: FileJob) {
        guard !shuttingDown, onIdle == nil else { return }
        let alert = NSAlert()
        alert.messageText = L10n.text("operation.title")
        alert.informativeText = L10n.text("deletion.privacy_denied")
        alert.addButton(withTitle: L10n.text("access.open_settings"))
        alert.addButton(withTitle: L10n.text("dialog.cancel"))
        let open = { (response: NSApplication.ModalResponse) in
            guard response == .alertFirstButtonReturn,
                  let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") else { return }
            NSWorkspace.shared.open(url)
        }
        if let window = job.owner?.window ?? owner?.window, window.isVisible { alert.beginSheetModal(for: window, completionHandler: open) }
        else { open(DialogPlacement.runModal(alert.window) { alert.runModal() }) }
    }
    #endif
    private func presentError(message: String, details: String? = nil, window: NSWindow? = nil) {
        guard !shuttingDown, onIdle == nil else { return }
        if errorsForSmoke != nil { errorsForSmoke?.append(message + (details.map { "\n" + $0 } ?? "")); return }
        let alert = NSAlert()
        alert.messageText = L10n.text("operation.title")
        alert.informativeText = message + (details.map { "\n\n" + $0 } ?? "")
        if let window = window ?? owner?.window, window.isVisible { alert.beginSheetModal(for: window) }
        else if onIdle == nil { _ = DialogPlacement.runModal(alert.window) { alert.runModal() } }
    }
}

/// macOS privacy, not the file system, refused a move to the Trash.
struct DeletionPrivacyRefusal: Error {}

/// AppKit may deliver a completion after quit already cancelled the same sheet.
@MainActor
private final class FileCommandDecision<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, Never>?
    init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = continuation }
    func resolve(_ value: Value) {
        let pending = continuation; continuation = nil
        pending?.resume(returning: value)
    }
}

/// An information sheet has no Cancel button for Escape to press; this makes Escape close it as
/// OK does. Call `stop()` when the sheet ends.
@MainActor
struct EscapeCloser {
    fileprivate let monitor: Any?
    func stop() { if let monitor { NSEvent.removeMonitor(monitor) } }
}

extension NSAlert {
    @MainActor
    func closingOnEscape(over parent: NSWindow, returnCode: NSApplication.ModalResponse = .alertFirstButtonReturn) -> EscapeCloser {
        let sheet = window
        return EscapeCloser(monitor: NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak parent] event in
            guard event.keyCode == 53, event.window === sheet, let parent,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.function, .numericPad]).isEmpty
            else { return event }
            parent.endSheet(sheet, returnCode: returnCode)
            return nil
        })
    }
}

/// Lets progress through at most once per interval, from any thread; the last report always passes.
final class ProgressThrottle: @unchecked Sendable {
    private let interval: TimeInterval
    private let lock = NSLock()
    private var last = Date.distantPast
    init(interval: TimeInterval) { self.interval = interval }
    func due(final: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        guard final || now.timeIntervalSince(last) >= interval else { return false }
        last = now
        return true
    }
}

/// Properties: a window that can be moved, with the item's icon and name, what is known about it
/// and the buttons. Not a sheet nor modal: the folder behind stays usable.
@MainActor
final class PropertiesWindow: DialogWindowController {
    /// What Cancel, Escape and the close button answer when there is something to cancel.
    static let cancel = NSApplication.ModalResponse(NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1)
    static let width: CGFloat = 440

    /// The scrolling text of the details: sized by constraints, since it lives in a stack.
    static func detailsView() -> (NSScrollView, NSTextView) {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: 210))
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let text = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        text.isEditable = false
        text.drawsBackground = false
        text.font = .systemFont(ofSize: NSFont.systemFontSize)
        text.textColor = .labelColor
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.minSize = NSSize(width: 0, height: 0)
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.setAccessibilityLabel(L10n.text("command.properties"))
        scroll.documentView = text
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.widthAnchor.constraint(equalToConstant: width).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 210).isActive = true
        return (scroll, text)
    }

    let details: NSTextView
    /// Called when the window is gone, however it closed.
    var closed: (() -> Void)?
    private var completion: ((NSApplication.ModalResponse) -> Void)?
    private let dismissal: NSApplication.ModalResponse

    /// `extras`: the second and third buttons (Permissions, Finder tags), answered as an alert's.
    init(name: String, icon: NSImage?, details: NSTextView, content: [NSView], extras: [String], cancels: Bool,
         completion: @escaping (NSApplication.ModalResponse) -> Void) {
        self.details = details
        self.completion = completion
        dismissal = cancels ? Self.cancel : .alertFirstButtonReturn
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width + 40, height: 300),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = name + " — " + L10n.text("command.properties")
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        super.init(window: window)
        window.delegate = self

        let image = NSImageView(image: icon ?? NSImage())
        image.imageScaling = .scaleProportionallyUpOrDown
        image.translatesAutoresizingMaskIntoConstraints = false
        image.widthAnchor.constraint(equalToConstant: 48).isActive = true
        image.heightAnchor.constraint(equalToConstant: 48).isActive = true
        image.setAccessibilityElement(false)
        let title = NSTextField(wrappingLabelWithString: name)
        title.font = .boldSystemFont(ofSize: NSFont.systemFontSize + 2)
        title.maximumNumberOfLines = 3
        title.lineBreakMode = .byTruncatingMiddle
        title.isSelectable = true
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [image, title])
        header.orientation = .horizontal; header.alignment = .centerY; header.spacing = 12

        func button(_ text: String, _ code: NSApplication.ModalResponse) -> NSButton {
            let button = NSButton(title: text, target: self, action: #selector(answer(_:)))
            button.tag = code.rawValue
            return button
        }
        var rows: [NSView] = [header] + content
        if !extras.isEmpty {
            let codes: [NSApplication.ModalResponse] = [.alertSecondButtonReturn, .alertThirdButtonReturn]
            let row = NSStackView(views: zip(extras, codes).map { button($0, $1) })
            row.orientation = .horizontal; row.spacing = 8
            rows.append(row)
        }
        let confirm = button(L10n.text("dialog.confirm"), .alertFirstButtonReturn)
        confirm.keyEquivalent = "\r"
        let cancelButton = button(L10n.text("dialog.cancel"), Self.cancel)
        cancelButton.keyEquivalent = "\u{1b}"
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let last = NSStackView(views: [spacer] + (cancels ? [cancelButton] : []) + [confirm])
        last.orientation = .horizontal; last.spacing = 8
        rows.append(last)

        let stack = NSStackView(views: rows)
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        stack.setCustomSpacing(14, after: header)
        if let before = rows.dropLast().last { stack.setCustomSpacing(16, after: before) }
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for row in [header, last] { row.widthAnchor.constraint(equalToConstant: Self.width).isActive = true }
        let root = NSView()
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor), stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor), stack.trailingAnchor.constraint(equalTo: root.trailingAnchor)
        ])
        window.contentView = root
        window.setContentSize(root.fittingSize)
        window.initialFirstResponder = confirm
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    @objc private func answer(_ sender: NSButton) { finish(NSApplication.ModalResponse(sender.tag)) }
    /// Escape.
    override func cancelOperation(_ sender: Any?) { finish(dismissal) }

    /// Answers once and closes; also what the graphical tests press.
    func finish(_ response: NSApplication.ModalResponse) {
        guard let completion else { return }
        self.completion = nil
        // A comment being typed is taken as it is.
        window?.makeFirstResponder(nil)
        completion(response)
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        // The close button.
        if let completion { self.completion = nil; completion(dismissal) }
        closed?()
        closed = nil
    }
}

/// Locked and Comments in Properties. The values arrive from a read away from the main thread;
/// until then (and for an item the system locked) the controls wait.
@MainActor
final class PropertiesFinderFields {
    struct Loaded: Sendable { let locked: Bool; let systemLocked: Bool; let comment: String; let inode: UInt64; let device: Int32 }
    let locked = NSButton(checkboxWithTitle: L10n.text("properties.locked"), target: nil, action: nil)
    let commentsTitle = NSTextField(labelWithString: L10n.text("properties.comments"))
    let comment = NSTextView()
    let commentsScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 440, height: 70))
    private(set) var loaded: Loaded?

    init() {
        locked.toolTip = L10n.text("properties.locked_help")
        locked.setAccessibilityHelp(L10n.text("properties.locked_help"))
        locked.isEnabled = false
        comment.isEditable = false
        comment.isRichText = false
        comment.font = .systemFont(ofSize: NSFont.systemFontSize)
        comment.setAccessibilityLabel(L10n.text("properties.comments"))
        commentsScroll.hasVerticalScroller = true
        commentsScroll.borderType = .bezelBorder
        comment.frame.size.width = commentsScroll.contentSize.width
        comment.autoresizingMask = [.width]
        comment.textContainer?.widthTracksTextView = true
        commentsScroll.documentView = comment
        commentsScroll.translatesAutoresizingMaskIntoConstraints = false
        commentsScroll.widthAnchor.constraint(equalToConstant: 440).isActive = true
        commentsScroll.heightAnchor.constraint(equalToConstant: 70).isActive = true
    }

    func load(_ url: URL) {
        Task { [weak self] in
            let values = await Task.detached(priority: .userInitiated) { () -> Loaded? in
                var info = stat()
                guard lstat(url.path, &info) == 0 else { return nil }
                return Loaded(locked: FinderMetadata.isLocked(url), systemLocked: FinderMetadata.isSystemLocked(url),
                              comment: FinderMetadata.comment(url), inode: info.st_ino, device: info.st_dev)
            }.value
            guard let self, let values else { return }
            self.loaded = values
            self.locked.state = values.locked ? .on : .off
            self.locked.isEnabled = !values.systemLocked
            self.comment.string = values.comment
            self.comment.isEditable = !values.systemLocked
        }
    }
}
