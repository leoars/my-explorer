// SPDX-License-Identifier: Apache-2.0
#if !APP_STORE
import AppKit
import Darwin

/// Once a day, the first time the app opens, it checks that macOS still grants it Full Disk
/// Access. Without it, macOS refuses moves to the iCloud Drive Trash and the reading of the Trash
/// and other protected places; and a grant made for another build of the app (the App Store
/// one, a test build) stays on in System Settings while it no longer applies. Nothing is asked
/// of macOS: the check only tries to read folders that the access opens.
@MainActor
enum FullDiskAccessCheck {
    enum State { case granted, denied, unknown }

    private static let lastCheckKey = "fullDiskAccess.lastCheck"
    private static let suppressedKey = "fullDiskAccess.dontCheck"

    /// Folders macOS only lets an app with Full Disk Access read. One that opens settles it; a
    /// refusal with none open means the access is missing; folders that do not exist say nothing.
    nonisolated static func state(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> State {
        var refused = false
        for folder in [".Trash", "Library/Safari"] {
            guard let directory = opendir(home.appendingPathComponent(folder).path) else {
                if errno == EPERM || errno == EACCES { refused = true }
                continue
            }
            closedir(directory)
            return .granted
        }
        return refused ? .denied : .unknown
    }

    /// The day's check: at most once a calendar day, never after "Don't check again", and only
    /// once the window has no other sheet on it.
    static func runIfDue(in window: @escaping () -> NSWindow?, defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: suppressedKey) else { return }
        let today = Self.day(Date())
        guard defaults.string(forKey: lastCheckKey) != today else { return }
        Task { @MainActor in
            // After the window and any notice of the last session are up.
            try? await Task.sleep(for: .seconds(2))
            for _ in 0..<60 {
                if let window = window(), window.isVisible, window.attachedSheet == nil { break }
                try? await Task.sleep(for: .seconds(1))
            }
            let state = await Task.detached { Self.state() }.value
            defaults.set(today, forKey: lastCheckKey)
            guard state == .denied, let window = window(), window.isVisible, window.attachedSheet == nil else { return }
            present(in: window, defaults: defaults)
        }
    }

    private static func present(in window: NSWindow, defaults: UserDefaults) {
        let alert = NSAlert()
        alert.messageText = L10n.text("fda.check.title")
        alert.informativeText = L10n.text("fda.check.detail")
        alert.addButton(withTitle: L10n.text("access.open_settings"))
        alert.addButton(withTitle: L10n.text("access.not_now"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = L10n.text("fda.check.dont_check")
        alert.beginSheetModal(for: window) { response in
            if alert.suppressionButton?.state == .on { defaults.set(true, forKey: suppressedKey) }
            guard response == .alertFirstButtonReturn,
                  let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") else { return }
            NSWorkspace.shared.open(url)
        }
    }

    private static func day(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
#endif
