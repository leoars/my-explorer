// SPDX-License-Identifier: Apache-2.0
#if !APP_STORE
import AppKit
import Darwin

/// As the Finder does: what this user may not move to the Trash (an item of another user, a
/// folder this user may not change) goes there after the administrator's password, which macOS
/// itself asks for, naming My Explorer. Only a move (`mv -n`, never replacing anything) runs with
/// that authority, item by item, into this user's Trash on the startup volume.
@MainActor
enum AdministratorTrash {
    enum Outcome { case moved([URL]), cancelled, failed }

    static func move(_ urls: [URL]) -> Outcome {
        let fm = FileManager.default
        let trash = fm.homeDirectoryForCurrentUser.appendingPathComponent(".Trash", isDirectory: true)
        var trashInfo = stat()
        guard !urls.isEmpty, lstat(trash.path, &trashInfo) == 0 else { return .failed }
        var reserved = Set<String>(), commands: [String] = [], moves: [(URL, URL)] = []
        for url in urls {
            var info = stat()
            // Another volume has a Trash of its own, which this does not reach.
            guard url.isFileURL, lstat(url.path, &info) == 0, info.st_dev == trashInfo.st_dev else { return .failed }
            let target = freeName(for: url, in: trash, reserved: reserved)
            reserved.insert(target.lastPathComponent)
            commands.append("/bin/mv -n -- \(quoted(url.path)) \(quoted(target.path))")
            moves.append((url, target))
        }
        let shell = commands.joined(separator: " && ")
        let source = "do shell script \"\(appleScriptEscaped(shell))\" with administrator privileges"
        var error: NSDictionary?
        _ = NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let code = error?[NSAppleScript.errorNumber] as? Int, code == -128 { return .cancelled }
        // What reached the Trash counts, whatever the script said about the rest.
        let moved = moves.filter { source, target in
            var info = stat()
            return lstat(source.path, &info) != 0 && lstat(target.path, &info) == 0
        }.map(\.0)
        return moved.isEmpty ? .failed : .moved(moved)
    }

    /// "name", or "name 2", "name 3"... as the Finder names a second item of the same name in the Trash.
    private static func freeName(for url: URL, in trash: URL, reserved: Set<String>) -> URL {
        let name = url.lastPathComponent, ext = url.pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var candidate = name, index = 2
        var info = stat()
        while reserved.contains(candidate) || lstat(trash.appendingPathComponent(candidate).path, &info) == 0 {
            candidate = "\(stem) \(index)" + (ext.isEmpty ? "" : ".\(ext)")
            index += 1
        }
        return trash.appendingPathComponent(candidate)
    }

    private static func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    private static func appleScriptEscaped(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}
#endif
