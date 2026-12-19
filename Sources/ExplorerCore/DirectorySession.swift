// SPDX-License-Identifier: Apache-2.0
import Foundation

/// An error that carries its own message for the person (a remote server's, already translated).
public protocol PresentableFailure: Error {
    var presentableMessage: String { get }
}

public struct DirectoryFailure: Sendable {
    public enum Reason: Sendable { case permission, notFound, notDirectory, other }
    public let path: String
    public let reason: Reason
    public let diagnostic: String
    public let cloudReason: CloudFailure.Reason?
    /// The reading gave up waiting (the app's own limit, or the system's).
    public let isTimeout: Bool
    /// The message of a `PresentableFailure`, shown as it is.
    public let presentable: String?

    public init(path: String, error: any Error) {
        self.path = path
        presentable = (error as? PresentableFailure)?.presentableMessage
        diagnostic = error.localizedDescription
        cloudReason = (error as? CloudFailure)?.reason
        let ns = error as NSError
        let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError
        isTimeout = [ns, underlying].contains { $0?.domain == NSPOSIXErrorDomain && $0?.code == Int(ETIMEDOUT) }
        if ns.domain == NSCocoaErrorDomain && ns.code == CocoaError.fileReadNoPermission.rawValue {
            reason = .permission
        } else if ns.domain == NSCocoaErrorDomain && [CocoaError.fileNoSuchFile.rawValue, CocoaError.fileReadNoSuchFile.rawValue].contains(ns.code) {
            reason = .notFound
        } else if (ns.domain == NSPOSIXErrorDomain && ns.code == Int(POSIXErrorCode.ENOTDIR.rawValue)) ||
                  (underlying?.domain == NSPOSIXErrorDomain && underlying?.code == Int(POSIXErrorCode.ENOTDIR.rawValue)) {
            reason = .notDirectory
        } else { reason = .other }
    }
}

/// Owns one navigation session. History is committed only after a successful listing.
@MainActor
public final class DirectorySession {
    public private(set) var history: NavigationHistory
    /// The folder being read, while a reading is under way (the history moves there once it is read).
    public private(set) var loadingURL: URL?
    public private(set) var entries: [FileEntry] = []
    public private(set) var isLoading = false
    public private(set) var isAutoRefreshing = false
    public var blocksInteraction: Bool { isLoading && !isAutoRefreshing }
    public private(set) var failure: DirectoryFailure?
    public var errorMessage: String? { failure.map { "\($0.path): \($0.diagnostic)" } }
    public private(set) var showHidden = false
    public var onChange: (() -> Void)?
    public var onWillAutoRefresh: (() -> Void)?
    public var onWillApplyAutoRefresh: (() -> Void)?
    private let reader: any DirectoryReading
    private let observer: (any DirectoryChangeObserving)?
    private var watchedPath: String?
    private var watchGeneration = 0
    private var refreshTask: Task<Void, Never>?
    private var refreshAfterLoading = false
    private var observationEnabled = true
    private var generation = 0
    /// Items taken out by `forget`, with the last reading that had begun by then. A reading that
    /// began before an item was removed may still list it, and must not bring it back.
    private var forgotten: [String: Int] = [:]
    /// Items put in by `replace` (a rename shown at once), kept the same way: a reading that
    /// began before the rename lists the old name, and must not undo what is on screen.
    private var placed: [String: (entry: FileEntry, reading: Int)] = [:]
    private var task: Task<Void, Never>?
    /// The selection asked for by a reading still under way (an item revealed from outside), so a
    /// reload of the same folder that replaces that reading keeps it.
    private var pendingSelection: (path: String, paths: Set<String>)?

    public init(url: URL, reader: any DirectoryReading = DirectoryReader(), observer: (any DirectoryChangeObserving)? = nil, showHidden: Bool = false) {
        history = NavigationHistory(url: url)
        self.showHidden = showHidden
        self.reader = reader
        self.observer = observer
    }

