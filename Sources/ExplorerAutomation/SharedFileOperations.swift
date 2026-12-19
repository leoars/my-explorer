// SPDX-License-Identifier: Apache-2.0
import Foundation
import ExplorerCore
import Darwin

public struct SharedFileFailure: Error, Sendable {
    public let reason: AutomationError
    public let completed: [URL]
    public init(_ reason: AutomationError, completed: [URL]) { self.reason = reason; self.completed = completed }
}

/// Earlier files in this drag have already moved when a later file fails.
public struct S3MoveBatchFailure: Error, Sendable {
    public let completed: [URL]
    public let cause: any Error
}

/// What an operation reads and changes, so that operations on separate items run at the same
/// time while two that touch the same item (or one inside the other) take turns. Reads go
/// together; a change excludes every other use of the item and of what is inside it. Paths are
/// compared without case and in composed Unicode, which can only make more of them overlap.
public struct OperationScope: Sendable, Equatable {
    var reads: [String] = []
    var writes: [String] = []
    var exclusive = false
    /// Every item: an Undo, which may touch anything earlier operations left.
    public static let everything = OperationScope(exclusive: true)
    init(exclusive: Bool) { self.exclusive = exclusive }
    public init(reading: [URL] = [], writing: [URL] = []) {
        reads = reading.map(Self.key); writes = writing.map(Self.key)
    }
    static func key(_ url: URL) -> String {
        // A place inside a ZIP is the ZIP: every change in it writes the whole file.
        let url = url.explorerLocalItem ?? url
        guard url.isFileURL else { return url.absoluteString.precomposedStringWithCanonicalMapping.lowercased() }
        // The folders above are resolved (/tmp, /var), the item itself is not: it may be a link.
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
        let path = url.lastPathComponent == "/" ? "/" : parent.appendingPathComponent(url.lastPathComponent).standardizedFileURL.path
        return path.precomposedStringWithCanonicalMapping.lowercased()
    }
    static func overlap(_ a: String, _ b: String) -> Bool {
        func inside(_ child: String, _ parent: String) -> Bool { child.hasPrefix(parent.hasSuffix("/") ? parent : parent + "/") }
        return a == b || inside(a, b) || inside(b, a)
    }
    public func conflicts(with other: OperationScope) -> Bool {
        if exclusive || other.exclusive { return true }
        for change in writes where (other.writes + other.reads).contains(where: { Self.overlap(change, $0) }) { return true }
        for change in other.writes where reads.contains(where: { Self.overlap(change, $0) }) { return true }
        return false
    }
}

/// One gate is shared by copies of the facade, including its GUI and broker owners. Operations
/// whose scopes do not conflict run together. One that conflicts either fails at once (`.busy`,
/// for automation) or waits for its turn, in arrival order (the window's commands).
public actor SharedOperationGate {
    private struct Waiter { let id: UUID; let scope: OperationScope; let continuation: CheckedContinuation<Void, any Error> }
    private var running: [UUID: OperationScope] = [:]
    private var waiting: [Waiter] = []
    public init() {}
    public var isIdle: Bool { running.isEmpty && waiting.isEmpty }

    public func run<T: Sendable>(_ scope: OperationScope = .everything, waitsForTurn: Bool = false,
                                 _ operation: @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let id = UUID()
        if canStart(scope, before: waiting.count) {
            running[id] = scope
        } else {
            guard waitsForTurn else { throw AutomationError.busy }
            // The turn is given by `wake`, which records the operation as running before resuming it.
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                    waiting.append(Waiter(id: id, scope: scope, continuation: continuation))
                }
            } onCancel: {
                Task { await self.withdraw(id) }
            }
        }
        defer { running[id] = nil; wake() }
        return try await operation()
    }

    /// Nothing running conflicts, nor anything that asked earlier: a later operation never
    /// overtakes an earlier one on the same items.
    private func canStart(_ scope: OperationScope, before index: Int) -> Bool {
        !running.values.contains { $0.conflicts(with: scope) } && !waiting.prefix(index).contains { $0.scope.conflicts(with: scope) }
    }
    private func wake() {
        var index = 0
        while index < waiting.count {
            let waiter = waiting[index]
            if canStart(waiter.scope, before: index) {
                waiting.remove(at: index)
                running[waiter.id] = waiter.scope
                waiter.continuation.resume()
            } else { index += 1 }
        }
    }
    private func withdraw(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
        wake()
    }
}

