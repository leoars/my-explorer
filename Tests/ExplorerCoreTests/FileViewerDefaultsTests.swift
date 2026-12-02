// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import ExplorerCore

/// The file viewer option against a value in memory: nothing here touches the real setting.
struct FileViewerDefaultsTests {
    final class Box: @unchecked Sendable { var value: String? }

    private func make(_ initial: String?) -> (FileViewerDefaults, Box, UserDefaults, String) {
        let box = Box(); box.value = initial
        let name = "MyExplorer.FileViewerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        let setting = FileViewerSetting(read: { box.value }, write: { box.value = $0 })
        return (FileViewerDefaults(identifier: "io.github.leoars.myexplorer", setting: setting, defaults: defaults), box, defaults, name)
    }

    @Test func emptyTurnsOnAndOffWithoutLeavingTheSetting() {
        let (viewer, box, _, name) = make(nil)
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        #expect(!viewer.isEnabled)
        viewer.enable()
        #expect(viewer.isEnabled && box.value == "io.github.leoars.myexplorer")
        viewer.disable()
        #expect(!viewer.isEnabled && box.value == nil)
    }

    @Test func alreadyOursIsShownOn() {
        let (viewer, box, _, name) = make("io.github.leoars.myexplorer")
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        #expect(viewer.isEnabled)
        viewer.enable()
        #expect(box.value == "io.github.leoars.myexplorer")
        viewer.disable()
        #expect(box.value == nil)
    }

    @Test func anotherViewerBeforeIsPutBack() {
        let (viewer, box, defaults, name) = make("com.cocoatech.PathFinder")
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        #expect(!viewer.isEnabled)
        viewer.enable()
        #expect(box.value == "io.github.leoars.myexplorer")
        #expect(defaults.string(forKey: FileViewerDefaults.previousKey) == "com.cocoatech.PathFinder")
        viewer.disable()
        #expect(box.value == "com.cocoatech.PathFinder")
        #expect(defaults.string(forKey: FileViewerDefaults.previousKey) == nil)
    }

    @Test func anotherViewerChosenAfterIsLeftAlone() {
        let (viewer, box, _, name) = make(nil)
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        viewer.enable()
        box.value = "com.binarynights.ForkLift"
        #expect(!viewer.isEnabled)
        viewer.disable()
        #expect(box.value == "com.binarynights.ForkLift")
    }
}
