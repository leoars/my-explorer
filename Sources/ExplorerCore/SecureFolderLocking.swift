// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Why open protected folders are being locked. It decides what happens to a folder that
/// another app still has a file open in.
public enum SecureFolderLockReason: Sendable, CaseIterable {
    /// Asked by the person: the row's menu, the status bar, the File menu.
    case manual
    /// What an interrupted run left mounted, found at launch.
    case launch
    case screenLocked, sleep, userSwitched
    /// The time with no key or click in the app, set in Options, went by.
    case idle
    case quit

    /// Whether a folder in use by another app is locked all the same, with no question (what
    /// that app had not saved may be lost). Otherwise the person is told and decides.
    public var forcesWithoutAsking: Bool {
        switch self {
        case .manual, .launch: false
        case .screenLocked, .sleep, .userSwitched, .idle, .quit: true
        }
    }
}

/// The time since the last key or click in the app, against the minutes chosen in Options.
/// The clock is the caller's (seconds, any origin), so tests move it.
public struct SecureFolderIdleLock: Sendable, Equatable {
    /// The choices of Options, in minutes; 0 is "never".
    public static let choices = [0, 5, 15, 30, 60]
    public static func normalized(_ minutes: Int) -> Int { choices.contains(minutes) ? minutes : 0 }

    public private(set) var lastActivity: TimeInterval

    public init(now: TimeInterval) { lastActivity = now }

    public mutating func noteActivity(at now: TimeInterval) { lastActivity = now }

    public func isDue(at now: TimeInterval, minutes: Int) -> Bool {
        let minutes = Self.normalized(minutes)
        return minutes > 0 && now - lastActivity >= TimeInterval(minutes * 60)
    }
}
