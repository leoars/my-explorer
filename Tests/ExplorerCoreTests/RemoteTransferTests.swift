// SPDX-License-Identifier: Apache-2.0
import XCTest
@testable import ExplorerCore

/// A remote file system in memory: folders, files with dates, and links.
final class MemoryFileSystem: RemoteFileSystem, @unchecked Sendable {
    enum Entry { case folder(Date), file(Data, Date), link(String) }
    let capabilities: RemoteCapabilities = .all
    private let lock = NSLock()
    private var entries: [String: Entry] = ["/": .folder(Date(timeIntervalSince1970: 0))]
    var failUploadAfter: Int?
    private var uploads = 0

    func put(_ path: String, _ entry: Entry) { lock.withLock { entries[path] = entry } }
    func entry(_ path: String) -> Entry? { lock.withLock { entries[path] } }
    var paths: [String] { lock.withLock { entries.keys.sorted() } }
    private func resolved(_ path: String) -> Entry? {
        var current = path
        for _ in 0..<8 { guard case .link(let target)? = entries[current] else { return entries[current] }; current = target }
        return nil
    }
    private func item(_ name: String, _ path: String) -> RemoteItem? {
        guard let raw = entries[path] else { return nil }
        let isLink: Bool; if case .link = raw { isLink = true } else { isLink = false }
        switch resolved(path) {
        case .folder(let date)?: return RemoteItem(name: name, isDirectory: true, isSymbolicLink: isLink, modified: date, permissions: 0o755)
        case .file(let data, let date)?: return RemoteItem(name: name, isDirectory: false, isSymbolicLink: isLink, size: Int64(data.count), modified: date, permissions: 0o644)
        default: return RemoteItem(name: name, isDirectory: false, isSymbolicLink: true)
        }
    }
    func home() async throws -> String { "/" }
    func list(_ path: String) async throws -> [RemoteItem] {
        try lock.withLock {
            guard case .folder? = resolved(path) else { throw CocoaError(.fileNoSuchFile) }
            let prefix = path == "/" ? "/" : path + "/"
            return entries.keys.filter { $0.hasPrefix(prefix) && $0 != path && !$0.dropFirst(prefix.count).contains("/") }
                .compactMap { item(String($0.dropFirst(prefix.count)), $0) }
        }
    }
    func item(at path: String) async throws -> RemoteItem {
        guard let found = try await itemIfPresent(at: path) else { throw CocoaError(.fileNoSuchFile) }
        return found
    }
    func itemIfPresent(at path: String) async throws -> RemoteItem? { lock.withLock { item(RemotePath.name(path), path) } }
    func setModified(_ path: String, _ date: Date) async throws {
        lock.withLock {
            switch entries[path] {
            case .folder?: entries[path] = .folder(date)
            case .file(let data, _)?: entries[path] = .file(data, date)
            default: break
            }
        }
    }
    func download(_ path: String, to destination: URL, progress: RemoteProgress?) async throws {
        let data: Data = try lock.withLock {
            guard case .file(let data, _)? = resolved(path) else { throw CocoaError(.fileNoSuchFile) }
            return data
        }
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw CocoaError(.fileWriteFileExists) }
        try data.write(to: destination)
        progress?(Int64(data.count), Int64(data.count))
    }
    func upload(_ source: URL, to path: String, replacing: Bool, progress: RemoteProgress?) async throws {
        try Task.checkCancellation()
        let data = try Data(contentsOf: source)
        try lock.withLock {
            uploads += 1
            if let limit = failUploadAfter, uploads > limit { throw CancellationError() }
            if entries[path] != nil, !replacing { throw CocoaError(.fileWriteFileExists) }
            entries[path] = .file(data, Date())
        }
    }
    func makeFolder(_ path: String) async throws {
        try lock.withLock {
            guard entries[path] == nil else { throw CocoaError(.fileWriteFileExists) }
            entries[path] = .folder(Date())
        }
    }
    func rename(_ path: String, to destination: String, replacing: Bool) async throws {
        try lock.withLock {
            guard entries[path] != nil, replacing || entries[destination] == nil else { throw CocoaError(.fileWriteFileExists) }
            for key in entries.keys where key == path || key.hasPrefix(path + "/") {
                entries[destination + key.dropFirst(path.count)] = entries.removeValue(forKey: key)
            }
        }
    }
    func delete(_ path: String, recursive: Bool) async throws {
        try lock.withLock {
            if case .folder? = entries[path], !recursive, entries.keys.contains(where: { $0.hasPrefix(path + "/") }) { throw CocoaError(.fileWriteNoPermission) }
            for key in entries.keys where key == path || (recursive && key.hasPrefix(path + "/")) { entries[key] = nil }
        }
    }
    func close() async {}
}

