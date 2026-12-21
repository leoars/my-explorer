// SPDX-License-Identifier: Apache-2.0
import Foundation
import Darwin
import os

public struct StorageDeletionPlan: Codable, Sendable {
    public let schemaVersion: Int
    public let id: UUID
    public let expiresAt: Date
    public let sources: [URL]
    public let itemCount: Int
    public let recursive: Bool
}
public struct StorageDeletionResult: Codable, Sendable {
    /// A local directory counts as one Trash operation; cloud entries count individually.
    public let completed: [URL]
}
public struct StorageDeletionFailure: Error, Codable, Sendable {
    public enum Reason: String, Codable, Sendable {
        case invalidPlan, expiredPlan, reusedPlan, recursiveRequired, unsafePath, unsupportedEntry
        case limitExceeded, notFound, changed, cancelled, notAuthorized, io, cloud, indeterminate
        /// The file system refused the move to the Trash to this user (an item owned by another user,
        /// or a folder this user may not change). The window can retry it with the administrator.
        case permissionDenied
    }
    public let reason: Reason
    public let completed: [URL]
    public let indeterminate: [URL]
    public let cloudReason: CloudFailure.Reason?
    /// For diagnosis only: which system call or system error became `.io`, as error domains and
    /// codes, never a name or a path. It is logged and shown by a failing test; it is not encoded.
    public var origin: String? = nil
    private enum CodingKeys: String, CodingKey { case reason, completed, indeterminate, cloudReason }
    public init(_ reason: Reason, completed: [URL] = [], indeterminate: [URL] = [], cloudReason: CloudFailure.Reason? = nil,
                origin: String? = nil) {
        self.reason = reason; self.completed = completed; self.indeterminate = indeterminate; self.cloudReason = cloudReason
        self.origin = origin
    }
    /// `.io` from a system call that just failed: keeps its name and `errno`.
    static func io(_ call: String, _ code: Int32 = errno) -> StorageDeletionFailure {
        StorageDeletionFailure(.io, origin: "\(call) errno \(code)")
    }
    /// The type, domain and code of an error and of the errors under it, outermost first.
    static func origin(of error: any Error) -> String {
        var parts = [String(describing: type(of: error))]
        var current: NSError? = error as NSError
        while let next = current, parts.count < 6 {
            parts.append("\(next.domain) \(next.code)")
            current = next.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return parts.joined(separator: " < ")
    }
}
public protocol StorageTrash: Sendable {
    func trash(_ url: URL) async throws
    func trashReturningURL(_ url: URL) async throws -> URL?
}
public extension StorageTrash {
    func trashReturningURL(_ url: URL) async throws -> URL? {
        try await trash(url)
        return nil
    }
}
public struct SystemStorageTrash: StorageTrash {
    public init() {}
    public func trash(_ url: URL) async throws {
        _ = try await trashReturningURL(url)
    }
    public func trashReturningURL(_ url: URL) async throws -> URL? {
        // Foundation is the only deletion mechanism. No permanent-delete fallback.
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            do { try LocalTransferRecovery.assertExportable(url) }
            catch { throw StorageDeletionFailure(Task.isCancelled ? .cancelled : .unsupportedEntry) }
            var result: NSURL?
            // Two items sent at once to a volume that has no Trash folder yet (a disk just mounted)
            // both try to create it, and the one that loses is told the folder is not there. The
            // item did not move: it is sent again, a few times, while it is still in its place.
            for attempt in 0... {
                do { try FileManager.default.trashItem(at: url, resultingItemURL: &result); break }
                catch where Self.isPermissionFailure(error) { throw StorageDeletionFailure(.permissionDenied) }
                catch where attempt < Self.trashFolderRetries && Self.isMissingTrashFolder(error) {
                    var info = Darwin.stat()
                    guard lstat(url.path, &info) == 0 else { throw error }
                    try Task.checkCancellation()
                    usleep(20_000 << UInt32(attempt))
                }
            }
            return result as URL?
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
    static let trashFolderRetries = 4
    /// "Feature unsupported" over "directory not found" (`dirNFErr`): what `trashItem` answers when
    /// the Trash folder of the volume was being created by another call at that moment.
    static func isMissingTrashFolder(_ error: any Error) -> Bool {
        let error = error as NSError
        guard error.domain == NSCocoaErrorDomain, error.code == NSFeatureUnsupportedError,
              let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError else { return false }
        return underlying.domain == NSOSStatusErrorDomain && underlying.code == -120
    }
    static func isPermissionFailure(_ error: any Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain, error.code == NSFileWriteNoPermissionError { return true }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(EACCES) || error.code == Int(EPERM) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError { return isPermissionFailure(underlying) }
        return false
    }
}

/// Plans are process-local capabilities. The decoded preview cannot supply or replace a snapshot.
/// Filesystem snapshots reduce races but cannot make Foundation Trash atomic against noncooperating writers.
public actor StorageDeletionService {
    public struct Limits: Sendable {
        public let entries: Int
        public let depth: Int
        public init(entries: Int = 10_000, depth: Int = 64) { self.entries = entries; self.depth = depth }
    }
    private let clientFactory: @Sendable (UUID) async throws -> CloudStorageClient
    private let trashLibrary: TrashLibrary?
    private let trash: any StorageTrash
    private let clock: @Sendable () -> Date
    private let limits: Limits
    private let lifetime: TimeInterval
    private var plans: [UUID: DeletionStoredPlan] = [:]
    private var consumed: [UUID: Date] = [:]
    private var revoked: Set<UUID> = []
    private var running: Set<UUID> = []
    /// Plans in which an item failed while others were under way.
    private var stopping: Set<UUID> = []

    public init(clientFactory: @escaping @Sendable (UUID) async throws -> CloudStorageClient,
                trash: any StorageTrash = SystemStorageTrash(), clock: @escaping @Sendable () -> Date = { Date() },
                limits: Limits = .init(), planLifetime: TimeInterval = 300, trashLibrary: TrashLibrary? = nil) {
        self.trashLibrary = trashLibrary
        self.clientFactory = clientFactory; self.trash = trash; self.clock = clock
        self.limits = limits; lifetime = planLifetime
    }
    /// What a plan will remove, while it is still to be carried out.
    public func sources(ofPlan id: UUID) -> [URL]? { plans[id]?.preview.sources }
    public func discard(planID: UUID) {
        plans.removeValue(forKey: planID)
        if running.contains(planID) { revoked.insert(planID) }
    }
    private func prune() {
        let now = clock()
        plans = plans.filter { $0.value.preview.expiresAt > now }
        consumed = consumed.filter { $0.value > now || running.contains($0.key) }
    }

    /// Optional additional restriction: exactly these remote objects and observed versions may be planned.
    /// Material folder markers count; virtual directories do not. Execution still revalidates and authorizes.
    /// `entryLimit` replaces the service's item limit for this plan (the application's own window
    /// allows far more than automation does); the depth limit always applies.
    public func plan(sources: [URL], recursive: Bool = false,
                     expectedRemoteVersions: [URL: String]? = nil, entryLimit: Int? = nil) async throws -> StorageDeletionPlan {
        let limits = Limits(entries: entryLimit ?? self.limits.entries, depth: self.limits.depth)
        do {
            try Self.cancel()
            guard !sources.isEmpty, limits.entries > 0, limits.depth >= 0, lifetime > 0 else { throw StorageDeletionFailure(.invalidPlan) }
            prune()
            guard plans.count < 128, consumed.count < 1024 else { throw StorageDeletionFailure(.limitExceeded) }
            var roots: [DeletionRoot] = []
            var count = 0
            // Overlap among local roots is found through sets (a root, or any folder holding a
            // root), so planning thousands of selected items stays linear.
            var localRoots = Set<String>(), localAncestors = Set<String>()
            var remoteRoots: [URL] = []
            let snapshots = try await Self.localSnapshots(sources, limits: limits)
            for (index, source) in sources.enumerated() {
                try Self.cancel()
                let root: DeletionRoot
                if source.isFileURL {
                    guard let snapshot = snapshots[index] else { throw StorageDeletionFailure(.invalidPlan) }
                    if snapshot.directory && !recursive { throw StorageDeletionFailure(.recursiveRequired) }
                    root = .local(snapshot)
                } else if let remote = RemoteLocation.parse(source) {
                    try Self.key(remote.key)
                    if remote.key.hasSuffix("/") && !recursive { throw StorageDeletionFailure(.recursiveRequired) }
                    let client = try await clientFactory(remote.connectionID)
                    guard client.connection.id == remote.connectionID else { throw StorageDeletionFailure(.unsafePath) }
                    let objects = try await inventory(client: client, key: remote.key, limits: limits)
                    guard !objects.isEmpty else { throw StorageDeletionFailure(.notFound) }
                    root = .remote(source, client.connection, remote.key, objects)
                } else { throw StorageDeletionFailure(.unsafePath) }
                if root.url.isFileURL {
                    let path = root.url.path
                    let ancestors = Self.ancestors(of: path)
                    guard !localRoots.contains(path), !localAncestors.contains(path), !ancestors.contains(where: localRoots.contains) else {
                        throw StorageDeletionFailure(.unsafePath)
                    }
                    localRoots.insert(path); localAncestors.formUnion(ancestors)
                } else {
                    guard !remoteRoots.contains(where: { Self.overlap($0, root.url) }) else { throw StorageDeletionFailure(.unsafePath) }
                    remoteRoots.append(root.url)
                }
                count += root.count
                guard count <= limits.entries else { throw StorageDeletionFailure(.limitExceeded) }
                roots.append(root)
            }
            try Self.cancel()
            if let expectedRemoteVersions {
                guard expectedRemoteVersions.count <= limits.entries else { throw StorageDeletionFailure(.limitExceeded) }
                var expected: [URL: String] = [:], actual: [URL: String] = [:]
                for (url, version) in expectedRemoteVersions {
                    guard let remote = RemoteLocation.parse(url) else { throw StorageDeletionFailure(.unsafePath) }
                    try Self.key(remote.key)
                    let canonical = RemoteLocation.url(connectionID: remote.connectionID, key: remote.key)
                    guard !version.isEmpty, expected.updateValue(version, forKey: canonical) == nil else {
                        throw StorageDeletionFailure(.changed)
                    }
                }
                for root in roots {
                    if case .remote(_, let connection, _, let objects) = root {
                        for object in objects {
                            guard let version = object.version, !version.isEmpty else { throw StorageDeletionFailure(.changed) }
                            actual[RemoteLocation.url(connectionID: connection.id, key: object.key)] = version
                        }
                    }
                }
                guard actual == expected else { throw StorageDeletionFailure(.changed) }
            }
            let preview = StorageDeletionPlan(schemaVersion: 1, id: UUID(), expiresAt: clock().addingTimeInterval(lifetime),
                                              sources: roots.map(\.url), itemCount: count, recursive: recursive)
            guard plans.count < 128 else { throw StorageDeletionFailure(.limitExceeded) }
            plans[preview.id] = DeletionStoredPlan(preview: preview, roots: roots, limits: limits)
            return preview
        } catch { throw Self.failure(error) }
    }

    /// `progress` hears how many planned items are gone so far, out of the plan's total.
    public func execute(planID: UUID, undoHistory: LocalTransferService? = nil,
                        progress: (@Sendable (_ completed: Int, _ total: Int) async -> Void)? = nil,
                        authorizationCheck: @escaping @Sendable (URL) async -> Bool) async throws -> StorageDeletionResult {
        try Self.cancel()
        guard consumed[planID] == nil else { throw StorageDeletionFailure(.reusedPlan) }
        guard let plan = plans.removeValue(forKey: planID) else { throw StorageDeletionFailure(.invalidPlan) }
        consumed[planID] = plan.preview.expiresAt
        running.insert(planID)
        defer { running.remove(planID); revoked.remove(planID); stopping.remove(planID) }
        // No suspension precedes consumption: concurrent execution cannot replay the plan.
        guard clock() < plan.preview.expiresAt else { throw StorageDeletionFailure(.expiredPlan) }
        let completed = DeletionCompleted()
        let limits = plan.limits, total = plan.preview.itemCount
        var done = 0
        do {
            let localRoots = plan.roots.compactMap { root -> DeletionLocalSnapshot? in if case .local(let value) = root { value } else { nil } }
            if localRoots.count > 1, localRoots.count == plan.roots.count {
                // Items on this Mac go to the Trash several at a time, each with every check of its
                // own: the Trash, and above all iCloud Drive, spend most of the time waiting.
                // Two items of the same name never go at once: the Trash picks a free name for each.
                try await withThrowingTaskGroup(of: (Int, String).self) { group in
                    var pending = localRoots.makeIterator(), held: DeletionLocalSnapshot?
                    var names = Set<String>(), inFlight = 0
                    func start() -> Bool {
                        guard inFlight < Self.concurrentTrashItems, let expected = held ?? pending.next() else { return false }
                        let name = expected.source.lastPathComponent.precomposedStringWithCanonicalMapping.lowercased()
                        guard !names.contains(name) else { held = expected; return false }
                        held = nil; names.insert(name); inFlight += 1
                        group.addTask {
                            try await self.trashLocal(expected, planID: planID, limits: limits, undoHistory: undoHistory,
                                                      authorizationCheck: authorizationCheck, completed: completed, done: completed.count, total: total)
                            return (expected.items.count, name)
                        }
                        return true
                    }
                    while start() {}
                    // After a failure nothing new starts and no item still being checked moves; one
                    // already handed to the Trash finishes and is recorded for undo.
                    var failure: (any Error)?
                    while !group.isEmpty {
                        do {
                            guard let (count, name) = try await group.next() else { break }
                            inFlight -= 1; names.remove(name)
                            done += count
                            await progress?(done, total)
                            if failure == nil { while start() {} }
                        } catch {
                            inFlight -= 1
                            // The names of failed items stay taken: nothing new starts anyway.
                            if failure == nil { failure = error; stopping.insert(planID) }
                        }
                    }
                    if let failure { throw failure }
                }
                return StorageDeletionResult(completed: completed.values)
            }
            for root in plan.roots {
                try active(planID)
                switch root {
                case .local(let expected):
                    try await trashLocal(expected, planID: planID, limits: limits, undoHistory: undoHistory,
                                         authorizationCheck: authorizationCheck, completed: completed, done: done, total: total)
                    done += expected.items.count
                    await progress?(done, total)
                case .remote(let source, let connection, let key, let expected):
                    let id = connection.id
                    let client = try await clientFactory(id)
                    guard client.connection == connection else {
                        throw StorageDeletionFailure(.changed)
                    }
                    let current = try await inventory(client: client, key: key, limits: limits)
                    guard !current.isEmpty else { throw StorageDeletionFailure(.notFound) }
                    guard DeletionRemoteInventory.matches(current, expected) else {
                        throw StorageDeletionFailure(.changed)
                    }
                    for object in DeletionRemoteInventory.ordered(expected, descending: true) {
                        try active(planID)
                        let url = RemoteLocation.url(connectionID: id, key: object.key)
                        guard let actual = try await client.stat(key: object.key) else { throw StorageDeletionFailure(.notFound) }
                        guard DeletionRemoteInventory.sameObject(actual, object), let version = actual.version else {
                            throw StorageDeletionFailure(.changed)
                        }
                        guard await authorizationCheck(url) else { throw StorageDeletionFailure(.notAuthorized) }
                        try active(planID)
                        var backup: S3DeletedItem?
                        if undoHistory != nil, connection.provider == .s3 {
                            backup = try await S3DeletedItem.capture(actual, version: version, client: client, factory: clientFactory)
                            guard await authorizationCheck(url) else { throw StorageDeletionFailure(.notAuthorized) }
                            try active(planID)
                        }
                        switch try await client.delete(key: object.key, matchingVersion: version) {
                        case .acknowledged:
                            if let backup { await undoHistory?.recordS3Trash(backup, group: planID) }
                            completed.append(url)
                            done += 1
                            await progress?(done, total)
                        case .absent: throw StorageDeletionFailure(.notFound)
                        case .changed:
                            throw StorageDeletionFailure(.changed)
                        case .indeterminate:
                            if let backup { await undoHistory?.recordS3Trash(backup, group: planID) }
                            throw StorageDeletionFailure(.indeterminate, indeterminate: [url])
                        }
                    }
                    if key.hasSuffix("/") {
                        try active(planID)
                        let remaining = try await inventory(client: client, key: key, limits: limits)
                        guard remaining.isEmpty else {
                            throw StorageDeletionFailure(.changed)
                        }
                    }
                    _ = source
                }
            }
            return StorageDeletionResult(completed: completed.values)
        } catch {
            let failure = Self.failure(error)
            Self.log.error("Deletion stopped after \(done, privacy: .public) of \(total, privacy: .public): \(String(describing: failure.reason), privacy: .public) (\(String(describing: type(of: error)), privacy: .public)) origin: \(failure.origin ?? "-", privacy: .public)")
            throw StorageDeletionFailure(failure.reason, completed: completed.values, indeterminate: failure.indeterminate, cloudReason: failure.cloudReason,
                                         origin: failure.origin)
        }
    }

    /// Moves one planned local item to the Trash after checking it again, exactly as planned.
    private func trashLocal(_ expected: DeletionLocalSnapshot, planID: UUID, limits: Limits, undoHistory: LocalTransferService?,
                            authorizationCheck: @escaping @Sendable (URL) async -> Bool, completed: DeletionCompleted,
                            done: Int, total: Int) async throws {
        // One Trash mutation covers the whole subtree: authorize every planned entry first.
        for url in expected.items.keys.sorted(by: { $0.path < $1.path }) {
            guard await authorizationCheck(url) else { throw StorageDeletionFailure(.notAuthorized) }
            try active(planID)
        }
        let actual = try await Self.offMain { try DeletionLocalSnapshot.capture(expected.source, limits: limits) }
        guard actual == expected else { Self.logChange(expected, actual, done: done, total: total, stage: "rescan"); throw StorageDeletionFailure(.changed) }
        // Recheck grants after the filesystem scan; authorization can be revoked while it runs.
        for url in expected.items.keys.sorted(by: { $0.path < $1.path }) {
            guard await authorizationCheck(url) else { throw StorageDeletionFailure(.notAuthorized) }
            try active(planID)
        }
        // A callback can itself modify the target. Reject such changes before the mutation.
        let finalSnapshot = try await Self.offMain { try DeletionLocalSnapshot.capture(expected.source, limits: limits) }
        guard finalSnapshot == expected else { Self.logChange(expected, finalSnapshot, done: done, total: total, stage: "final"); throw StorageDeletionFailure(.changed) }
        guard await authorizationCheck(expected.source) else { throw StorageDeletionFailure(.notAuthorized) }
        try active(planID)
        try await Self.offMain {
            do { try LocalTransferRecovery.assertExportable(expected.source) }
            catch { throw StorageDeletionFailure(Task.isCancelled ? .cancelled : .unsupportedEntry) }
        }
        try active(planID)
        if undoHistory != nil || trashLibrary != nil {
            // Another item of this deletion failed: whatever has not reached the Trash stays.
            guard !stopping.contains(planID) else { throw StorageDeletionFailure(.cancelled) }
            let original = try TrashRestoreOrigin(expected.source)
            let location: URL?
            do { location = try await trash.trashReturningURL(expected.source) } catch { throw Self.failure(error, stage: "trash") }
            if let location {
                await undoHistory?.recordTrash(original, at: location, group: planID)
                completed.append(expected.source)
                // The item is already in the Trash: its receipt is written even if the operation was cancelled.
                if let trashLibrary {
                    do { try await Task.detached { try trashLibrary.record(TrashedItem(origin: original, location: location)) }.value }
                    catch { throw Self.failure(error, stage: "receipt") }
                }
            } else { completed.append(expected.source) }
        } else {
            guard !stopping.contains(planID) else { throw StorageDeletionFailure(.cancelled) }
            do { try await trash.trash(expected.source) } catch { throw Self.failure(error, stage: "trash") }
            completed.append(expected.source)
        }
    }
    /// How many local items go to the Trash at the same time.
    static let concurrentTrashItems = 8

    /// Reads the local sources several at a time, keeping their positions. Each read stops at its
    /// own limit; the plan adds the counts afterwards.
    private static func localSnapshots(_ sources: [URL], limits: Limits) async throws -> [Int: DeletionLocalSnapshot] {
        let local = sources.indices.filter { sources[$0].isFileURL }
        guard !local.isEmpty else { return [:] }
        // Every source is at least one item: a selection over the limit is refused before reading.
        guard sources.count <= limits.entries else { throw StorageDeletionFailure(.limitExceeded) }
        return try await withThrowingTaskGroup(of: (Int, DeletionLocalSnapshot).self) { group in
            var pending = local.makeIterator(), result: [Int: DeletionLocalSnapshot] = [:]
            var count = 0
            func start() -> Bool {
                guard let index = pending.next() else { return false }
                // Each read may use only what the finished reads left of the limit.
                let budget = Limits(entries: max(1, limits.entries - count), depth: limits.depth)
                group.addTask { (index, try await offMain { try DeletionLocalSnapshot.capture(sources[index], limits: budget) }) }
                return true
            }
            for _ in 0..<concurrentTrashItems where !start() { break }
            while let (index, snapshot) = try await group.next() {
                result[index] = snapshot
                count += snapshot.items.count
                guard count <= limits.entries else { throw StorageDeletionFailure(.limitExceeded) }
                _ = start()
            }
            return result
        }
    }

    private func active(_ id: UUID) throws {
        try Self.cancel()
        guard !revoked.contains(id) else { throw StorageDeletionFailure(.notAuthorized) }
    }
    private func inventory(client: CloudStorageClient, key: String, limits: Limits) async throws -> [CloudObject] {
        try Self.key(key)
        if !key.hasSuffix("/") {
            guard let object = try await client.stat(key: key) else { return [] }
            guard object.key.utf8.elementsEqual(key.utf8), object.version != nil else {
                throw StorageDeletionFailure(.changed)
            }
            return [object]
        }
        var results: [Data: CloudObject] = [:]
        var visited: Set<Data> = []
        var queue: [(String, Int)] = [(key, 0)]
        var pages = 0
        while !queue.isEmpty {
            try Self.cancel()
            let (prefix, depth) = queue.removeFirst()
            guard depth <= limits.depth, visited.insert(Data(prefix.utf8)).inserted else { throw StorageDeletionFailure(.limitExceeded) }
            if let marker = try await client.stat(key: prefix) {
                guard marker.key.utf8.elementsEqual(prefix.utf8), marker.version != nil else {
                    throw StorageDeletionFailure(.changed)
                }
                results[Data(prefix.utf8)] = marker
            }
            var token: String?
            var tokens: Set<String> = []
            repeat {
                pages += 1
                guard pages <= limits.entries + 1 else { throw StorageDeletionFailure(.limitExceeded) }
                let page = try await client.list(prefix: prefix, continuationToken: token)
                for object in page.objects {
                    try Self.key(object.key)
                    guard object.key.utf8.starts(with: prefix.utf8) else { throw StorageDeletionFailure(.unsafePath) }
                    if object.key.utf8.elementsEqual(prefix.utf8) { continue }
                    let relative = String(object.key.dropFirst(prefix.count))
                    let trimmed = relative.hasSuffix("/") ? String(relative.dropLast()) : relative
                    guard !trimmed.contains("/"), !trimmed.isEmpty else { throw StorageDeletionFailure(.unsafePath) }
                    if object.isDirectory {
                        guard object.key.hasSuffix("/") else { throw StorageDeletionFailure(.unsafePath) }
                        if !queue.contains(where: { $0.0.utf8.elementsEqual(object.key.utf8) }) { queue.append((object.key, depth + 1)) }
                    } else {
                        guard let actual = try await client.stat(key: object.key), actual.key.utf8.elementsEqual(object.key.utf8), actual.version != nil else {
                            throw StorageDeletionFailure(.changed)
                        }
                        results[Data(object.key.utf8)] = actual
                    }
                    guard results.count + queue.count + visited.count - 1 <= limits.entries else { throw StorageDeletionFailure(.limitExceeded) }
                }
                token = page.nextToken
                if let token, !tokens.insert(token).inserted { throw StorageDeletionFailure(.unsafePath) }
            } while token != nil
        }
        guard results.count <= limits.entries else { throw StorageDeletionFailure(.limitExceeded) }
        return DeletionRemoteInventory.ordered(Array(results.values))
    }
    private static func key(_ key: String) throws {
        let value = key.hasSuffix("/") ? String(key.dropLast()) : key
        guard !value.isEmpty, !value.utf8.contains(0), !value.contains("\\"), !value.contains(":"),
              value.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw StorageDeletionFailure(.unsafePath)
        }
    }
    private static let log = Logger(subsystem: "io.github.leoars.myexplorer", category: "deletion")
    /// Says which part of a planned item changed before it went to the Trash, without its name.
    private static func logChange(_ expected: DeletionLocalSnapshot, _ actual: DeletionLocalSnapshot, done: Int, total: Int, stage: String) {
        var parts: [String] = []
        if actual.source != expected.source { parts.append("source") }
        if actual.ancestors != expected.ancestors { parts.append("ancestors") }
        let missing = Set(expected.items.keys).subtracting(actual.items.keys).count
        let extra = Set(actual.items.keys).subtracting(expected.items.keys).count
        if missing > 0 { parts.append("missing=\(missing)") }
        if extra > 0 { parts.append("extra=\(extra)") }
        for (url, old) in expected.items {
            guard let new = actual.items[url], new != old else { continue }
            if new.inode != old.inode || new.device != old.device { parts.append("inode") }
            if new.type != old.type { parts.append("type") }
            if new.size != old.size { parts.append("size \(old.size)->\(new.size)") }
            if new.mtime != old.mtime || new.mnano != old.mnano { parts.append("mtime \(new.mtime - old.mtime)s") }
            if new.ctime != old.ctime || new.cnano != old.cnano { parts.append("ctime \(new.ctime - old.ctime)s") }
            break
        }
        log.error("Deletion item changed (\(stage, privacy: .public)) after \(done, privacy: .public) of \(total, privacy: .public): \(parts.joined(separator: ", "), privacy: .public)")
    }
    /// Every folder above `path`, up to "/".
    private static func ancestors(of path: String) -> [String] {
        var result: [String] = []
        var current = Substring(path)
        while let slash = current.lastIndex(of: "/") {
            current = current[..<slash]
            result.append(current.isEmpty ? "/" : String(current))
            if current.isEmpty { break }
        }
        return result
    }
    private static func overlap(_ lhs: URL, _ rhs: URL) -> Bool {
        if lhs.isFileURL && rhs.isFileURL {
            return lhs.path == rhs.path || lhs.path.hasPrefix(rhs.path + "/") || rhs.path.hasPrefix(lhs.path + "/")
        }
        guard let a = RemoteLocation.parse(lhs), let b = RemoteLocation.parse(rhs), a.connectionID == b.connectionID else { return false }
        return a.key.utf8.elementsEqual(b.key.utf8) || (a.key.hasSuffix("/") && b.key.utf8.starts(with: a.key.utf8)) || (b.key.hasSuffix("/") && a.key.utf8.starts(with: b.key.utf8))
    }
    private static func cancel() throws { if Task.isCancelled { throw StorageDeletionFailure(.cancelled) } }
    private static func failure(_ error: any Error) -> StorageDeletionFailure {
        if let error = error as? StorageDeletionFailure { return error }
        if let error = error as? CloudFailure { return StorageDeletionFailure(error.reason == .cancelled ? .cancelled : .cloud, cloudReason: error.reason) }
        if error is CancellationError { return StorageDeletionFailure(.cancelled) }
        return StorageDeletionFailure(.io, origin: StorageDeletionFailure.origin(of: error))
    }
    /// The failure of one step of a deletion; a system error in it says which step it was.
    private static func failure(_ error: any Error, stage: String) -> StorageDeletionFailure {
        var failure = Self.failure(error)
        if failure.reason == .io, let origin = failure.origin { failure.origin = "\(stage): \(origin)" }
        return failure
    }
    private static func offMain<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try cancel()
        let worker = Task.detached(priority: .userInitiated) { try cancel(); return try body() }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}
/// Object-storage identities are UTF-8 bytes, not Unicode-normalized Swift String keys.
/// Inventory equality is independent of enumeration/dictionary order and includes every field.
internal enum DeletionRemoteInventory {
    static func sameObject(_ lhs: CloudObject, _ rhs: CloudObject) -> Bool {
        lhs.key.utf8.elementsEqual(rhs.key.utf8) && lhs.size == rhs.size && lhs.modified == rhs.modified &&
        lhs.isDirectory == rhs.isDirectory && lhs.version.map { Data($0.utf8) } == rhs.version.map { Data($0.utf8) }
    }
    static func matches(_ lhs: [CloudObject], _ rhs: [CloudObject]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var expected: [Data: CloudObject] = [:]
        for object in rhs {
            guard expected.updateValue(object, forKey: Data(object.key.utf8)) == nil else { return false }
        }
        var seen = Set<Data>()
        for object in lhs {
            let identity = Data(object.key.utf8)
            guard seen.insert(identity).inserted, let prior = expected[identity], sameObject(object, prior) else { return false }
        }
        return true
    }
    static func ordered(_ objects: [CloudObject], descending: Bool = false) -> [CloudObject] {
        objects.sorted { left, right in
            descending ? right.key.utf8.lexicographicallyPrecedes(left.key.utf8) : left.key.utf8.lexicographicallyPrecedes(right.key.utf8)
        }
    }
}

/// The items already gone, filled by items going to the Trash at the same time.
private final class DeletionCompleted: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    func append(_ url: URL) { lock.lock(); urls.append(url); lock.unlock() }
    var values: [URL] { lock.lock(); defer { lock.unlock() }; return urls }
    var count: Int { lock.lock(); defer { lock.unlock() }; return urls.count }
}
private struct DeletionStoredPlan: Sendable {
    let preview: StorageDeletionPlan; let roots: [DeletionRoot]; let limits: StorageDeletionService.Limits
}
private enum DeletionRoot: Sendable {
    case local(DeletionLocalSnapshot)
    case remote(URL, CloudConnection, String, [CloudObject])
    var url: URL { switch self { case .local(let value): value.source; case .remote(let url, _, _, _): url } }
    var count: Int { switch self { case .local(let value): value.items.count; case .remote(_, _, _, let objects): objects.count } }
}

