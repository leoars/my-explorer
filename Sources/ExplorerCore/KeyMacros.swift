// SPDX-License-Identifier: Apache-2.0
import Foundation

/// One key pressed while a macro was being recorded: what it was, with its modifiers, and how
/// long after the key before it (docs/MACROS.md).
public struct KeyStroke: Codable, Equatable, Sendable {
    public var keyCode: UInt16
    public var characters: String
    public var charactersIgnoringModifiers: String
    /// `NSEvent.ModifierFlags` raw value, device-independent part only.
    public var modifiers: UInt
    public var isRepeat: Bool
    /// Seconds since the key before it; zero for the first.
    public var delay: Double

    public init(keyCode: UInt16, characters: String, charactersIgnoringModifiers: String, modifiers: UInt, isRepeat: Bool = false, delay: Double) {
        self.keyCode = keyCode; self.characters = characters; self.charactersIgnoringModifiers = charactersIgnoringModifiers
        self.modifiers = modifiers; self.isRepeat = isRepeat; self.delay = delay
    }

    /// The pause before this key when it is played: the recorded one, within limits that keep a
    /// long hesitation from stalling the macro and give quick keys time to take effect.
    public var playbackDelay: Double { min(max(delay, KeyMacro.shortestPause), KeyMacro.longestPause) }
}

/// A named sequence of keys to repeat in the windows of the app.
public struct KeyMacro: Codable, Equatable, Identifiable, Sendable {
    public static let shortestPause = 0.03
    public static let longestPause = 2.0
    public static let strokeLimit = 10_000

    public var id: UUID
    public var name: String
    public var created: Date
    public var strokes: [KeyStroke]

    public init(id: UUID = UUID(), name: String, created: Date = Date(), strokes: [KeyStroke]) {
        self.id = id; self.name = name; self.created = created; self.strokes = Array(strokes.prefix(Self.strokeLimit))
    }
}

/// The macros kept in the preferences, in the order they were recorded.
@MainActor
public final class KeyMacroLibrary {
    public static let didChange = Notification.Name("KeyMacroLibrary.didChange")
    static let key = "macros.library"
    static let currentKey = "macros.current"
    private let defaults: UserDefaults
    public private(set) var macros: [KeyMacro]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        macros = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([KeyMacro].self, from: $0) } ?? []
    }

    public func macro(_ id: UUID) -> KeyMacro? { macros.first { $0.id == id } }

    /// The macro the Run button plays: the one chosen in its menu, or the newest.
    public var current: KeyMacro? {
        defaults.string(forKey: Self.currentKey).flatMap(UUID.init(uuidString:)).flatMap(macro) ?? macros.last
    }
    public func select(_ id: UUID) {
        guard macro(id) != nil else { return }
        defaults.set(id.uuidString, forKey: Self.currentKey)
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    /// "Macro 1", "Macro 2"...: the first number no macro uses in `format`.
    public func suggestedName(format: (Int) -> String) -> String {
        let names = Set(macros.map(\.name))
        var number = 1
        while names.contains(format(number)) { number += 1 }
        return format(number)
    }

    /// Adds a macro at the end of the list.
    @discardableResult
    public func add(_ macro: KeyMacro) -> KeyMacro {
        macros.append(macro)
        defaults.set(macro.id.uuidString, forKey: Self.currentKey)
        save()
        return macro
    }
    public func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = macros.firstIndex(where: { $0.id == id }) else { return }
        macros[index].name = trimmed
        save()
    }
    public func remove(_ id: UUID) {
        macros.removeAll { $0.id == id }
        if defaults.string(forKey: Self.currentKey) == id.uuidString { defaults.removeObject(forKey: Self.currentKey) }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(macros) { defaults.set(data, forKey: Self.key) }
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}