final class RemoteTransferTests: XCTestCase {
    private let id = UUID()
    private func service(_ fs: MemoryFileSystem, root: String = "/srv") -> RemoteTransferService {
        RemoteTransferService { _ in RemoteSessions.Session(fileSystem: fs, root: root) }
    }
    private func remote(_ key: String) -> URL { RemoteLocation.url(connectionID: id, key: key) }
    private func local() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("remote-transfer-\(UUID())").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func data(_ fs: MemoryFileSystem, _ path: String) -> String? {
        if case .file(let data, _)? = fs.entry(path) { return String(decoding: data, as: UTF8.self) }
        return nil
    }

    func testUploadTreeKeepsDatesAndLeavesLinksOut() async throws {
        let fs = MemoryFileSystem(); fs.put("/srv", .folder(Date()))
        let here = try local()
        let tree = here.appendingPathComponent("Fotos de 2026")
        try FileManager.default.createDirectory(at: tree.appendingPathComponent("ação"), withIntermediateDirectories: true)
        try Data("um".utf8).write(to: tree.appendingPathComponent("ação/日本.txt"))
        try Data("dois".utf8).write(to: tree.appendingPathComponent("b.txt"))
        let old = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: tree.appendingPathComponent("b.txt").path)
        try FileManager.default.createSymbolicLink(atPath: tree.appendingPathComponent("atalho").path, withDestinationPath: "/etc")
        let seen = LockedValue<[Int]>([])
        do {
            _ = try await service(fs).copy([tree], to: remote(""), resolveConflict: { _ in .cancel }) { progress in seen.update { $0.append(progress.completedItems) }() }
            XCTFail("links not reported")
        } catch let failure as RemoteTransferFailure {
            XCTAssertEqual(failure.reason, .skippedLinks)
            XCTAssertEqual(failure.skipped, ["Fotos de 2026/atalho"])
            XCTAssertEqual(failure.completed, [remote("Fotos de 2026/")])
        }
        XCTAssertEqual(data(fs, "/srv/Fotos de 2026/ação/日本.txt"), "um")
        XCTAssertNil(fs.entry("/srv/Fotos de 2026/atalho"))
        guard case .file(_, let date)? = fs.entry("/srv/Fotos de 2026/b.txt") else { return XCTFail() }
        XCTAssertEqual(date, old)
    }

    func testConflictsOnUpload() async throws {
        let fs = MemoryFileSystem(); fs.put("/srv", .folder(Date())); fs.put("/srv/a.txt", .file(Data("velho".utf8), Date()))
        fs.put("/srv/a (2).txt", .file(Data("outro".utf8), Date()))
        let here = try local(), file = here.appendingPathComponent("a.txt")
        try Data("novo".utf8).write(to: file)
        let kept = try await service(fs).copy([file], to: remote(""), resolveConflict: { _ in .keepBoth })
        XCTAssertEqual(kept, [remote("a (3).txt")])
        XCTAssertEqual(data(fs, "/srv/a.txt"), "velho")
        let skipped = try await service(fs).copy([file], to: remote(""), resolveConflict: { _ in .skip })
        XCTAssertEqual(skipped, [])
        _ = try await service(fs).copy([file], to: remote(""), resolveConflict: { _ in .replace })
        XCTAssertEqual(data(fs, "/srv/a.txt"), "novo")
        do { _ = try await service(fs).copy([file], to: remote(""), resolveConflict: { _ in .cancel }); XCTFail() }
        catch let failure as RemoteTransferFailure { XCTAssertEqual(failure.reason, .cancelled) }
    }

    func testDownloadTreeFollowsFileLinksNotFolderLinks() async throws {
        let fs = MemoryFileSystem()
        let old = Date(timeIntervalSince1970: 1_500_000_000)
        fs.put("/srv", .folder(Date())); fs.put("/srv/p", .folder(old)); fs.put("/srv/p/x.txt", .file(Data("x".utf8), old))
        fs.put("/srv/p/para-x", .link("/srv/p/x.txt")); fs.put("/srv/p/para-cima", .link("/srv"))
        let here = try local()
        do {
            _ = try await service(fs).copy([remote("p/")], to: here, resolveConflict: { _ in .cancel })
            XCTFail("folder link not reported")
        } catch let failure as RemoteTransferFailure {
            XCTAssertEqual(failure.reason, .skippedLinks)
            XCTAssertEqual(failure.skipped, ["p/para-cima"])
        }
        XCTAssertEqual(try String(contentsOf: here.appendingPathComponent("p/para-x"), encoding: .utf8), "x")
        XCTAssertEqual(try String(contentsOf: here.appendingPathComponent("p/x.txt"), encoding: .utf8), "x")
        XCTAssertFalse(FileManager.default.fileExists(atPath: here.appendingPathComponent("p/para-cima").path))
        let date = try FileManager.default.attributesOfItem(atPath: here.appendingPathComponent("p/x.txt").path)[.modificationDate] as? Date
        XCTAssertEqual(date, old)
        // Again, keeping both: "p (2)"; replacing a file: its content.
        _ = try? await service(fs).copy([remote("p/")], to: here, resolveConflict: { _ in .keepBoth })
        XCTAssertTrue(FileManager.default.fileExists(atPath: here.appendingPathComponent("p (2)/x.txt").path))
        fs.put("/srv/p/x.txt", .file(Data("y".utf8), old))
        _ = try await service(fs).copy([remote("p/x.txt")], to: here.appendingPathComponent("p"), resolveConflict: { _ in .replace })
        XCTAssertEqual(try String(contentsOf: here.appendingPathComponent("p/x.txt"), encoding: .utf8), "y")
        // Nothing hidden is left beside it.
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: here.appendingPathComponent("p").path).contains { $0.hasPrefix(".") })
    }

    func testStoppedUploadKeepsWhatWasDone() async throws {
        let fs = MemoryFileSystem(); fs.put("/srv", .folder(Date())); fs.failUploadAfter = 1
        let here = try local()
        for name in ["a", "b", "c"] { try Data(name.utf8).write(to: here.appendingPathComponent(name)) }
        do {
            _ = try await service(fs).copy(["a", "b", "c"].map { here.appendingPathComponent($0) }, to: remote(""), resolveConflict: { _ in .cancel })
            XCTFail()
        } catch let failure as RemoteTransferFailure {
            XCTAssertEqual(failure.reason, .cancelled)
            XCTAssertEqual(failure.completed, [remote("a")])
            XCTAssertEqual(failure.completedItems, 1)
        }
    }

    func testMoveRenameFolderAndDelete() async throws {
        let fs = MemoryFileSystem()
        fs.put("/srv", .folder(Date())); fs.put("/srv/dest", .folder(Date())); fs.put("/srv/a.txt", .file(Data("a".utf8), Date()))
        fs.put("/srv/dest/a.txt", .file(Data("old".utf8), Date()))
        let moved = try await service(fs).move([remote("a.txt")], to: remote("dest/"), resolveConflict: { _ in .keepBoth })
        XCTAssertEqual(moved, [remote("dest/a (2).txt")])
        XCTAssertNil(fs.entry("/srv/a.txt"))
        do { _ = try await service(fs).move([remote("dest/")], to: remote("dest/"), resolveConflict: { _ in .replace }); XCTFail() }
        catch let failure as RemoteTransferFailure { XCTAssertEqual(failure.reason, .unsupported) }
        let renamed = try await service(fs).rename(remote("dest/a.txt"), to: "b.txt")
        XCTAssertEqual(renamed, remote("dest/b.txt"))
        do { _ = try await service(fs).rename(remote("dest/b.txt"), to: "a (2).txt"); XCTFail() }
        catch let failure as RemoteTransferFailure { XCTAssertEqual(failure.reason, .conflict) }
        let made = try await service(fs).makeFolder(in: remote("dest/"), named: "Nova pasta")
        let again = try await service(fs).makeFolder(in: remote("dest/"), named: "Nova pasta")
        XCTAssertEqual([made, again], [remote("dest/Nova pasta/"), remote("dest/Nova pasta (2)/")])
        fs.put("/srv/link", .link("/srv/dest"))
        let steps = LockedValue<[Int]>([])
        let deleted = try await service(fs).delete([remote("dest/"), remote("link")]) { done, _ in steps.update { $0.append(done) }() }
        XCTAssertEqual(deleted, 6)
        XCTAssertEqual(steps.value, [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(fs.paths, ["/", "/srv"])
    }
}

final class LockedValue<T>: @unchecked Sendable {
    private let lock = NSLock(); private var stored: T
    init(_ value: T) { stored = value }
    var value: T { lock.withLock { stored } }
    func update(_ change: @escaping (inout T) -> Void) -> () -> Void { { self.lock.withLock { change(&self.stored) } } }
}