/// The GUI and automation broker share this facade; adapters never construct cloud credentials.
public struct SharedFileOperations: Sendable {
    public typealias Authorization = @Sendable (URL, URL, Bool) async throws -> Void
    public let clientFactory: @Sendable (UUID) async throws -> CloudStorageClient
    private let gate = SharedOperationGate()
    /// The window's commands wait for their turn when they touch the items of another operation;
    /// automation is told at once that the items are busy.
    public private(set) var waitsForTurn = false
    /// The same facade (and gate) for commands that wait for their turn.
    public var waitingForTurn: SharedFileOperations { var copy = self; copy.waitsForTurn = true; return copy }
    private func gate<T: Sendable>(_ scope: OperationScope, _ operation: @Sendable () async throws -> T) async throws -> T {
        try await gate.run(scope, waitsForTurn: waitsForTurn, operation)
    }
    /// Runs an operation of the app's own (on an SFTP server) through the same gate, so that it
    /// waits for, or refuses, the operations on the same items.
    public func guarded<T: Sendable>(reading: [URL] = [], writing: [URL] = [], _ operation: @Sendable () async throws -> T) async throws -> T {
        try await gate(OperationScope(reading: reading, writing: writing), operation)
    }
    /// The same, for what may write a ZIP: the ZIPs written are kept for Undo under `kind`, also when
    /// the operation fails after writing one.
    public func changingArchives<T: Sendable>(_ kind: LocalTransferKind, reading: [URL] = [], writing: [URL] = [],
                                              _ operation: @Sendable (ArchiveJournal) async throws -> T) async throws -> T {
        try await gate(OperationScope(reading: reading, writing: writing)) {
            let journal = ArchiveJournal()
            do {
                let result = try await operation(journal)
                await self.localTransfers.record(journal, kind: kind)
                return result
            } catch {
                await self.localTransfers.record(journal, kind: kind)
                throw error
            }
        }
    }
    /// Copies and moves between the inside of a ZIP and this Mac or another ZIP, with Undo.
    public func transferArchive(_ sources: [URL], to folder: URL, move: Bool, report: MoveReport, using transfers: RemoteTransferService,
                                library: TrashLibrary? = .shared,
                                resolveConflict: @escaping @Sendable (StorageConflict) async -> StorageConflictChoice,
                                progress: (@Sendable (StorageTransferProgress) -> Void)? = nil) async throws -> [URL] {
        let scope = move ? OperationScope(writing: sources + [folder]) : OperationScope(reading: sources, writing: Self.targets(sources, in: folder))
        return try await gate(scope) {
            let work = ArchiveTransfers(remote: transfers, local: self.localTransfers, library: library)
            if folder.isFileURL {
                return try await work.copyOut(sources, to: folder, move: move, report: report, resolveConflict: resolveConflict, progress: progress)
            }
            guard move else { throw AutomationError.invalidArguments }
            if sources.allSatisfy(\.isFileURL) {
                return try await work.moveIn(sources, to: folder, report: report, resolveConflict: resolveConflict, progress: progress)
            }
            return try await work.moveBetween(sources, to: folder, report: report, resolveConflict: resolveConflict, progress: progress)
        }
    }
    /// New Folder on a server or in a ZIP.
    public func makeFolder(in folder: URL, named base: String, using transfers: RemoteTransferService) async throws -> URL {
        try await gate(OperationScope(writing: [folder])) {
            let journal = ArchiveJournal()
            let made = try await transfers.recording(journal).makeFolder(in: folder, named: base)
            await self.localTransfers.record(journal, kind: .change, creating: made)
            return made
        }
    }
    /// Escape while naming a folder New Folder made in a ZIP: it goes while still empty.
    public func discardArchiveFolder(_ folder: URL, using transfers: RemoteTransferService) async throws {
        try await gate(OperationScope(writing: [folder])) {
            guard let inside = ArchiveLocation.parse(folder),
                  try await ArchiveFileSystem(archive: inside.archive).list("/" + inside.key).isEmpty,
                  try await !self.localTransfers.undoCreation(of: folder) else { return }
            let journal = ArchiveJournal()
            _ = try await transfers.recording(journal).delete([folder])
            await self.localTransfers.record(journal, kind: .trash)
        }
    }
    private static func targets(_ sources: [URL], in destination: URL) -> [URL] {
        sources.map { destination.appendingPathComponent($0.lastPathComponent) }
    }
    private let localTransfers = LocalTransferService()
    private let ocrReader: any OCRReading
    private let searchablePDFWriter: any SearchablePDFWriting
    private let searchablePDFBatchWriter: any SearchablePDFBatchWriting
    public init(clientFactory: @escaping @Sendable (UUID) async throws -> CloudStorageClient,
                ocrReader: any OCRReading = OCRService(),
                searchablePDFWriter: any SearchablePDFWriting = SearchablePDFService(),
                searchablePDFBatchWriter: any SearchablePDFBatchWriting = SearchablePDFBatchService()) {
        self.clientFactory = clientFactory; self.ocrReader = ocrReader; self.searchablePDFWriter = searchablePDFWriter
        self.searchablePDFBatchWriter = searchablePDFBatchWriter
    }
    /// Holds the mutation gate for the entire sequential batch, including partial receipts.
    public func searchablePDFBatch(_ request: SearchablePDFBatchRequest,
                                  progress: (@Sendable (SearchablePDFBatchProgress) -> Void)? = nil,
                                  authorizeSource: (@Sendable (URL) async throws -> Void)? = nil,
                                  authorizeDestination: (@Sendable (URL) async throws -> Void)? = nil) async throws -> SearchablePDFBatchResult {
        try await gate(OperationScope(reading: request.sourceURLs, writing: [request.destinationDirectoryURL])) {
            guard (1...50).contains(request.sourceURLs.count) else { throw AutomationError.invalidArguments }
            let hasAuthorization = authorizeSource != nil || authorizeDestination != nil
            for source in request.sourceURLs {
                _ = try AutomationOCRLocation.normalized(source)
                try await authorizeSource?(source)
            }
            _ = try AutomationOCRLocation.normalized(request.destinationDirectoryURL)
            try await authorizeDestination?(request.destinationDirectoryURL)
            // Resolve metadata on the bounded core executor, then authorize that exact directory.
            // A short symlink must not bypass either scope or the aggregate wire-result budget.
            let probe = request.destinationDirectoryURL.appendingPathComponent(".my-explorer-batch-budget-\(UUID()).pdf")
            let resolvedDirectory = try await SearchablePDFService.validatedDestinationURL(probe).deletingLastPathComponent()
            try await authorizeDestination?(resolvedDirectory)
            if hasAuthorization { try Self.validatePDFBatchMetadataBudget(request, resolvedDirectory: resolvedDirectory) }
            return try await self.searchablePDFBatchWriter.exportBatch(request, progress: progress, authorize: { url, role in
                switch role {
                case .source: try await authorizeSource?(url)
                case .destination:
                    try await authorizeDestination?(url)
                    // Recheck after scope authorization for every concrete destination. Treating
                    // the entire URL as a directory deliberately overestimates a file callback.
                    // This also closes a symlink-target change between the two preflights.
                    if hasAuthorization { try Self.validatePDFBatchMetadataBudget(request, resolvedDirectory: url) }
                }
            })
        }
    }
    private static func validatePDFBatchMetadataBudget(_ request: SearchablePDFBatchRequest, resolvedDirectory: URL) throws {
        // Every platform filename is at most 255 bytes. Its URL encoding can occupy three
        // characters per byte. Include both output copies (item and receipt) plus generous
        // fixed metadata, then reserve space for the job and MCP's duplicated JSON envelope.
        let directories = [request.destinationDirectoryURL.absoluteString, resolvedDirectory.absoluteString]
        let directory = directories.max(by: { $0.utf8.count < $1.utf8.count }) ?? ""
        let target = directory + "/" + String(repeating: "%FF", count: 255)
        let items = request.sourceURLs.map { source in
            JSONValue.object(["sourceURL": .string(source.absoluteString), "destinationURL": .string(target),
                "state": .string("succeeded"), "reason": .string("publicationIndeterminate"),
                "receipt": .object(["destinationURL": .string(target), "pageCount": .number(100),
                    "recognizedPages": .number(100), "textLayerPages": .number(100), "engine": .string("apple-vision")])])
        }
        let estimate = try AutomationWire.encode(JSONValue.object(["items": .array(items)])).count
        guard estimate <= AutomationWire.maximumMessageBytes / 8 - 16_384 else { throw AutomationError.limitExceeded }
    }
    /// Creates one new searchable PDF. A confirmed publication remains authoritative even if
    /// cancellation or revocation arrives immediately afterwards; never reinterpret it as rollback.
    public func searchablePDF(_ request: SearchablePDFRequest, progress: (@Sendable (OCRProgress) -> Void)? = nil,
                              authorizeSource: (@Sendable (URL) async throws -> Void)? = nil,
                              authorizeDestination: (@Sendable (URL) async throws -> Void)? = nil) async throws -> SearchablePDFResult {
        try await gate(OperationScope(reading: [request.sourceURL], writing: [request.destinationURL])) {
            _ = try AutomationOCRLocation.normalized(request.sourceURL)
            _ = try AutomationOCRLocation.normalized(request.destinationURL)
            if authorizeSource == nil && authorizeDestination == nil {
                return try await self.searchablePDFWriter.export(request, progress: progress, authorize: nil)
            }
            try await authorizeSource?(request.sourceURL)
            try await authorizeDestination?(request.destinationURL)
            let source = try await OCRService.materializedURL(request.sourceURL)
            let destination = try await SearchablePDFService.validatedDestinationURL(request.destinationURL)
            try await authorizeSource?(source)
            try await authorizeDestination?(destination)
            try Task.checkCancellation()
            return try await self.searchablePDFWriter.export(request, progress: progress, authorize: { url, role in
                switch role {
                case .source: try await authorizeSource?(url)
                case .destination: try await authorizeDestination?(url)
                }
            })
        }
    }
    /// Local read-only OCR; cloud connections never participate in this operation.
    public func ocr(_ request: OCRRequest, progress: (@Sendable (OCRProgress) -> Void)? = nil,
                    authorizeURL: (@Sendable (URL) async throws -> Void)? = nil) async throws -> OCRResult {
        let url = request.url
        try Self.validateOCRURL(url)
        try await authorizeURL?(url)
        let resolved = try await Self.ocrMaterializedLocation(url)
        try await authorizeURL?(resolved)
        try Task.checkCancellation()
        let result = try await ocrReader.recognize(request, progress: progress, authorizeURL: authorizeURL)
        try Task.checkCancellation()
        try await authorizeURL?(url)
        let current = try await Self.ocrMaterializedLocation(url)
        guard current == resolved else { throw AutomationError.changedPlan }
        try await authorizeURL?(current)
        try Task.checkCancellation()
        return result
    }
    public func ocrLanguages() async throws -> [String] { try await ocrReader.supportedLanguages() }
    public func validateOCRAccess(_ url: URL, authorizeURL: @escaping @Sendable (URL) async throws -> Void) async throws -> URL {
        try Self.validateOCRURL(url)
        try await authorizeURL(url)
        let resolved = try await Self.ocrMaterializedLocation(url)
        try await authorizeURL(resolved)
        try Task.checkCancellation()
        return resolved
    }
    private static func validateOCRURL(_ url: URL) throws {
        _ = try AutomationOCRLocation.normalized(url)
    }
    private static func ocrMaterializedLocation(_ url: URL) async throws -> URL {
        try await OCRService.materializedURL(url)
    }
    public func list(_ url: URL, hidden: Bool = false) async throws -> [FileEntry] {
        if url.isFileURL { return try await DirectoryReader().entries(at: url, showHidden: hidden) }
        guard let location = RemoteLocation.parse(url) else { throw AutomationError.invalidArguments }
        guard AutomationGrant.safeKey(location.key) else { throw AutomationError.invalidArguments }
        let prefix = location.key.isEmpty || location.key.hasSuffix("/") ? location.key : location.key + "/"
        let client = try await clientFactory(location.connectionID)
        var token: String?, seen = Set<String>(), entries: [FileEntry] = [], keys = Set<String>(), pages = 0
        repeat {
            try Task.checkCancellation()
            pages += 1
            guard pages <= 10_001 else { throw AutomationError.limitExceeded }
            let page = try await client.list(prefix: prefix, continuationToken: token)
            for object in page.objects where object.key != prefix {
                guard AutomationGrant.safeKey(object.key), object.key.hasPrefix(prefix) else { throw AutomationError.invalidArguments }
                let relative = String(object.key.dropFirst(prefix.count))
                let name = object.isDirectory && relative.hasSuffix("/") ? String(relative.dropLast()) : relative
                guard !name.isEmpty, !name.contains("/") else { throw AutomationError.invalidArguments }
                guard keys.insert(object.key).inserted else { continue }
                guard keys.count <= 10_000 else { throw AutomationError.limitExceeded }
                let url = RemoteLocation.url(connectionID: location.connectionID, key: object.key)
                if hidden || !url.lastPathComponent.hasPrefix(".") {
                    entries.append(FileEntry(url: url, name: url.lastPathComponent, isDirectory: object.isDirectory, size: object.size, modified: object.modified))
                }
            }
            token = page.nextToken
            if let token, !seen.insert(token).inserted { throw AutomationError.io }
            guard entries.count <= 10_000 else { throw AutomationError.limitExceeded }
        } while token != nil
        return EntryOrdering.sorted(entries)
    }
    public func copy(_ sources: [URL], to destination: URL,
                     resolveConflict: @escaping @Sendable (StorageConflict) async -> StorageConflictChoice,
                     progress: (@Sendable (StorageTransferProgress) -> Void)? = nil,
                     authorize: Authorization? = nil) async throws -> [URL] {
        try await gate(OperationScope(reading: sources, writing: Self.targets(sources, in: destination))) {
            try await self.copyUnlocked(sources, to: destination, resolveConflict: resolveConflict, progress: progress, authorize: authorize)
        }
    }
    private func copyUnlocked(_ sources: [URL], to destination: URL,
                              resolveConflict: @escaping @Sendable (StorageConflict) async -> StorageConflictChoice,
                              progress: (@Sendable (StorageTransferProgress) -> Void)?,
                              authorize: Authorization?) async throws -> [URL] {
        if destination.isFileURL && sources.allSatisfy(\.isFileURL) {
            guard !LocalTransferRecovery.isProtected(destination) else { throw AutomationError.forbidden }
            // Stage each top-level item, then re-authorize immediately before publishing it.
            var completed: [URL] = []
            for source in sources {
                let target = destination.appendingPathComponent(source.lastPathComponent)
                let staging = destination.appendingPathComponent(".my-explorer-agent-\(UUID().uuidString)", isDirectory: true)
                do {
                    try Task.checkCancellation()
                    try await authorize?(source, target, false)
                    let inventory = authorize == nil ? nil : try Self.inventory(source)
                    if let inventory, let authorize {
                        for name in inventory.keys.sorted() {
                            try await authorize(Self.child(source, name), Self.child(target, name), false)
                        }
                    }
                    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                    defer { try? FileManager.default.removeItem(at: staging) }
                    let copied = try await FileMutationService().transfer([source], to: staging, move: false)
                    try Task.checkCancellation()
                    if let inventory, let authorize {
                        guard try Self.inventory(source) == inventory else { throw AutomationError.changedPlan }
                        let staged = try Self.inventory(copied[0])
                        guard staged.mapValues(\.contents) == inventory.mapValues(\.contents) else { throw AutomationError.changedPlan }
                        for name in inventory.keys.sorted() {
                            try await authorize(Self.child(source, name), Self.child(target, name), false)
                        }
                    }
                    try await authorize?(source, target, false)
                    _ = try await FileMutationService().transfer(copied, to: destination, move: true)
                    completed.append(target)
                } catch {
                    let reason: AutomationError
                    if Task.isCancelled || error is CancellationError { reason = .cancelled }
                    else if let value = error as? AutomationError { reason = value }
                    else if let value = error as? FileMutationFailure {
                        switch value.reason {
                        case .conflict: reason = .conflict
                        case .cancelled: reason = .cancelled
                        case .invalidName, .recursive: reason = .invalidArguments
                        case .io: reason = .io
                        }
                    } else { reason = .io }
                    throw SharedFileFailure(reason, completed: completed)
                }
            }
            return completed
        }
        return try await StorageTransferService(clientFactory: clientFactory).copy(sources: sources, to: destination,
            resolveConflict: resolveConflict, progress: progress, authorize: authorize)
    }
    private static func child(_ root: URL, _ relative: String) -> URL {
        relative.isEmpty ? root : root.appendingPathComponent(relative)
    }
    private static func inventory(_ root: URL) throws -> [String: CopyIdentity] {
        var values: [String: CopyIdentity] = [:]
        func walk(_ url: URL, _ relative: String, _ depth: Int) throws {
            try Task.checkCancellation()
            guard !LocalTransferRecovery.isProtected(url) else { throw AutomationError.forbidden }
            guard depth <= 64, values.count < 10_000 else { throw AutomationError.limitExceeded }
            var info = Darwin.stat()
            guard lstat(url.path, &info) == 0 else { throw AutomationError.changedPlan }
            let type = info.st_mode & S_IFMT
            guard type == S_IFREG || type == S_IFDIR else { throw AutomationError.forbidden }
            values[relative] = CopyIdentity(info)
            if type == S_IFDIR {
                for name in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() {
                    try walk(url.appendingPathComponent(name), relative.isEmpty ? name : relative + "/" + name, depth + 1)
                }
            }
        }
        try walk(root, "", 0)
        return values
    }
    public func move(_ urls: [URL], to destination: URL) async throws -> [URL] {
        try await gate(OperationScope(writing: urls + Self.targets(urls, in: destination))) {
            try await FileMutationService().transfer(urls, to: destination, move: true)
        }
    }
    private static func s3MovePlan(_ sources: [URL], to destination: URL) throws -> (id: UUID, prefix: String, keys: [String]) {
        guard !sources.isEmpty, let target = RemoteLocation.parse(destination) else { throw CloudFailure(.invalidConfiguration) }
        var destinations = Set<Data>()
        let keys = try sources.map { url in
            guard let source = RemoteLocation.parse(url), source.connectionID == target.connectionID else { throw CloudFailure(.invalidConfiguration) }
            let key = try CloudStorageClient.s3MoveDestination(key: source.key, into: target.key)
            guard destinations.insert(Data(key.utf8)).inserted else { throw CloudFailure(.conflict) }
            return source.key
        }
        return (target.connectionID, target.key, keys)
    }

