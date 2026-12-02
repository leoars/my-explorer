// SPDX-License-Identifier: Apache-2.0
import XCTest
@testable import ExplorerCore

private struct Lost: Error {}

private final class FakeFileSystem: RemoteFileSystem, @unchecked Sendable {
    let capabilities: RemoteCapabilities = .all
    private let lock = NSLock()
    private var _closed = false, _failNext = 0, _lists = 0
    var closed: Bool { lock.withLock { _closed } }
    var lists: Int { lock.withLock { _lists } }
    func failNext(_ count: Int) { lock.withLock { _failNext = count } }
    func home() async throws -> String { "/home/a" }
    func list(_ path: String) async throws -> [RemoteItem] {
        try lock.withLock {
            _lists += 1
            if _closed { throw Lost() }
            if _failNext > 0 { _failNext -= 1; throw Lost() }
        }
        return [RemoteItem(name: "a", isDirectory: false)]
    }
    func item(at path: String) async throws -> RemoteItem { RemoteItem(name: "a", isDirectory: false) }
    func itemIfPresent(at path: String) async throws -> RemoteItem? { nil }
    func setModified(_ path: String, _ date: Date) async throws {}
    func download(_ path: String, to destination: URL, progress: RemoteProgress?) async throws {}
    func upload(_ source: URL, to path: String, replacing: Bool, progress: RemoteProgress?) async throws {}
    func makeFolder(_ path: String) async throws {}
    func rename(_ path: String, to destination: String, replacing: Bool) async throws {}
    func delete(_ path: String, recursive: Bool) async throws { throw Lost() }
    func close() async { lock.withLock { _closed = true } }
}

private actor Opener {
    var attempts: [Bool] = []
    var made: [FakeFileSystem] = []
    var delay: Duration = .zero
    var refuseWithoutPerson = false
    var failNew = 0
    func setFailNew(_ value: Int) { failNew = value }
    func setDelay(_ value: Duration) { delay = value }
    func setRefuseWithoutPerson(_ value: Bool) { refuseWithoutPerson = value }
    func open(_ interactive: Bool) async throws -> RemoteSessions.Session {
        attempts.append(interactive)
        try await Task.sleep(for: delay)
        if refuseWithoutPerson && !interactive { throw Lost() }
        let fs = FakeFileSystem(); made.append(fs); fs.failNext(failNew)
        return RemoteSessions.Session(fileSystem: fs, root: "/home/a")
    }
}

final class RemoteSessionsTests: XCTestCase {
    private func sessions(_ opener: Opener, idle: Duration = .seconds(300)) -> RemoteSessions {
        RemoteSessions(idle: idle, isConnectionLost: { $0 is Lost }) { _, interactive in try await opener.open(interactive) }
    }

    func testRequestsTogetherShareOneAttempt() async throws {
        let opener = Opener(); await opener.setDelay(.milliseconds(200))
        let pool = sessions(opener), id = UUID()
        async let first = pool.session(id, interactive: true)
        async let second = pool.session(id, interactive: true)
        async let third = pool.session(id, interactive: false)
        let all = try await [first, second, third]
        let attempts = await opener.attempts
        XCTAssertEqual(attempts.count, 1)
        XCTAssertTrue(all.allSatisfy { $0.fileSystem as AnyObject === all[0].fileSystem as AnyObject })
    }

    func testAPersonTriesAgainWhereTheBackgroundCouldNot() async throws {
        let opener = Opener(); await opener.setDelay(.milliseconds(200)); await opener.setRefuseWithoutPerson(true)
        let pool = sessions(opener), id = UUID()
        let background = Task { try await pool.session(id, interactive: false) }
        try await Task.sleep(for: .milliseconds(50))
        let window = Task { try await pool.session(id, interactive: true) }
        await XCTAssertThrowsAsync(try await background.value)
        _ = try await window.value
        let attempts = await opener.attempts
        XCTAssertEqual(attempts, [false, true])
    }