    public func forgetCloudHistory(_ id: UUID) { history.forgetCloudConnection(id) }

    /// A protected folder was locked (or took another name): the places inside it leave the
    /// history, and a tab that was inside reads `fallback` instead, with `selection` selected.
    @discardableResult
    public func leave(where gone: @escaping (URL) -> Bool, to fallback: URL, selecting selection: Set<String>) -> Task<Void, Never>? {
        let wasLoadingGone = loadingURL.map(gone) == true
        guard history.leave(where: gone, to: fallback, selecting: selection) || wasLoadingGone else { return nil }
        entries = []
        return navigate(.reload, selecting: selection)
    }

    public func remember(selection: Set<String>, scrollOffset: Double) {
        history.remember(selection: selection, scrollOffset: scrollOffset)
    }

    public func cancelLoading() {
        pendingSelection = nil
        generation += 1
        task?.cancel()
        task = nil
        isLoading = false
        isAutoRefreshing = false
        observationEnabled = false
        stopWatching()
    }

    @discardableResult
    public func navigate(_ action: NavigationAction, selecting selection: Set<String>? = nil) -> Task<Void, Never> {
        performNavigation(action, automatic: false, selection: selection)
    }

    /// Only used by the workspace's guarded first-restore fallback. The unavailable location
    /// must not become a Back entry, and a failed fallback must not revive its stale selection.
    @discardableResult
    func restoreInitialLocation(to url: URL) -> Task<Void, Never> {
        stopWatching()
        history = NavigationHistory(url: url)
        entries = []
        return navigate(.reload)
    }

    /// Puts back a history kept before (a drag that opened folders and was cancelled): its
    /// folder is read again, as Back would, with its selection, scroll position and Forward.
    @discardableResult
    public func restore(_ saved: NavigationHistory) -> Task<Void, Never> {
        performNavigation(.reload, automatic: false, replacing: saved)
    }

    private func performNavigation(_ action: NavigationAction, automatic: Bool, selection: Set<String>? = nil,
                                   replacing saved: NavigationHistory? = nil) -> Task<Void, Never> {
        var candidate = saved ?? history
        switch action {
        case .visit(let url): candidate.visit(url)
        case .back: candidate.goBack()
        case .forward: candidate.goForward()
        case .up: candidate.goUp()
        case .reload: break
        }
        if let selection {
            candidate.remember(selection: selection, scrollOffset: 0)
            pendingSelection = (candidate.current.url.explorerIdentity, selection)
        } else if saved == nil, case .reload = action, isLoading, let pending = pendingSelection,
                  pending.path == candidate.current.url.explorerIdentity {
            candidate.remember(selection: pending.paths, scrollOffset: candidate.current.scrollOffset)
        } else {
            pendingSelection = nil
        }
        if candidate.current.url.explorerIdentity != history.current.url.explorerIdentity { stopWatching() }
        generation += 1
        let request = generation
        task?.cancel()
        isLoading = true
        loadingURL = candidate.current.url
        isAutoRefreshing = automatic
        failure = nil
        ensureWatching(candidate.current.url)
        onChange?()
        let reader = reader, hidden = showHidden
        let destination = candidate
        let next = Task { [weak self] in
            do {
                let result = try await reader.entries(at: destination.current.url, showHidden: hidden)
                guard let self, request == self.generation else { return }
                var committed = destination
                if automatic {
                    self.onWillApplyAutoRefresh?()
                    committed.remember(selection: self.history.current.selectedPaths, scrollOffset: self.history.current.scrollOffset)
                }
                self.pendingSelection = nil
                self.history = committed
                // A reading begun after the removal is the truth; older ones are filtered.
                self.forgotten = self.forgotten.filter { $0.value >= request }
                self.placed = self.placed.filter { $0.value.reading >= request }
                var listed = self.forgotten.isEmpty ? result : result.filter { self.forgotten[$0.id] == nil }
                if !self.placed.isEmpty {
                    let present = Set(listed.map(\.id))
                    listed.append(contentsOf: self.placed.values.map(\.entry).filter { !present.contains($0.id) })
                }
                self.entries = listed
                self.history.remember(selection: self.history.current.selectedPaths.intersection(Set(result.map(\.id))),
                                      scrollOffset: self.history.current.scrollOffset)
                self.isLoading = false
                self.loadingURL = nil
                self.isAutoRefreshing = false
                self.onChange?()
                self.resumeWatching()
            } catch {
                guard let self, request == self.generation else { return }
                self.pendingSelection = nil
                if automatic { self.onWillApplyAutoRefresh?() }
                self.isLoading = false
                self.loadingURL = nil
                self.isAutoRefreshing = false
                self.failure = DirectoryFailure(path: destination.current.url.explorerIdentity, error: error)
                self.onChange?()
                self.resumeWatching()
            }
        }
        task = next
        return next
    }

