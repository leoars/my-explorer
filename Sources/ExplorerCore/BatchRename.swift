// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Renaming several items at once, as the Finder does: replace text, add text, or a name with a
/// number. A rule changes only the name before the extension; folders have no extension.
public enum BatchRenameRule: Equatable, Sendable {
    public enum Position: Sendable { case before, after }
    case replace(find: String, with: String, caseSensitive: Bool)
    case add(text: String, position: Position)
    /// "Base (1)", "Base (2)"…, in the order the items are given.
    case format(base: String, start: Int)
}

public struct BatchRenamePlan: Equatable, Sendable {
    public struct Change: Equatable, Sendable {
        public let source: URL
        public let name: String
        public var target: URL { source.deletingLastPathComponent().appendingPathComponent(name) }
    }
    public enum Problem: Equatable, Sendable {
        /// Empty, ".", "..", or with "/" or ":".
        case invalidName(String)
        /// Two items of the batch would take the same name.
        case duplicate(String)
        /// An item outside the batch already has the name.
        case exists(String)
        /// The items are not all in one folder.
        case severalFolders
        /// Longer than a file name can be (255 bytes).
        case tooLong(String)
    }
    public enum Warning: Equatable, Sendable {
        /// The new name starts with a dot, so the Finder and the list hide the item.
        case becomesHidden(String)
    }
    /// Every item with its new name and what is wrong with it, for the preview.
    public struct Row: Equatable, Sendable {
        public let source: URL
        public let name: String
        public let problem: Problem?
        public let warning: Warning?
    }
    public var rows: [Row] = []
    /// What changes, in the order given; items whose name stays the same are left out.
    public let changes: [Change]
    public let problems: [Problem]
    public var warnings: [Warning] = []
    public var canRun: Bool { problems.isEmpty && !changes.isEmpty }

    /// `names` lists the folder's items (the batch included). Names are compared as the file system
    /// does on a Mac by default: without case and Unicode form.
    public static func make(_ sources: [URL], rule: BatchRenameRule, names: [String],
                            isFolder: (URL) -> Bool = BatchRename.isFolder) -> BatchRenamePlan {
        guard let folder = sources.first?.deletingLastPathComponent().standardizedFileURL.path,
              sources.allSatisfy({ $0.deletingLastPathComponent().standardizedFileURL.path == folder }) else {
            return BatchRenamePlan(changes: [], problems: sources.isEmpty ? [] : [.severalFolders])
        }
        let own = Set(sources.map { BatchRename.key($0.lastPathComponent) })
        let others = Set(names.map(BatchRename.key)).subtracting(own)
        let names = sources.enumerated().map { BatchRename.newName(for: $0.element, index: $0.offset, rule: rule, isFolder: isFolder($0.element)) }
        var counts: [String: Int] = [:]
        for name in names { counts[BatchRename.key(name), default: 0] += 1 }
        var changes: [Change] = [], problems: [Problem] = [], warnings: [Warning] = [], rows: [Row] = [], reported = Set<String>()
        for (source, name) in zip(sources, names) {
            let key = BatchRename.key(name)
            var problem: Problem?
            if !FileMutationService.validName(name) { problem = .invalidName(name) }
            else if name.utf8.count > 255 { problem = .tooLong(name) }
            else if counts[key, default: 0] > 1 { problem = .duplicate(name) }
            else if others.contains(key) { problem = .exists(name) }
            let warning: Warning? = problem == nil && name.hasPrefix(".") && !source.lastPathComponent.hasPrefix(".") ? .becomesHidden(name) : nil
            rows.append(Row(source: source, name: name, problem: problem, warning: warning))
            if let problem, problem != .duplicate(name) || reported.insert(key).inserted { problems.append(problem) }
            if let warning { warnings.append(warning) }
            if problem == nil, name != source.lastPathComponent { changes.append(Change(source: source, name: name)) }
        }
        return BatchRenamePlan(rows: rows, changes: changes, problems: problems, warnings: warnings)
    }
}