private struct DeletionIdentity: Equatable, Sendable {
    let device: Int32, inode: UInt64, type: UInt16, size: Int64
    let mtime: Int, mnano: Int, ctime: Int, cnano: Int
    init(_ info: Darwin.stat) {
        device = info.st_dev; inode = info.st_ino; type = info.st_mode & S_IFMT; size = info.st_size
        mtime = info.st_mtimespec.tv_sec; mnano = info.st_mtimespec.tv_nsec
        ctime = info.st_ctimespec.tv_sec; cnano = info.st_ctimespec.tv_nsec
    }
    var ancestor: DeletionAncestor { .init(device: device, inode: inode, type: type) }
}
private struct DeletionAncestor: Equatable, Sendable { let device: Int32; let inode: UInt64; let type: UInt16 }
private struct DeletionLocalSnapshot: Equatable, Sendable {
    let source: URL
    let items: [URL: DeletionIdentity]
    let ancestors: [URL: DeletionAncestor]
    var directory: Bool { items[source]?.type == S_IFDIR }

    static func capture(_ input: URL, limits: StorageDeletionService.Limits) throws -> Self {
        guard input.isFileURL, input.host == nil || input.host == "localhost", input.query == nil, input.fragment == nil else {
            throw StorageDeletionFailure(.unsafePath)
        }
        let source = input.standardizedFileURL
        guard source.path != "/", !source.path.isEmpty else { throw StorageDeletionFailure(.unsafePath) }
        // Foundation canonicalizes /private/var back to /var. Permit only macOS's fixed system aliases,
        // recording their link identity; all user-controlled ancestor links remain forbidden.
        var ancestors: [URL: DeletionAncestor] = [:]
        var parent = URL(fileURLWithPath: "/")
        for part in source.deletingLastPathComponent().pathComponents.dropFirst() {
            parent.appendPathComponent(part)
            var info = Darwin.stat()
            guard lstat(parent.path, &info) == 0 else { throw StorageDeletionFailure(.unsafePath) }
            if info.st_mode & S_IFMT != S_IFDIR {
                let aliases = ["/var": "private/var", "/tmp": "private/tmp", "/etc": "private/etc"]
                guard info.st_mode & S_IFMT == S_IFLNK, let target = aliases[parent.path],
                      let actual = try? FileManager.default.destinationOfSymbolicLink(atPath: parent.path),
                      actual == target || actual == "/" + target else { throw StorageDeletionFailure(.unsafePath) }
            }
            ancestors[parent] = DeletionIdentity(info).ancestor
        }
        let fd = open(source.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw StorageDeletionFailure(.unsafePath) }
        defer { close(fd) }
        var items: [URL: DeletionIdentity] = [:]
        try walk(parentFD: fd, name: source.lastPathComponent, url: source, depth: 0, limits: limits, items: &items)
        // A mounted filesystem root must not be sent to Trash.
        var parentInfo = Darwin.stat()
        guard fstat(fd, &parentInfo) == 0, items[source]?.device == parentInfo.st_dev else { throw StorageDeletionFailure(.unsafePath) }
        for (url, identity) in ancestors {
            var info = Darwin.stat()
            guard lstat(url.path, &info) == 0, DeletionIdentity(info).ancestor == identity else { throw StorageDeletionFailure(.changed) }
        }
        return Self(source: source, items: items, ancestors: ancestors)
    }
    private static func walk(parentFD: Int32, name: String, url: URL, depth: Int,
                             limits: StorageDeletionService.Limits, items: inout [URL: DeletionIdentity]) throws {
        if Task.isCancelled { throw StorageDeletionFailure(.cancelled) }
        guard !LocalTransferRecovery.isProtected(url), !SecureFolderService.holdsOpenFolder(url) else { throw StorageDeletionFailure(.unsupportedEntry) }
        guard depth <= limits.depth, items.count < limits.entries else { throw StorageDeletionFailure(.limitExceeded) }
        var info = Darwin.stat()
        guard fstatat(parentFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw errno == ENOENT ? StorageDeletionFailure(.notFound) : StorageDeletionFailure.io("fstatat") }
        let identity = DeletionIdentity(info)
        var parentInfo = Darwin.stat()
        guard fstat(parentFD, &parentInfo) == 0, parentInfo.st_dev == identity.device else { throw StorageDeletionFailure(.unsafePath) }
        // The item goes to the Trash whole, in one rename: a symbolic link, a socket or a named pipe
        // in it goes along as it is, and what a link points to is never touched. Device files stay out.
        let leaves: Set<UInt16> = [S_IFREG, S_IFLNK, S_IFIFO, S_IFSOCK]
        guard identity.type == S_IFDIR || leaves.contains(identity.type) else { throw StorageDeletionFailure(.unsupportedEntry) }
        items[url] = identity
        guard identity.type == S_IFDIR else { return }
        let fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        // A folder this user may not read is checked by its own identity only; it still moves whole.
        if fd < 0, errno == EACCES || errno == EPERM { return }
        guard fd >= 0 else { throw StorageDeletionFailure(.changed) }
        defer { close(fd) }
        var opened = Darwin.stat()
        guard fstat(fd, &opened) == 0, DeletionIdentity(opened) == identity else { throw StorageDeletionFailure(.changed) }
        let copy = dup(fd)
        guard copy >= 0 else { throw StorageDeletionFailure.io("dup") }
        guard let directory = fdopendir(copy) else { let code = errno; close(copy); throw StorageDeletionFailure.io("fdopendir", code) }
        defer { closedir(directory) }
        var names: [String] = []
        var readError: Int32 = 0
        while true {
            // `errno` is only this call's: cleared right before it and read right after.
            errno = 0
            guard let entry = readdir(directory) else { readError = errno; break }
            let child = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if child != "." && child != ".." { names.append(child) }
            guard names.count + items.count <= limits.entries else { throw StorageDeletionFailure(.limitExceeded) }
        }
        guard readError == 0 else { throw StorageDeletionFailure.io("readdir", readError) }
        for child in names.sorted() { try walk(parentFD: fd, name: child, url: url.appendingPathComponent(child), depth: depth + 1, limits: limits, items: &items) }
        guard fstat(fd, &opened) == 0, DeletionIdentity(opened) == identity else { throw StorageDeletionFailure(.changed) }
    }
}