    public static func canMoveS3Files(_ sources: [URL], to destination: URL) -> Bool {
        (try? s3MovePlan(sources, to: destination)) != nil
    }

    public func moveS3Files(_ sources: [URL], to destination: URL) async throws -> [URL] {
        try await gate(OperationScope(writing: sources + Self.targets(sources, in: destination))) {
            let plan = try Self.s3MovePlan(sources, to: destination)
            let client = try await self.clientFactory(plan.id)
            guard client.connection.provider == .s3, client.connection.id == plan.id else { throw CloudFailure(.invalidConfiguration) }
            var completed: [URL] = []
            for key in plan.keys {
                do {
                    try Task.checkCancellation()
                    let moved = try await client.moveS3File(key: key, into: plan.prefix)
                    completed.append(RemoteLocation.url(connectionID: plan.id, key: moved.key))
                } catch {
                    if completed.isEmpty { throw error }
                    throw S3MoveBatchFailure(completed: completed, cause: error)
                }
            }
            return completed
        }
    }

    /// Interactive local transfers share the same mutation gate as cloud and automation operations.
    public func transferLocal(_ sources: [URL], to destination: URL, move: Bool,
                              resolveConflict: @escaping @Sendable (StorageConflict) async -> StorageConflictChoice,
                              progress: (@Sendable (StorageTransferProgress) -> Void)? = nil,
                              control: LocalTransferControl = LocalTransferControl()) async throws -> [URL] {
        let targets = Self.targets(sources, in: destination)
        return try await gate(move ? OperationScope(writing: sources + targets) : OperationScope(reading: sources, writing: targets)) {
            try await self.localTransfers.transfer(sources: sources, to: destination, move: move,
                resolveConflict: resolveConflict, progress: progress, control: control)
        }
    }
    public func localUndoKind() async -> LocalTransferKind? { await localTransfers.undoKind }
    public func undoLocal(resolveTrashConflict: @escaping @Sendable (StorageConflict) async -> StorageConflictChoice = { _ in .cancel },
                          progress: (@Sendable (StorageTransferProgress) -> Void)? = nil,
                          control: LocalTransferControl = LocalTransferControl()) async throws -> [URL] {
        try await gate(.everything) { try await self.localTransfers.undo(resolveTrashConflict: resolveTrashConflict, progress: progress, control: control) }
    }
    public func restoreTrashItem(_ entry: TrashEntry, into folder: URL?, keepBoth: Bool = false) async throws -> URL {
        try await gate(.everything) {
            let url = try await TrashLibrary.shared.restore(entry, into: folder, keepBoth: keepBoth)
            await localTransfers.forgetTrash(location: entry.location)
            return url
        }
    }

