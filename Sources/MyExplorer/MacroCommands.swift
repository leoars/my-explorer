// SPDX-License-Identifier: Apache-2.0
import AppKit
import ExplorerCore

/// The application, so that a macro being recorded sees every key before anything else does:
/// the keyboard monitors of the windows and of the text fields consume some of them.
final class ExplorerApplication: NSApplication {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown { MainActor.assumeIsolated { MacroCommands.shared.observe(event) } }
        super.sendEvent(event)
    }
}

/// Keyboard macros, within the windows of My Explorer (docs/MACROS.md): Record starts and stops
/// the recording of the keys pressed; Run plays a recorded macro in the window in front.
@MainActor
final class MacroCommands: NSObject {
    static let shared = MacroCommands()
    static let didChange = Notification.Name("MacroCommands.didChange")

    enum State: Equatable { case idle, recording, playing(UUID) }
    private(set) var state = State.idle { didSet { NotificationCenter.default.post(name: Self.didChange, object: self) } }
    private(set) lazy var library = KeyMacroLibrary()
    private var strokes: [KeyStroke] = []
    private var lastKey: TimeInterval?
    private var playback: Task<Void, Never>?
    /// Options › Record the pauses between keys, as it was when the recording began.
    private var keepsPauses = true

    private override init() {
        super.init()
        // Renaming, deleting or choosing a macro changes what the Run button says.
        NotificationCenter.default.addObserver(forName: KeyMacroLibrary.didChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { NotificationCenter.default.post(name: MacroCommands.didChange, object: MacroCommands.shared) }
        }
    }
    /// Lets tests and the smoke run keep their macros out of the person's preferences.
    func use(_ library: KeyMacroLibrary) { self.library = library }

    // MARK: Recording

    var isRecording: Bool { state == .recording }