/// A rename that could not be put back: these items kept their hidden name (".myexplorer-rename-…").
public struct BatchRenameFailure: Error, Sendable, Equatable {
    public let stranded: [URL]
}

public enum BatchRename {
    public static func isFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])).map { $0.isDirectory == true && $0.isPackage != true } ?? false
    }

    /// The name and the extension a rule works on: none for folders, and none for names such as
    /// ".bashrc" or "README".
    public static func parts(_ name: String, isFolder: Bool) -> (stem: String, ext: String) {
        guard !isFolder, let dot = name.lastIndex(of: "."), dot != name.startIndex, name.index(after: dot) != name.endIndex else { return (name, "") }
        return (String(name[..<dot]), String(name[name.index(after: dot)...]))
    }

    public static func newName(for source: URL, index: Int, rule: BatchRenameRule, isFolder: Bool) -> String {
        let (stem, ext) = parts(source.lastPathComponent, isFolder: isFolder)
        let renamed: String
        switch rule {
        case .replace(let find, let with, let caseSensitive):
            renamed = find.isEmpty ? stem : stem.replacingOccurrences(of: find, with: with, options: caseSensitive ? [] : [.caseInsensitive])
        case .add(let text, .before): renamed = text + stem
        case .add(let text, .after): renamed = stem + text
        case .format(let base, let start): renamed = "\(base) (\(start + index))"
        }
        return ext.isEmpty ? renamed : renamed + "." + ext
    }

    static func key(_ name: String) -> String { name.precomposedStringWithCanonicalMapping.lowercased() }

    /// Renames in two steps (each item to a hidden name, then to its new name), so items whose names
    /// cross ("a" ↔ "b") or change only in case never meet. A failure puts back what was done, in
    /// reverse order, and throws.
    public static func run(_ plan: BatchRenamePlan) throws -> [URL] { try run(plan, move: move) }

    /// `move` is the exclusive rename; tests pass one that fails where they want.
    static func run(_ plan: BatchRenamePlan, move: (URL, URL) throws -> Void) throws -> [URL] {
        guard plan.canRun else { throw FileMutationFailure(plan.problems.isEmpty ? .io : .conflict) }
        // The same refusal as a single rename (items of an operation still being recovered), before anything moves.
        for change in plan.changes {
            do { try LocalTransferRecovery.assertExportable(change.source) } catch { throw FileMutationFailure(.io) }
        }
        let stamp = UUID().uuidString
        let staged = plan.changes.enumerated().map { $0.element.source.deletingLastPathComponent().appendingPathComponent(".myexplorer-rename-\(stamp)-\($0.offset)") }
        var hidden = 0
        do {
            for (change, temporary) in zip(plan.changes, staged) {
                try move(change.source, temporary)
                hidden += 1
            }
        } catch {
            let stranded = (0..<hidden).reversed().compactMap { index in
                (try? move(staged[index], plan.changes[index].source)) == nil ? staged[index] : nil
            }
            if !stranded.isEmpty { throw BatchRenameFailure(stranded: stranded) }
            throw error
        }
        var named = 0
        do {
            for (change, temporary) in zip(plan.changes, staged) {
                try move(temporary, change.target)
                named += 1
            }
        } catch {
            var stranded: [URL] = []
            for index in (0..<named).reversed() where (try? move(plan.changes[index].target, staged[index])) == nil {
                stranded.append(plan.changes[index].target)
            }
            for index in (0..<staged.count).reversed() where !stranded.contains(plan.changes[index].target) {
                if (try? move(staged[index], plan.changes[index].source)) == nil { stranded.append(staged[index]) }
            }
            // A renamed item that could not go back keeps its new name: only hidden names are stranded.
            let hiddenLeft = stranded.filter { $0.lastPathComponent.hasPrefix(".myexplorer-rename-") }
            if !hiddenLeft.isEmpty { throw BatchRenameFailure(stranded: hiddenLeft) }
            throw error
        }
        return plan.changes.map(\.target)
    }

    private static func move(_ source: URL, _ destination: URL) throws {
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw FileMutationFailure(errno == EEXIST || errno == ENOTEMPTY ? .conflict : .io)
        }
    }
}
