// SPDX-License-Identifier: Apache-2.0
import AppKit
import ExplorerClipboard

/// Writes the items of a cloud or of a server that were dragged to another app (the Finder):
/// the system says where each one goes and the app downloads it there, as one operation.
final class RemoteDragPromises: NSObject, NSFilePromiseProviderDelegate, Sendable {
    static let shared = RemoteDragPromises()

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        (filePromiseProvider as? RemoteFilePromise)?.name ?? ""
    }
    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { .main }
    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        let answer = PromisedAnswers([completionHandler])
        guard let promise = filePromiseProvider as? RemoteFilePromise else { answer.finish(CocoaError(.fileNoSuchFile)); return }
        let source = promise.location, name = promise.name
        Task { @MainActor in
            FileCommands.shared.deliverPromised(source, name: name, to: url) { answer.answer(0, $0) }
        }
    }
}

/// The answers owed to the system for the promised files: each is given once.
final class PromisedAnswers: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [Int: (Error?) -> Void]

    init(_ handlers: [(Error?) -> Void]) {
        waiting = Dictionary(uniqueKeysWithValues: handlers.enumerated().map { ($0.offset, $0.element) })
    }
    func answer(_ index: Int, _ error: Error?) {
        let handler = lock.withLock { waiting.removeValue(forKey: index) }
        handler?(error)
    }
    /// Those not answered yet: the operation ended before reaching them.
    func finish(_ error: Error) {
        let rest = lock.withLock { let rest = Array(waiting.values); waiting.removeAll(); return rest }
        rest.forEach { $0(error) }
    }
}
