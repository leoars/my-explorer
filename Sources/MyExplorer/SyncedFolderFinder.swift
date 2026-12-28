// SPDX-License-Identifier: Apache-2.0
import Foundation
import ExplorerCore

/// Where iCloud Drive and Dropbox are, found out once for all the windows and away from the main
/// thread. Each service has a queue of its own and at most one look at a time: a Dropbox folder on
/// a disk that stopped answering holds one thread, however often the app asks, and does not keep
/// iCloud Drive from showing. What was known stays until there is a new answer.
@MainActor
final class SyncedFolderFinder {
    static let shared = SyncedFolderFinder()
    static let didChange = Notification.Name("MyExplorer.SyncedFolderFinder.didChange")

    private struct Key: Hashable { let home: String; let service: SyncedFolder.Service }
    private var known: [Key: [SyncedFolder]] = [:]
    private var looking = Set<Key>()
    private var again = Set<Key>()
    private let queues = Dictionary(uniqueKeysWithValues: SyncedFolder.Service.allCases.map {
        ($0, DispatchQueue(label: "MyExplorer.SyncedFolders.\($0.rawValue)", qos: .utility))
    })

    /// What is known now, in the order the tree shows it.
    func folders(home: URL) -> [SyncedFolder] {
        SyncedFolder.Service.allCases.flatMap { known[Key(home: home.path, service: $0)] ?? [] }
    }

    /// Looks again; a change is announced with `didChange`.
    func look(home: URL) {
        for service in SyncedFolder.Service.allCases { look(home: home, service: service) }
    }

    private func look(home: URL, service: SyncedFolder.Service) {
        let key = Key(home: home.path, service: service)
        // Asked while looking: the answer on its way may already be old, so once more after it.
        guard looking.insert(key).inserted else { again.insert(key); return }
        queues[service]?.async {
            let found = SyncedFolders.find(service, home: home)
            Task { @MainActor in
                let finder = SyncedFolderFinder.shared
                finder.looking.remove(key)
                if finder.known[key, default: []] != found {
                    finder.known[key] = found
                    NotificationCenter.default.post(name: Self.didChange, object: finder)
                }
                if finder.again.remove(key) != nil { finder.look(home: home, service: service) }
            }
        }
    }
}