    public func toggleHidden() {
        showHidden.toggle()
        navigate(.reload)
    }

    private func stopWatching() {
        watchGeneration += 1
        observer?.stop()
        watchedPath = nil
        refreshTask?.cancel(); refreshTask = nil
        refreshAfterLoading = false
    }

    private func resumeWatching() {
        ensureWatching(history.current.url)
        if refreshAfterLoading { refreshAfterLoading = false; scheduleRefresh() }
    }

    private func ensureWatching(_ url: URL) {
        // Inside a ZIP, the folder that holds it: the ZIP changes by being written anew.
        let url = url.explorerLocalItem.map { url.isFileURL ? $0 : $0.deletingLastPathComponent() } ?? url
        guard url.isFileURL else { if watchedPath != nil { stopWatching() }; return }
        guard observationEnabled, let observer else { return }
        if watchedPath != url.path {
            stopWatching()
            let request = watchGeneration
            watchedPath = url.path
            observer.watch(url) { [weak self] in
                guard let self, self.observationEnabled, request == self.watchGeneration else { return }
                self.scheduleRefresh()
            }
        }
    }

    /// Drops items known to be gone from the listing at hand, ahead of the reading that confirms
    /// it: a large folder takes seconds to read again. False when none of them was listed.
    @discardableResult
    public func forget(_ ids: Set<String>) -> Bool {
        for id in ids { forgotten[id] = generation }
        let kept = entries.filter { !ids.contains($0.id) }
        guard kept.count != entries.count else { return false }
        entries = kept
        history.remember(selection: history.current.selectedPaths.subtracting(ids), scrollOffset: history.current.scrollOffset)
        return true
    }

    /// Puts an item's new name in the listing at hand, ahead of the reading that confirms it.
    /// False when the item was not listed.
    @discardableResult
    public func replace(_ id: String, with entry: FileEntry) -> Bool {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return false }
        if id != entry.id {
            forgotten[id] = generation
            forgotten[entry.id] = nil
            placed[id] = nil
            placed[entry.id] = (entry, generation)
        }
        entries.removeAll { $0.id == entry.id }
        entries[min(index, entries.count - 1)] = entry
        var selection = history.current.selectedPaths
        if selection.remove(id) != nil { selection.insert(entry.id) }
        history.remember(selection: selection, scrollOffset: history.current.scrollOffset)
        return true
    }

    /// Reloads the current folder the way a watched change does: the view stays usable and keeps
    /// its selection and scroll position. For changes that do not move or rename anything, such as
    /// asking iCloud to download an item.
    public func refreshKeepingView() {
        if isLoading { refreshAfterLoading = true; return }
        onWillAutoRefresh?()
        _ = performNavigation(.reload, automatic: true)
    }

    private func scheduleRefresh() {
        guard refreshTask == nil else { return }
        let request = watchGeneration
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self, self.observationEnabled, request == self.watchGeneration else { return }
            self.refreshTask = nil
            if self.isLoading { self.refreshAfterLoading = true; return }
            self.onWillAutoRefresh?()
            _ = self.performNavigation(.reload, automatic: true)
        }
    }
}
