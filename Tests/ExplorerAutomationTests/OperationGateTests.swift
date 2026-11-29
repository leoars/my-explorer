// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
import ExplorerCore
@testable import ExplorerAutomation

/// Operations on separate items run together; on the same items they take turns, in order.
final class OperationGateTests: XCTestCase, @unchecked Sendable {
    private func url(_ path: String) -> URL { URL(fileURLWithPath: "/Users/Shared/GateTests" + path) }

    func testScopesConflictOnlyOverTheSameItemsWithAChange() {
        let folder = OperationScope(writing: [url("/A")])
        XCTAssertTrue(folder.conflicts(with: OperationScope(reading: [url("/A/b.txt")])), "Inside a changed folder")
        XCTAssertTrue(OperationScope(reading: [url("/a")]).conflicts(with: folder), "Case is not told apart")
        XCTAssertFalse(folder.conflicts(with: OperationScope(writing: [url("/AB")])), "A name that only starts the same")
        XCTAssertFalse(OperationScope(reading: [url("/A")]).conflicts(with: OperationScope(reading: [url("/A")])), "Reads go together")
        XCTAssertFalse(OperationScope(reading: [url("/A")], writing: [url("/B/A")])
            .conflicts(with: OperationScope(reading: [url("/C")], writing: [url("/B/C")])), "Two copies into one folder")
        XCTAssertTrue(OperationScope.everything.conflicts(with: OperationScope(reading: [url("/Z")])))
        let cloud = RemoteLocation.url(connectionID: UUID(), key: "photos/")
        XCTAssertTrue(OperationScope(writing: [cloud]).conflicts(with: OperationScope(reading: [cloud.appendingPathComponent("a.jpg")])))
    }

    func testSeparateItemsRunTogetherAndTheSameItemsWaitInOrder() async throws {
        let gate = SharedOperationGate(), log = GateLog()
        let first = Task {
            try await gate.run(OperationScope(writing: [self.url("/A")]), waitsForTurn: true) {
                await log.add("A start"); await log.hold("A"); await log.add("A end")
            }
        }
        await log.waitFor("A start")
        // Another folder: runs now, while A is held.
        try await gate.run(OperationScope(writing: [url("/B")]), waitsForTurn: true) { await log.add("B") }
        // The same folder: waits; a later one on A waits behind it; one elsewhere still runs.
        let second = Task { try await gate.run(OperationScope(reading: [self.url("/A/x")]), waitsForTurn: true) { await log.add("A2") } }
        try await Task.sleep(for: .milliseconds(50))
        let third = Task { try await gate.run(OperationScope(writing: [self.url("/A")]), waitsForTurn: true) { await log.add("A3") } }
        try await Task.sleep(for: .milliseconds(50))
        try await gate.run(OperationScope(writing: [url("/C")]), waitsForTurn: true) { await log.add("C") }
        // Automation is told at once.
        do { try await gate.run(OperationScope(writing: [url("/A")])) {}; XCTFail("Expected busy") }
        catch let error as AutomationError { XCTAssertEqual(error, .busy) }
        await log.release("A")
        try await first.value; try await second.value; try await third.value
        let entries = await log.entries
        XCTAssertEqual(entries, ["A start", "B", "C", "A end", "A2", "A3"])
        let idle = await gate.isIdle
        XCTAssertTrue(idle)
    }

    func testAWaitingOperationCanBeCancelledAndTheQueueMovesOn() async throws {
        let gate = SharedOperationGate(), log = GateLog()
        let holder = Task { try await gate.run(.everything, waitsForTurn: true) { await log.add("held"); await log.hold("all") } }
        await log.waitFor("held")
        let cancelled = Task { try await gate.run(OperationScope(writing: [self.url("/A")]), waitsForTurn: true) { await log.add("never") } }
        let next = Task { try await gate.run(OperationScope(writing: [self.url("/B")]), waitsForTurn: true) { await log.add("B") } }
        try await Task.sleep(for: .milliseconds(50))
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("Expected cancellation") } catch is CancellationError {}
        await log.release("all")
        try await holder.value; try await next.value
        let entries = await log.entries
        XCTAssertEqual(entries, ["held", "B"])
        let idle = await gate.isIdle
        XCTAssertTrue(idle)
    }
}

private actor GateLog {
    private(set) var entries: [String] = []
    private var watchers: [(String, CheckedContinuation<Void, Never>)] = []
    private var holds: [String: CheckedContinuation<Void, Never>] = [:]
    private var released: Set<String> = []
    func add(_ entry: String) {
        entries.append(entry)
        for (index, watcher) in watchers.enumerated().reversed() where watcher.0 == entry { watcher.1.resume(); watchers.remove(at: index) }
    }
    func waitFor(_ entry: String) async {
        if entries.contains(entry) { return }
        await withCheckedContinuation { watchers.append((entry, $0)) }
    }
    func hold(_ name: String) async {
        if released.contains(name) { return }
        await withCheckedContinuation { holds[name] = $0 }
    }
    func release(_ name: String) {
        released.insert(name)
        holds.removeValue(forKey: name)?.resume()
    }
}