    public func eraseTrashItem(_ entry: TrashEntry) async throws {
        try await gate(.everything) {
            try await TrashLibrary.shared.erase(entry)
            await localTransfers.forgetTrash(location: entry.location)
        }
    }

    public func clearLocalTransferHistory() async {
        // Called after in-flight jobs have stopped during orderly application shutdown.
        await localTransfers.clearHistory()
    }
    /// `followed`: told of the new place before anything else may touch it.
    public func rename(_ url: URL, to name: String, followed: @Sendable (URL) async -> Void = { _ in }) async throws -> URL {
        try await gate(OperationScope(writing: [url, url.deletingLastPathComponent().appendingPathComponent(name)])) {
            let renamed = try await FileMutationService().rename(url, to: name)
            await self.localTransfers.renamed(url, to: renamed)
            await followed(renamed)
            return renamed
        }
    }
    /// Properties' Locked and Comments, under the gate of the item: a copy or move of it under way
    /// must not see it change halfway.
    public func setFinderFields(_ url: URL, locked: Bool?, comment: String?, inode: UInt64, device: Int32) async throws {
        try await gate(OperationScope(writing: [url])) {
            try await Task.detached(priority: .userInitiated) {
                try FinderMetadata.apply(url, locked: locked, comment: comment, inode: inode, device: device)
            }.value
        }
    }
    /// One Finder tag added to or taken off an item, under the gate: a copy of the item checks its
    /// extended attributes, so a tag must not change under it.
    public func changeTag(_ tag: String, add: Bool, color: FinderTagColor = .none, at url: URL) async throws {
        try await gate(OperationScope(writing: [url])) {
            try await Task.detached(priority: .userInitiated) {
                try FinderTags.change(tag, add: add, at: url, color: color)
            }.value
        }
    }
    /// Several items renamed at once, under the gate of the names they leave and take.
    public func renameBatch(_ plan: BatchRenamePlan, followed: @Sendable () async -> Void = {}) async throws -> [URL] {
        try await gate(OperationScope(writing: plan.changes.map(\.source) + plan.changes.map(\.target))) {
            // Off the actor and the main thread, as single renames are, and not begun once cancelled.
            if Task.isCancelled { throw FileMutationFailure(.cancelled) }
            let worker = Task.detached(priority: .userInitiated) {
                if Task.isCancelled { throw FileMutationFailure(.cancelled) }
                return try BatchRename.run(plan)
            }
            let renamed = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            for change in plan.changes { await self.localTransfers.renamed(change.source, to: change.target) }
            await followed()
            return renamed
        }
    }
    /// Shortcuts next to each item, under the same gate as the other changes to those folders.
    public func makeAliases(_ urls: [URL], format: String) async throws -> [URL] {
        // The names the shortcuts will take, not their folders: writing a folder would wait for
        // anything under way inside or above it. A "(2)" collision is still kept safe by RENAME_EXCL.
        let names = urls.map { $0.deletingLastPathComponent().appendingPathComponent(FileAlias.aliasName(for: $0, format: format)) }
        return try await gate(OperationScope(reading: urls, writing: names)) {
            try urls.map { try FileAlias.makeAlias(of: $0, format: format) }
        }
    }
    public func newFolder(in url: URL, name: String) async throws -> URL {
        try await gate(OperationScope(writing: [url.appendingPathComponent(name)])) {
            if let location = RemoteLocation.parse(url) {
                let client = try await self.clientFactory(location.connectionID)
                let key = try await client.createS3Folder(prefix: location.key, name: name)
                return RemoteLocation.url(connectionID: location.connectionID, key: key)
            }
            return try await FileMutationService().newFolder(in: url, name: name)
        }
    }
    /// New › Text file, PNG image...: a file on this Mac, never replacing one.
    public func newFile(in url: URL, name: String, contents: Data) async throws -> URL {
        try await gate(OperationScope(writing: [url.appendingPathComponent(name)])) {
            try await FileMutationService().newFile(in: url, name: name, contents: contents)
        }
    }
    /// Escape while naming a folder New Folder just made: it is removed only while still empty
    /// (rmdir never removes contents). Anything put in it meanwhile keeps it.
    public func removeNewFolder(_ url: URL) async throws {
        try await gate(OperationScope(writing: [url])) {
            guard url.isFileURL, rmdir(url.path) == 0 else { throw FileMutationFailure(.cancelled) }
        }
    }
    public func trash(_ urls: [URL]) async throws -> [URL] {
        try await gate(OperationScope(writing: urls)) { try await FileMutationService().trash(urls) }
    }
    public func compress(_ urls: [URL], to url: URL) async throws -> URL {
        try await gate(OperationScope(reading: urls, writing: [url])) { try await ArchiveService().compress(urls: urls, to: url) }
    }
    /// Into `url` when that ZIP is already there (an entry of the same name is replaced), and into
    /// a new one otherwise: which of the two is decided when its turn comes.
    public func compressOrAdd(_ urls: [URL], to url: URL) async throws -> URL {
        try await changingArchives(.change, reading: urls, writing: [url]) { try await ArchiveService().compressOrAdd(urls: urls, to: url, journal: $0) }
    }
    public func extract(_ url: URL, to destination: URL) async throws -> URL {
        try await gate(OperationScope(reading: [url], writing: [destination])) { try await ArchiveService().extract(archiveURL: url, to: destination) }
    }
    public func executeDeletion(planID: UUID, using service: StorageDeletionService, recordUndo: Bool = false,
                                progress: (@Sendable (_ completed: Int, _ total: Int) async -> Void)? = nil,
                                authorizationCheck: @escaping @Sendable (URL) async -> Bool) async throws -> StorageDeletionResult {
        // The plan's items; a plan this service does not know fails inside, with nothing else held back.
        let sources = await service.sources(ofPlan: planID)
        return try await gate(sources.map { OperationScope(writing: $0) } ?? .everything) { try await service.execute(planID: planID, undoHistory: recordUndo ? self.localTransfers : nil,
                                                       progress: progress, authorizationCheck: authorizationCheck) }
    }
}

private struct CopyIdentity: Equatable {
    let identity: String
    let contents: String
    init(_ info: Darwin.stat) {
        let type = info.st_mode & S_IFMT
        identity = "\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
        contents = "\(type):\(type == S_IFREG ? info.st_size : 0)"
    }
}
