// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Where the system's `NSFileViewer` setting is read and written: the app that other apps' "Show in
/// Finder" opens (`NSWorkspace.activateFileViewerSelecting`, `open -R`). Tests use a value in memory.
public struct FileViewerSetting: Sendable {
    public let read: @Sendable () -> String?
    public let write: @Sendable (String?) -> Void
    public init(read: @escaping @Sendable () -> String?, write: @escaping @Sendable (String?) -> Void) {
        self.read = read
        self.write = write
    }

    /// The global preference every app reads (`defaults -g NSFileViewer`).
    public static let system = FileViewerSetting(
        read: { CFPreferencesCopyAppValue("NSFileViewer" as CFString, kCFPreferencesAnyApplication) as? String },
        write: { value in
            CFPreferencesSetAppValue("NSFileViewer" as CFString, value as CFString?, kCFPreferencesAnyApplication)
            CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        })
}

/// Options › "Open other apps' Show in Finder in My Explorer". The system decides what the setting
/// is, so the checkbox shows the real value; another file viewer chosen before (Path Finder,
/// ForkLift) is put back when the option is turned off, and one chosen after is left alone.
public final class FileViewerDefaults: @unchecked Sendable {
    public static let previousKey = "fileViewer.previous"
    private let identifier: String
    private let setting: FileViewerSetting
    private let defaults: UserDefaults

    public init(identifier: String, setting: FileViewerSetting = .system, defaults: UserDefaults = .standard) {
        self.identifier = identifier
        self.setting = setting
        self.defaults = defaults
    }

    public var isEnabled: Bool { setting.read() == identifier }

    public func enable() {
        let current = setting.read()
        guard current != identifier else { return }
        if let current, !current.isEmpty { defaults.set(current, forKey: Self.previousKey) }
        else { defaults.removeObject(forKey: Self.previousKey) }
        setting.write(identifier)
    }

    public func disable() {
        defer { defaults.removeObject(forKey: Self.previousKey) }
        guard setting.read() == identifier else { return }
        setting.write(defaults.string(forKey: Self.previousKey))
    }
}
