// SPDX-License-Identifier: Apache-2.0
import ExplorerCore
import XCTest

final class SpringLoadingTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 1_000)
    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    func testOpensAfterTheDelayOnTheSameFolderOnce() {
        var tracker = SpringLoadingTracker(settings: .init(delay: 0.5))
        XCTAssertEqual(tracker.hover(target: "/a", at: at(0)), .wait)
        XCTAssertEqual(tracker.deadline, at(0.5))
        XCTAssertEqual(tracker.hover(target: "/a", at: at(0.4)), .wait)
        XCTAssertEqual(tracker.hover(target: "/a", at: at(0.5)), .spring("/a"))
        XCTAssertEqual(tracker.hover(target: "/a", at: at(2)), .idle)
        XCTAssertNil(tracker.deadline)
        XCTAssertEqual(tracker.jumps, 1)
    }

    func testMovingToAnotherFolderOrNoneStartsOver() {
        var tracker = SpringLoadingTracker(settings: .init(delay: 0.5))
        _ = tracker.hover(target: "/a", at: at(0))
        XCTAssertEqual(tracker.hover(target: "/b", at: at(0.4)), .wait)
        XCTAssertEqual(tracker.hover(target: "/b", at: at(0.8)), .wait)
        XCTAssertEqual(tracker.hover(target: "/b", at: at(0.9)), .spring("/b"))
        XCTAssertEqual(tracker.hover(target: nil, at: at(1)), .idle)
        XCTAssertNil(tracker.deadline)
        // Back on a folder already opened, after leaving it: it can open again.
        XCTAssertEqual(tracker.hover(target: "/b", at: at(1.1)), .wait)
        XCTAssertEqual(tracker.hover(target: "/b", at: at(1.6)), .spring("/b"))
    }

    func testTurnedOffNeverOpens() {
        var tracker = SpringLoadingTracker(settings: .init(enabled: false))
        XCTAssertEqual(tracker.hover(target: "/a", at: at(0)), .idle)
        XCTAssertEqual(tracker.hover(target: "/a", at: at(10)), .idle)
        XCTAssertNil(tracker.deadline)
        XCTAssertFalse(tracker.end(dropped: false))
    }

    func testDelayLimitsAndSettingsRead() throws {
        XCTAssertEqual(SpringLoadingSettings(delay: 0).delay, 0.1)
        XCTAssertEqual(SpringLoadingSettings(delay: 60).delay, 3)
        XCTAssertEqual(SpringLoadingSettings(delay: .nan).delay, SpringLoadingSettings.defaultDelay)
        // A suite of its own: the system's keys are never written.
        let name = "SpringLoadingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(false, forKey: SpringLoadingSettings.enabledKey)
        defaults.set(1.25, forKey: SpringLoadingSettings.delayKey)
        XCTAssertEqual(SpringLoadingSettings(defaults: defaults), SpringLoadingSettings(enabled: false, delay: 1.25))
        defaults.set(0.01, forKey: SpringLoadingSettings.delayKey)
        XCTAssertEqual(SpringLoadingSettings(defaults: defaults).delay, 0.1)
    }

    private func history() -> NavigationHistory {
        var history = NavigationHistory(url: URL(fileURLWithPath: "/start"))
        history.visit(URL(fileURLWithPath: "/later"))
        history.goBack() // "/later" waits under Forward.
        history.remember(selection: ["/start/x"], scrollOffset: 120)
        return history
    }

    func testTwoJumpsThenCancelGoBackToTheOriginAsItWas() {
        var tracker = SpringLoadingTracker(settings: .init(delay: 0.5))
        var current = history()
        let trail = SpringTrail(origin: current)
        _ = tracker.hover(target: "/start/a", at: at(0))
        if case .spring(let path) = tracker.hover(target: "/start/a", at: at(0.5)) { current.visit(URL(fileURLWithPath: path)) }
        _ = tracker.hover(target: "/start/a/b", at: at(0.6))
        if case .spring(let path) = tracker.hover(target: "/start/a/b", at: at(1.1)) { current.visit(URL(fileURLWithPath: path)) }
        XCTAssertEqual(current.current.url.path, "/start/a/b")
        XCTAssertEqual(tracker.jumps, 2)
        XCTAssertTrue(tracker.end(dropped: false))
        let back = trail.restored()
        XCTAssertEqual(back, history())
        XCTAssertEqual(back.current.selectedPaths, ["/start/x"])
        XCTAssertEqual(back.current.scrollOffset, 120)
        XCTAssertEqual(back.forward.map(\.url.path), ["/later"])
        XCTAssertEqual(tracker.jumps, 0)
    }

    func testDropAfterTwoJumpsStaysAndBackRetracesTheJumps() {
        var tracker = SpringLoadingTracker(settings: .init(delay: 0.5))
        var current = history()
        for (index, path) in ["/start/a", "/start/a/b"].enumerated() {
            let begin = Double(index)
            _ = tracker.hover(target: path, at: at(begin))
            if case .spring(let folder) = tracker.hover(target: path, at: at(begin + 0.5)) { current.visit(URL(fileURLWithPath: folder)) }
        }
        XCTAssertFalse(tracker.end(dropped: true))
        XCTAssertEqual(current.current.url.path, "/start/a/b")
        current.goBack()
        XCTAssertEqual(current.current.url.path, "/start/a")
        current.goBack()
        XCTAssertEqual(current.current.url.path, "/start")
        XCTAssertEqual(current.current.selectedPaths, ["/start/x"])
    }

    func testNothingOpenedNeedsNoReturn() {
        var tracker = SpringLoadingTracker(settings: .init())
        _ = tracker.hover(target: "/a", at: at(0))
        XCTAssertFalse(tracker.end(dropped: false))
        XCTAssertFalse(tracker.end(dropped: true))
    }
}