    func testReadsOpenAgainOnceWritesNever() async throws {
        let opener = Opener(), pool = sessions(opener), id = UUID()
        let first = try await pool.session(id, interactive: false)
        (first.fileSystem as! FakeFileSystem).failNext(1)
        let items = try await pool.read(id, interactive: false) { try await $0.fileSystem.list("/") }
        XCTAssertEqual(items.count, 1)
        var made = await opener.made
        XCTAssertEqual(made.count, 2)
        XCTAssertTrue(made[0].closed)
        // Lost on this one and on the next one too: read once more, then the error.
        await opener.setFailNew(1)
        made[1].failNext(1)
        await XCTAssertThrowsAsync(try await pool.read(id, interactive: false) { try await $0.fileSystem.list("/") })
        made = await opener.made
        XCTAssertEqual(made.count, 3)
        // A write is not repeated.
        await XCTAssertThrowsAsync(try await pool.write(id, interactive: false) { try await $0.fileSystem.delete("/x", recursive: false) })
        made = await opener.made
        XCTAssertEqual(made.count, 3)
        let open = await pool.isOpen(id)
        XCTAssertFalse(open)
    }

    func testIdleConnectionCloses() async throws {
        let opener = Opener(), pool = sessions(opener, idle: .milliseconds(150)), id = UUID()
        _ = try await pool.session(id, interactive: false)
        try await Task.sleep(for: .milliseconds(80))
        _ = try await pool.session(id, interactive: false) // used: stays a while longer
        try await Task.sleep(for: .milliseconds(100))
        var open = await pool.isOpen(id)
        XCTAssertTrue(open)
        try await Task.sleep(for: .milliseconds(300))
        open = await pool.isOpen(id)
        XCTAssertFalse(open)
        let made = await opener.made
        XCTAssertTrue(made[0].closed)
    }

    func testForgetClosesAndDropsAnAttemptUnderWay() async throws {
        let opener = Opener(), pool = sessions(opener), id = UUID()
        let session = try await pool.session(id, interactive: false)
        await pool.forget(id)
        XCTAssertTrue((session.fileSystem as! FakeFileSystem).closed)
        await opener.setDelay(.milliseconds(200))
        let late = Task { try await pool.session(id, interactive: false) }
        try await Task.sleep(for: .milliseconds(50))
        await pool.forget(id)
        await XCTAssertThrowsAsync(try await late.value)
        let open = await pool.isOpen(id)
        XCTAssertFalse(open)
    }

    func testEntries() {
        let id = UUID()
        let entries = RemoteEntries.entries([
            RemoteItem(name: "Fotos de 2026", isDirectory: true, permissions: 0o755),
            RemoteItem(name: ".oculto", isDirectory: false, size: 3),
            RemoteItem(name: "日本.txt", isDirectory: false, size: 10, modified: Date(timeIntervalSince1970: 5)),
            RemoteItem(name: "atalho", isDirectory: true, isSymbolicLink: true),
            RemoteItem(name: "..", isDirectory: true), RemoteItem(name: "a/b", isDirectory: false)
        ], connectionID: id, folderKey: "srv/", showHidden: false)
        XCTAssertEqual(entries.map(\.name), ["Fotos de 2026", "日本.txt", "atalho"])
        XCTAssertEqual(RemoteLocation.parse(entries[0].url)?.key, "srv/Fotos de 2026/")
        XCTAssertEqual(RemoteLocation.parse(entries[1].url)?.key, "srv/日本.txt")
        XCTAssertEqual(entries[1].size, 10)
        XCTAssertTrue(entries[2].isSymbolicLink && entries[2].isDirectory)
        XCTAssertEqual(entries[0].url.explorerParent, RemoteLocation.url(connectionID: id, key: "srv/"))
        let hidden = RemoteEntries.entries([RemoteItem(name: ".oculto", isDirectory: false)], connectionID: id, folderKey: "", showHidden: true)
        XCTAssertEqual(hidden.map(\.name), [".oculto"])
    }
}

func XCTAssertThrowsAsync<T>(_ expression: @autoclosure () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await expression(); XCTFail("No error", file: file, line: line) } catch {}
}
