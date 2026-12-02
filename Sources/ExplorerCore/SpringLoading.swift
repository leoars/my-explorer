// SPDX-License-Identifier: Apache-2.0
import Foundation

/// The system's spring-loading setting (System Settings › Accessibility › Pointer Control):
/// whether a folder opens when a drag rests on it, and after how long.
public struct SpringLoadingSettings: Equatable, Sendable {
    public static let enabledKey = "com.apple.springing.enabled"
    public static let delayKey = "com.apple.springing.delay"
    public static let defaultDelay: TimeInterval = 0.5
    public static let delayRange: ClosedRange<TimeInterval> = 0.1...3

    public let enabled: Bool
    public let delay: TimeInterval

    public init(enabled: Bool = true, delay: TimeInterval = defaultDelay) {
        self.enabled = enabled
        self.delay = min(max(delay.isFinite ? delay : Self.defaultDelay, Self.delayRange.lowerBound), Self.delayRange.upperBound)
    }

    /// Read from the global domain, which `UserDefaults.standard` includes (also in the sandbox).
    /// Only read: nothing here writes these keys.
    public init(defaults: UserDefaults) {
        let enabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        let delay = (defaults.object(forKey: Self.delayKey) as? NSNumber)?.doubleValue ?? Self.defaultDelay
        self.init(enabled: enabled, delay: delay)
    }
}

/// When to open the folder a drag rests on: after the delay on the same folder; moving to another
/// starts over, leaving every folder stops, and a folder opens once until the drag leaves it.
public struct SpringLoadingTracker: Sendable {
    public enum Step: Equatable, Sendable { case idle, wait, spring(String) }

    public let settings: SpringLoadingSettings
    private var target: String?
    private var since: Date?
    private var fired = false
    /// Folders opened by this drag.
    public private(set) var jumps = 0

    public init(settings: SpringLoadingSettings) { self.settings = settings }

    /// When the folder now hovered should open, for a timer; nil when nothing is waiting.
    public var deadline: Date? {
        guard settings.enabled, target != nil, !fired, let since else { return nil }
        return since.addingTimeInterval(settings.delay)
    }

    /// `target` identifies the folder under the pointer, nil when the drop there would not go
    /// into a folder.
    public mutating func hover(target: String?, at now: Date) -> Step {
        guard settings.enabled, let target else { clearTarget(); return .idle }
        if target != self.target {
            self.target = target; since = now; fired = false
            return .wait
        }
        if fired { return .idle }
        if let since, now.timeIntervalSince(since) >= settings.delay {
            fired = true; jumps += 1
            return .spring(target)
        }
        return .wait
    }

    /// The drag is over. True when the window should go back to where the drag began: a folder
    /// was opened and nothing was dropped (Esc, dropped outside, left the window). After a drop
    /// the window stays where it was dropped, the owner's choice.
    public mutating func end(dropped: Bool) -> Bool {
        let back = jumps > 0 && !dropped
        clearTarget(); jumps = 0
        return back
    }

    private mutating func clearTarget() { target = nil; since = nil; fired = false }
}

/// Where a drag began, kept from the first folder it opens: the history as it was (with the
/// selection and scroll position, and the Forward entries), to put back when the drag is cancelled.
public struct SpringTrail: Equatable, Sendable {
    public let origin: NavigationHistory
    public init(origin: NavigationHistory) { self.origin = origin }
    /// The history to show again: the origin's, without the folders the drag opened.
    public func restored() -> NavigationHistory { origin }
}