    func observe(_ event: NSEvent) {
        guard state == .recording, let window = event.window, NSApp.windows.contains(window) else { return }
        guard strokes.count < KeyMacro.strokeLimit else { return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        strokes.append(KeyStroke(keyCode: event.keyCode, characters: event.characters ?? "",
                                 charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
                                 modifiers: flags.rawValue, isRepeat: event.isARepeat,
                                 delay: keepsPauses ? lastKey.map { max(0, event.timestamp - $0) } ?? 0 : 0))
        lastKey = event.timestamp
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    var recordedCount: Int { strokes.count }

    func toggleRecording(in window: NSWindow?) {
        switch state {
        case .idle:
            strokes = []; lastKey = nil
            keepsPauses = ExplorerStyle.browserPreferences.recordMacroTiming
            state = .recording
        case .recording: finishRecording(in: window)
        case .playing: break
        }
    }

    /// Stops recording and keeps the keys under `name`, without asking: for the smoke run.
    @discardableResult
    func finishRecording(named name: String) -> KeyMacro? {
        guard state == .recording else { return nil }
        state = .idle
        guard !strokes.isEmpty else { return nil }
        return library.add(KeyMacro(name: name, strokes: strokes))
    }

    private func finishRecording(in window: NSWindow?) {
        let recorded = strokes
        state = .idle
        guard !recorded.isEmpty else { inform(L10n.text("macro.empty"), in: window); return }
        let suggested = library.suggestedName { L10n.format("macro.default_name", L10n.current.number($0)) }
        askName(title: L10n.text("macro.name_title"), initial: suggested, in: window) { name in
            self.library.add(KeyMacro(name: name.isEmpty ? suggested : name, strokes: recorded))
        }
    }

    // MARK: Playback

    var playingID: UUID? { if case .playing(let id) = state { return id }; return nil }

    func play(_ id: UUID) {
        guard state == .idle, let macro = library.macro(id), !macro.strokes.isEmpty else { return }
        state = .playing(id)
        playback = Task { [weak self] in
            let stopped = await self?.run(macro) ?? false
            guard let self else { return }
            self.playback = nil
            self.state = .idle
            if stopped { self.inform(L10n.text("macro.stopped"), in: NSApp.keyWindow) }
        }
    }

    func stopPlaying() { playback?.cancel() }

    /// The keys of the number row, 1 to 9 and 0 (the 10th macro), by key code: the same keys on
    /// every keyboard layout, whatever they type with Shift.
    static let numberRow: [UInt16: Int] = [18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9, 29: 10]
    static func number(forKeyCode code: UInt16) -> Int? { numberRow[code] }

    /// Shift+N: plays the macro numbered N in the list of macros. False when there is none.
    @discardableResult
    func playNumber(_ number: Int) -> Bool {
        let macros = library.macros
        guard state == .idle, (1...10).contains(number), macros.indices.contains(number - 1) else { return false }
        play(macros[number - 1].id)
        return true
    }

    /// A click on the Run button itself: stops the macro under way, or plays the chosen one.
    /// False when there is no macro, for the button to open its menu instead.
    func runCurrent() -> Bool {
        if playingID != nil { stopPlaying(); return true }
        guard state == .idle, let macro = library.current else { return state != .idle }
        play(macro.id)
        return true
    }

    /// Plays the keys one by one into the window in front. True when it had to stop because no
    /// window of the app was in front any more.
    private func run(_ macro: KeyMacro) async -> Bool {
        for stroke in macro.strokes {
            try? await Task.sleep(for: .seconds(stroke.playbackDelay))
            if Task.isCancelled { return false }
            // The folder a key opened has to be listed before the next key acts on it.
            for _ in 0..<200 {
                let loading = (NSApp.delegate as? AppDelegate)?.windows.contains { $0.session.isLoading } ?? false
                if !loading || Task.isCancelled { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard NSApp.isActive, let window = NSApp.keyWindow, NSApp.windows.contains(window) else { return true }
            let flags = NSEvent.ModifierFlags(rawValue: stroke.modifiers)
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: stroke.characters, charactersIgnoringModifiers: stroke.charactersIgnoringModifiers,
                    isARepeat: stroke.isRepeat, keyCode: stroke.keyCode) else { continue }
                NSApp.sendEvent(event)
            }
        }
        return false
    }

    // MARK: Menu of the Run button

    func fill(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        if let id = playingID {
            let stop = menu.addItem(withTitle: L10n.format("macro.stop_playing", library.macro(id)?.name ?? ""), action: #selector(stopFromMenu), keyEquivalent: "")
            stop.target = self
            return
        }
        guard !library.macros.isEmpty else {
            menu.addItem(withTitle: L10n.text("macro.none"), action: nil, keyEquivalent: "").isEnabled = false
            return
        }
        // Choosing a macro here makes it the one the button runs; the button runs it.
        let current = library.current?.id
        // Numbered as Shift+1 to Shift+0 run them: the first ten, with their key beside them.
        for (index, macro) in library.macros.enumerated() {
            let number = index + 1
            // The key as text, not as the item's key equivalent: the key is handled by the windows.
            let title = number <= 10 ? L10n.format("macro.numbered", L10n.current.number(number), macro.name) + "    ⇧" + String(number % 10) : macro.name
            let item = menu.addItem(withTitle: title, action: #selector(chooseFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = macro.id
            item.state = macro.id == current ? .on : .off
        }
        menu.addItem(.separator())
        for (key, action) in [("macro.rename", #selector(renameFromMenu(_:))), ("macro.delete", #selector(deleteFromMenu(_:)))] {
            let submenu = NSMenu()
            for macro in library.macros {
                let item = submenu.addItem(withTitle: macro.name, action: action, keyEquivalent: "")
                item.target = self
                item.representedObject = macro.id
            }
            let parent = menu.addItem(withTitle: L10n.text(key), action: nil, keyEquivalent: "")
            parent.submenu = submenu
        }
    }

    @objc private func chooseFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        library.select(id)
    }
    @objc private func stopFromMenu(_ sender: Any?) { stopPlaying() }
    @objc private func renameFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, let macro = library.macro(id) else { return }
        askName(title: L10n.text("macro.name_title"), initial: macro.name, in: NSApp.keyWindow) { name in
            self.library.rename(id, to: name)
        }
    }
    @objc private func deleteFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, let macro = library.macro(id) else { return }
        let alert = NSAlert()
        alert.messageText = L10n.format("macro.delete_confirm", macro.name)
        alert.addButton(withTitle: L10n.text("macro.delete_button"))
        alert.addButton(withTitle: L10n.text("dialog.cancel"))
        present(alert, in: NSApp.keyWindow) { response in
            if response == .alertFirstButtonReturn { self.library.remove(id) }
        }
    }

    // MARK: Dialogs

    private func askName(title: String, initial: String, in window: NSWindow?, accepted: @escaping @MainActor (String) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: L10n.text("dialog.confirm"))
        alert.addButton(withTitle: L10n.text("dialog.cancel"))
        let field = NSTextField(string: initial)
        field.frame = NSRect(x: 0, y: 0, width: 320, height: 28)
        field.setAccessibilityLabel(L10n.text("dialog.name"))
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        present(alert, in: window) { response in
            if response == .alertFirstButtonReturn { accepted(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        if alert.window.isVisible { alert.window.makeFirstResponder(field); field.selectText(nil) }
    }
    private func inform(_ message: String, in window: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = L10n.text("macro.title")
        alert.informativeText = message
        present(alert, in: window) { _ in }
    }
    private func present(_ alert: NSAlert, in window: NSWindow?, done: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        if let window, window.isVisible, window.attachedSheet == nil { alert.beginSheetModal(for: window) { done($0) } }
        else { done(DialogPlacement.runModal(alert.window) { alert.runModal() }) }
    }
}
