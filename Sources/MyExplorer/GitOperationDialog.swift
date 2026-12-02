// SPDX-License-Identifier: Apache-2.0
import AppKit
import ExplorerCore

/// Where the Git actions run. The App Store version always runs them inside the app: a script it
/// writes is quarantined, and Gatekeeper refuses it in Terminal. The direct version uses Terminal
/// unless the person chooses the app in Options › Integrations (docs/APP-STORE.md, delivery G).
enum GitExecution {
    static let inAppKey = "git.runInApp", nameKey = "git.commitName", emailKey = "git.commitEmail"
    /// The smoke run swaps in its own suite, so the real preferences are never written.
    nonisolated(unsafe) static var defaults = UserDefaults.standard
    static var canChoose: Bool { !RealHome.isSandboxed }
    static var runsInApp: Bool { RealHome.isSandboxed || defaults.bool(forKey: inAppKey) }
    /// The identity from Options, when it is valid.
    static var optionsIdentity: (name: String, email: String)? {
        let name = (defaults.string(forKey: nameKey) ?? "").trimmingCharacters(in: .whitespaces)
        let email = (defaults.string(forKey: emailKey) ?? "").trimmingCharacters(in: .whitespaces)
        return GitRepositoryIdentity.isValid(name: name, email: email) ? (name, email) : nil
    }
}

