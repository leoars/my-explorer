// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import ExplorerCore

@MainActor
final class KeyMacroTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "MyExplorer.KeyMacroTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }
    private func stroke(_ key: UInt16, _ text: String, delay: Double = 0.1) -> KeyStroke {
        KeyStroke(keyCode: key, characters: text, charactersIgnoringModifiers: text, modifiers: 0, delay: delay)
    }

    func testMacrosAreKeptAcrossLibrariesInOrder() {
        let store = defaults()
        let library = KeyMacroLibrary(defaults: store)
        let first = library.add(KeyMacro(name: "Renomear", strokes: [stroke(120, ""), stroke(0, "a"), stroke(36, "\r")]))
        let second = library.add(KeyMacro(name: "Descer", strokes: [stroke(125, "")]))
        library.rename(second.id, to: "  Descer duas  ")
        library.rename(first.id, to: "   ")
        let reopened = KeyMacroLibrary(defaults: store)
        XCTAssertEqual(reopened.macros.map(\.name), ["Renomear", "Descer duas"])
        XCTAssertEqual(reopened.macro(first.id)?.strokes, first.strokes)
        reopened.remove(first.id)
        XCTAssertEqual(KeyMacroLibrary(defaults: store).macros.map(\.id), [second.id])
    }

    func testTheRunButtonPlaysTheChosenMacroOrTheNewest() {
        let store = defaults()
        let library = KeyMacroLibrary(defaults: store)
        XCTAssertNil(library.current)
        let first = library.add(KeyMacro(name: "Primeira", strokes: [stroke(125, "")]))
        let second = library.add(KeyMacro(name: "Segunda", strokes: [stroke(126, "")]))
        XCTAssertEqual(library.current?.id, second.id, "A new recording is the one to run")
        library.select(first.id)
        XCTAssertEqual(KeyMacroLibrary(defaults: store).current?.id, first.id, "The choice is kept")
        library.select(UUID())
        XCTAssertEqual(library.current?.id, first.id, "An unknown macro is not chosen")
        library.remove(first.id)
        XCTAssertEqual(library.current?.id, second.id, "Without the chosen one, the newest")
    }

    func testSuggestedNameSkipsTheNamesInUse() {
        let library = KeyMacroLibrary(defaults: defaults())
        let format = { (n: Int) in "Macro \(n)" }
        XCTAssertEqual(library.suggestedName(format: format), "Macro 1")
        library.add(KeyMacro(name: "Macro 1", strokes: [stroke(125, "")]))
        library.add(KeyMacro(name: "Macro 3", strokes: [stroke(125, "")]))
        XCTAssertEqual(library.suggestedName(format: format), "Macro 2")
    }

    func testPlaybackPacingAndLimits() {
        XCTAssertEqual(stroke(0, "a", delay: 0).playbackDelay, KeyMacro.shortestPause)
        XCTAssertEqual(stroke(0, "a", delay: 0.4).playbackDelay, 0.4)
        XCTAssertEqual(stroke(0, "a", delay: 30).playbackDelay, KeyMacro.longestPause)
        let long = KeyMacro(name: "Longa", strokes: Array(repeating: stroke(125, ""), count: KeyMacro.strokeLimit + 5))
        XCTAssertEqual(long.strokes.count, KeyMacro.strokeLimit)
    }

    func testAnUnreadableLibraryStartsEmpty() {
        let store = defaults()
        store.set(Data("not json".utf8), forKey: KeyMacroLibrary.key)
        XCTAssertTrue(KeyMacroLibrary(defaults: store).macros.isEmpty)
    }
}
