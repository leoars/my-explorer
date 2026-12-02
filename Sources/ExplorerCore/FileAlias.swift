// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Shortcuts (Finder aliases) to files and folders: made next to the original, and followed when
/// opened, so a shortcut to a folder opens the folder in My Explorer.
public enum FileAlias {
    public enum Target: Equatable, Sendable {
        case folder(URL)
        case file(URL)
        /// The original is gone, or the alias cannot be read.
        case broken
    }

    public struct Failure: Error, Sendable, Equatable {
        public enum Reason: Sendable { case notLocal, io }
        public let reason: Reason
        public init(_ reason: Reason) { self.reason = reason }
    }

    /// The shortcut's name: `format` (with one `%@` for the name) applied before the extension, so
    /// the shortcut keeps the icon of its type ("Report - Shortcut.pdf"). Folders have no extension.
    public static func aliasName(for original: URL, format: String) -> String {
        let ext = isFolder(original) ? "" : original.pathExtension
        let stem = ext.isEmpty ? original.lastPathComponent : original.deletingPathExtension().lastPathComponent
        // Not String(format:): a translation with another specifier must not take the app down.
        let named = format.replacingOccurrences(of: "%@", with: stem)
        return ext.isEmpty ? named : named + "." + ext
    }

    /// A folder, not a package: its name has no extension ("v1.2" is a folder named "v1.2").
    private static func isFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])).map { $0.isDirectory == true && $0.isPackage != true } ?? false
    }

    /// Writes a shortcut to `original` in `directory` (its own folder by default) without replacing
    /// anything: a name in use becomes "… (2)". The alias is written aside and published with an
    /// exclusive rename.
    public static func makeAlias(of original: URL, in directory: URL? = nil, format: String) throws -> URL {
        guard original.isFileURL else { throw Failure(.notLocal) }
        let folder = directory ?? original.deletingLastPathComponent()
        guard folder.isFileURL else { throw Failure(.notLocal) }
        let data: Data
        do { data = try original.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil) }
        catch { throw Failure(.io) }
        let staged = folder.appendingPathComponent(".myexplorer-alias-\(UUID().uuidString)")
        // Before the write: a write that fails halfway leaves nothing behind in the person's folder.
        defer { try? FileManager.default.removeItem(at: staged) }
        do { try URL.writeBookmarkData(data, to: staged) } catch { throw Failure(.io) }
        let folderShortcut = isFolder(original)
        var target = folder.appendingPathComponent(aliasName(for: original, format: format))
        for _ in 0..<100 {
            if renamex_np(staged.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            guard errno == EEXIST, let next = try? LocalTransferService.restoredName(target, directory: folderShortcut) else { throw Failure(.io) }
            target = next
        }
        throw Failure(.io)
    }

    /// Follows a shortcut without asking anything and without mounting volumes. It can still take a
    /// while (a network volume), so call it off the main thread.
    public static func resolve(_ alias: URL) -> Target {
        guard alias.isFileURL,
              let url = try? URL(resolvingAliasFileAt: alias, options: [.withoutUI, .withoutMounting]),
              let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]) else { return .broken }
        return values.isDirectory == true && values.isPackage != true ? .folder(url) : .file(url)
    }
}