extension ExplorerWindowController {
    func prepareGitOperation(_ action: GitInteractiveAction, selection: GitSelection) {
        let generation = vaultPresentationGeneration
        Task {
            do {
                let service = GitStatusService()
                var paths = selection.paths
                // Revalidate the worktree, including paths captured by an open menu.
                guard case .changes(let snapshot, let changes) = try await service.review(.changes, root: selection.root, paths: paths)
                else { return }
                if action == .unstage, !paths.isEmpty {
                    for path in changes {
                        if let old = snapshot.entries[path]?.originalPath {
                            if !paths.contains(old) { paths.append(old) }
                            if !paths.contains(path) { paths.append(path) }
                        }
                    }
                }
                let alert = NSAlert()
                alert.messageText = L10n.text("git." + action.rawValue)
                let scope = (action == .stage || action == .unstage) && !paths.isEmpty ? paths.joined(separator: "\n") : selection.root.path
                let inApp = GitExecution.runsInApp
                alert.informativeText = scope + "\n\n" + L10n.text(inApp ? "git.in_app" : "git.in_terminal")
                let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 26))
                let picker = NSPopUpButton(frame: field.frame)
                switch action {
                case .commit, .createBranch:
                    let label = L10n.text(action == .commit ? "git.message" : "git.branch_name")
                    field.placeholderString = label
                    field.setAccessibilityLabel(label)
                    alert.accessoryView = field
                case .switchBranch, .fetch, .pull, .push:
                    let branches = action == .switchBranch
                    guard branches || snapshot.branch != nil else { showGitMessage(L10n.text("git.detached")); return }
                    guard case .text(let list) = try await service.review(branches ? .branches : .remotes, root: selection.root, paths: []) else { return }
                    let choices = list.split(separator: "\n").map(String.init).filter { !branches || $0 != snapshot.branch }
                    guard !choices.isEmpty else { showGitMessage(L10n.text(branches ? "git.no_branch" : "git.no_remote")); return }
                    picker.addItems(withTitles: choices)
                    picker.setAccessibilityLabel(L10n.text(branches ? "git.branch_name" : "git.remote"))
                    alert.accessoryView = picker
                    if !branches, let branch = snapshot.branch { alert.informativeText += "\n" + branch }
                default: break
                }
                alert.addButton(withTitle: L10n.text(inApp ? "git.continue" : "git.continue_terminal"))
                alert.addButton(withTitle: L10n.text("dialog.cancel"))
                guard let window, window.isVisible else { return }
                guard generation == vaultPresentationGeneration else { return }
                alert.window.representedURL = selection.root
                let response = await alert.beginSheetModal(for: window)
                guard generation == vaultPresentationGeneration, response == .alertFirstButtonReturn else { return }
                let value = alert.accessoryView === picker ? picker.titleOfSelectedItem ?? "" : field.stringValue
                if alert.accessoryView === field, value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    showGitMessage(field.placeholderString ?? "Git"); return
                }
                guard let git = GitStatusService.discoverExecutable() else { showGitMessage(L10n.text("git.not_installed_help")); return }
                if inApp {
                    try await runGitInApp(action, selection: selection, paths: paths, value: value, git: git, generation: generation)
                    return
                }
                guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal")
                else { showGitMessage(L10n.text("git.unavailable")); return }
                let script = try action.script(root: selection.root, paths: paths, executable: git, value: value,
                                               confirmation: L10n.text("git.confirm_terminal"), changed: L10n.text("git.target_changed"))
                try await launchGitScript(script, with: terminal)
            } catch let issue as GitInspectionIssue { showGitMessage(L10n.text("git.reason." + issue.rawValue)) }
            catch { showGitMessage(error.localizedDescription) }
        }
    }

    /// The same script, run by the app: its preview in a sheet, the person confirms, then a sheet
    /// with Cancel while it runs, and the result. Commits use the repository's identity, else the one
    /// in Options; without either the commit is refused before anything runs.
    private func runGitInApp(_ action: GitInteractiveAction, selection: GitSelection, paths: [String], value: String,
                             git: URL, generation: Int) async throws {
        var identity: [String: String] = [:]
        var author: String?
        if action == .commit {
            // Key by key: what the repository sets stays; Options fill only what it lacks.
            let root = selection.root
            let own = await Task.detached(operation: { GitRepositoryIdentity.read(root: root, executable: git) }).value
            let chosen = GitExecution.optionsIdentity
            for (key, fallback) in [("user.name", chosen?.name), ("user.email", chosen?.email)] where own[key] == nil {
                if let fallback { identity[key] = fallback }
            }
            guard let name = own["user.name"] ?? identity["user.name"], let email = own["user.email"] ?? identity["user.email"] else {
                showGitMessage(L10n.text("git.identity_missing")); return
            }
            author = "\(name) <\(email)>"
        }
        let marker = GitScriptRunner.newMarker()
        let script = try action.script(root: selection.root, paths: paths, executable: git, value: value,
                                       confirmation: L10n.text("git.confirm_terminal"), changed: L10n.text("git.target_changed"),
                                       mode: .app(marker: marker))
        let runner = GitScriptRunner(marker: marker)
        let environment = GitScriptRunner.environment(identity: identity)
        let first = await Task.detached { runner.start(script: script, environment: environment) }.value
        guard generation == vaultPresentationGeneration, let window, window.isVisible else { runner.cancel(); return }
        switch first {
        case .confirm(let preview):
            let sheet = NSAlert()
            sheet.messageText = L10n.text("git." + action.rawValue)
            var details = selection.root.path
            if let author { details += "\n" + L10n.format("git.author", author) }
            if preview.truncated { details += "\n" + L10n.text("git.preview_truncated") }
            sheet.informativeText = details
            sheet.accessoryView = Self.gitOutputView(preview.text)
            sheet.addButton(withTitle: L10n.text("git.confirm"))
            sheet.addButton(withTitle: L10n.text("dialog.cancel"))
            sheet.window.representedURL = selection.root
            let answer = await sheet.beginSheetModal(for: window)
            guard generation == vaultPresentationGeneration, answer == .alertFirstButtonReturn else {
                runner.cancel(); _ = await Task.detached { runner.confirm(timeout: 5) }.value; return
            }
            let progress = NSAlert()
            progress.messageText = L10n.text("git." + action.rawValue)
            progress.informativeText = L10n.text("git.running")
            progress.addButton(withTitle: L10n.text("dialog.cancel"))
            progress.beginSheetModal(for: window) { response in if response == .alertFirstButtonReturn { runner.cancel() } }
            let network = [.fetch, .pull, .push].contains(action)
            let result = await Task.detached { runner.confirm(timeout: network ? 180 : 60) }.value
            if progress.window.isVisible { window.endSheet(progress.window, returnCode: .cancel) }
            guard generation == vaultPresentationGeneration else { return }
            showGitResult(result, action: action, root: selection.root)
        case .exited(0, _) where action == .commit:
            // The commit script ends before asking when nothing is staged.
            showGitMessage(L10n.text("git.nothing_staged"))
        default:
            // Ended before asking: nothing to do, or a check of the script refused.
            showGitResult(first, action: action, root: selection.root)
        }
        gitState.update(directory: session.history.current.url, entries: session.entries, force: true)
    }

    private func showGitResult(_ stop: GitScriptRunner.Stop, action: GitInteractiveAction, root: URL) {
        guard let window, window.isVisible else { return }
        let alert = NSAlert()
        alert.messageText = L10n.text("git." + action.rawValue)
        let output: GitScriptRunner.Output
        switch stop {
        case .exited(0, let text): output = text; alert.informativeText = L10n.text("git.done")
        case .exited(_, let text):
            output = text
            switch GitScriptFailure.classify(text.text) {
            case .credentials: alert.informativeText = L10n.text("git.reason.credentials")
            case .network: alert.informativeText = L10n.text("git.reason.network")
            case .identity: alert.informativeText = L10n.text("git.identity_missing")
            case .hook: alert.informativeText = L10n.text("git.reason.hook")
            case nil: alert.informativeText = text.text.contains(L10n.text("git.target_changed")) ? L10n.text("git.target_changed") : L10n.text("git.failed")
            }
        case .timedOut(let text): output = text; alert.informativeText = L10n.text("git.reason.timedOut")
        case .cancelled(let text), .confirm(let text): output = text; alert.informativeText = L10n.text("git.reason.cancelled")
        }
        if !output.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { alert.accessoryView = Self.gitOutputView(output.text) }
        alert.addButton(withTitle: L10n.text("access.done"))
        if case .exited(let code, let text) = stop, code != 0, GitScriptFailure.classify(text.text) == .credentials {
            alert.addButton(withTitle: L10n.text("git.open_terminal"))
        }
        alert.beginSheetModal(for: window) { response in
            guard response == .alertSecondButtonReturn,
                  let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { return }
            NSWorkspace.shared.open([root], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
        }
    }

    /// Git's output, scrollable and selectable, in a monospaced font.
    static func gitOutputView(_ text: String) -> NSView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 200))
        scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
        let view = NSTextView(frame: scroll.bounds)
        view.isEditable = false; view.isSelectable = true
        view.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        view.string = text.trimmingCharacters(in: .whitespacesAndNewlines)
        view.autoresizingMask = [.width]
        view.setAccessibilityIdentifier("git.output")
        scroll.documentView = view
        return scroll
    }

    private func launchGitScript(_ script: String, with terminal: URL) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MyExplorer-Git-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let file = directory.appendingPathComponent("Git.command")
            // Terminal reads the open file descriptor after unlinking. Do not leave
            // commit messages or repository paths in the temp directory after launch.
            let program = script.replacingOccurrences(of: "#!/bin/sh\n", with: "#!/bin/sh\n/bin/rm -f -- \"$0\"\n/bin/rmdir -- \"$(/usr/bin/dirname -- \"$0\")\"\n", options: .anchored)
            try Data(program.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            _ = try await NSWorkspace.shared.open([file], withApplicationAt: terminal, configuration: .init())
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
}
