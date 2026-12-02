// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import ExplorerCore

/// The in-app path of the Git actions (docs/APP-STORE.md, delivery G), on disposable repositories.
final class GitScriptRunnerTests: XCTestCase {
    private var root: URL!
    private var git: URL!

    override func setUpWithError() throws {
        guard let executable = GitStatusService.discoverExecutable() else { throw XCTSkip("No git on this Mac") }
        git = executable
        root = FileManager.default.temporaryDirectory.appendingPathComponent("mx-gitrun-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try shell("init -q -b main")
        try shell("-c user.name=Fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m first")
    }
    override func tearDownWithError() throws { if let root { try? FileManager.default.removeItem(at: root) } }

    @discardableResult
    private func shell(_ arguments: String) throws -> String {
        let process = Process(), out = Pipe()
        process.executableURL = git
        process.arguments = arguments.split(separator: " ").map(String.init)
        process.currentDirectoryURL = root
        process.environment = GitScriptRunner.environment()
        process.standardOutput = out; process.standardError = out
        try process.run(); process.waitUntilExit()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }
    private func script(_ action: GitInteractiveAction, paths: [String] = [], value: String = "", marker: String) throws -> String {
        try action.script(root: root, paths: paths, executable: git, value: value, confirmation: "Type OK", changed: "Changed", mode: .app(marker: marker))
    }

    func testModesDifferOnlyInConfirmationAndGitOptions() throws {
        let marker = GitScriptRunner.newMarker()
        for action in GitInteractiveAction.allCases {
            let terminal = try action.script(root: root, paths: ["a.txt"], executable: git, value: "origin", confirmation: "Type OK", changed: "Changed")
            let app = try script(action, paths: ["a.txt"], value: "origin", marker: marker)
            let differing = zip(terminal.split(separator: "\n"), app.split(separator: "\n")).filter { $0 != $1 }
            XCTAssertEqual(terminal.split(separator: "\n").count, app.split(separator: "\n").count)
            XCTAssertEqual(differing.count, 2, action.rawValue)
            XCTAssertTrue(app.contains("user.useConfigOnly=true"))
            XCTAssertFalse(app.contains("core.hooksPath"), "hooks run inside the app too (owner's decision)")
        }
        XCTAssertThrowsError(try script(.stage, marker: "bad'marker"))
    }

    func testStageWithPreviewAndConfirmation() throws {
        try Data("one\n".utf8).write(to: root.appendingPathComponent("a.txt"))
        let marker = GitScriptRunner.newMarker()
        let runner = GitScriptRunner(marker: marker)
        guard case .confirm(let preview) = runner.start(script: try script(.stage, paths: ["a.txt"], marker: marker), environment: GitScriptRunner.environment()) else {
            return XCTFail("No confirmation")
        }
        XCTAssertTrue(preview.text.contains("add 'a.txt'"), preview.text)
        XCTAssertFalse(preview.text.contains("MXCONFIRM"))
        guard case .exited(0, _) = runner.confirm(timeout: 30) else { return XCTFail("Stage failed") }
        XCTAssertTrue(try shell("status --porcelain").contains("A  a.txt"))
    }

    func testCancelInPreviewChangesNothing() throws {
        try Data("one\n".utf8).write(to: root.appendingPathComponent("a.txt"))
        let before = try shell("status --porcelain")
        let marker = GitScriptRunner.newMarker()
        let runner = GitScriptRunner(marker: marker)
        guard case .confirm = runner.start(script: try script(.stage, paths: ["a.txt"], marker: marker), environment: GitScriptRunner.environment()) else {
            return XCTFail("No confirmation")
        }
        runner.cancel()
        let stop = runner.confirm(timeout: 10)
        if case .exited(0, _) = stop { XCTFail("Cancelled action succeeded") }
        XCTAssertEqual(try shell("status --porcelain"), before)
    }

    func testCommitNeedsAnIdentityAndUsesTheGivenOne() throws {
        try Data("one\n".utf8).write(to: root.appendingPathComponent("a.txt"))
        try shell("add a.txt")
        let marker = GitScriptRunner.newMarker()
        let first = GitScriptRunner(marker: marker)
        guard case .confirm = first.start(script: try script(.commit, value: "message", marker: marker), environment: GitScriptRunner.environment()) else {
            return XCTFail("No confirmation")
        }
        guard case .exited(let code, let output) = first.confirm(timeout: 30) else { return XCTFail("No exit") }
        XCTAssertNotEqual(code, 0)
        XCTAssertEqual(GitScriptFailure.classify(output.text), .identity, output.text)
        XCTAssertEqual(GitRepositoryIdentity.read(root: root, executable: git), [:])

        let second = GitScriptRunner(marker: marker)
        guard case .confirm = second.start(script: try script(.commit, value: "message", marker: marker), environment: GitScriptRunner.environment(identity: ["user.name": "Pessoa Teste", "user.email": "pessoa@example.invalid"])) else {
            return XCTFail("No confirmation")
        }
        guard case .exited(0, _) = second.confirm(timeout: 30) else { return XCTFail("Commit failed") }
        XCTAssertEqual(try shell("log -1 --format=%an|%ae|%s").trimmingCharacters(in: .newlines), "Pessoa Teste|pessoa@example.invalid|message")

        // A repository with only its e-mail keeps it; only the name comes from elsewhere.
        try shell("config user.email repo@example.invalid")
        XCTAssertEqual(GitRepositoryIdentity.read(root: root, executable: git), ["user.email": "repo@example.invalid"])
        try Data("two\n".utf8).write(to: root.appendingPathComponent("a.txt"))
        try shell("add a.txt")
        let third = GitScriptRunner(marker: marker)
        guard case .confirm = third.start(script: try script(.commit, value: "second", marker: marker), environment: GitScriptRunner.environment(identity: ["user.name": "Opções"])) else {
            return XCTFail("No confirmation")
        }
        guard case .exited(0, _) = third.confirm(timeout: 30) else { return XCTFail("Commit failed") }
        XCTAssertEqual(try shell("log -1 --format=%an|%ae").trimmingCharacters(in: .newlines), "Opções|repo@example.invalid")
        try shell("config user.name Repo")
        XCTAssertEqual(GitRepositoryIdentity.read(root: root, executable: git), ["user.name": "Repo", "user.email": "repo@example.invalid"])
    }

    func testLargePreviewIsTruncatedAndTheScriptStillFinishes() {
        let marker = GitScriptRunner.newMarker()
        let runner = GitScriptRunner(marker: marker, outputLimit: 4096)
        let script = "i=0; while [ $i -lt 2000 ]; do echo line-$i-xxxxxxxxxxxxxxxxxxxx; i=$((i+1)); done; printf '\\n%s\\n' '\(marker)'; read -r a; test \"$a\" = OK && echo done"
        guard case .confirm(let preview) = runner.start(script: script, environment: [:]) else { return XCTFail("No confirmation") }
        XCTAssertTrue(preview.truncated)
        XCTAssertLessThanOrEqual(preview.text.utf8.count, 4096)
        guard case .exited(0, let output) = runner.confirm(timeout: 10) else { return XCTFail("Did not finish") }
        XCTAssertEqual(output.text.trimmingCharacters(in: .whitespacesAndNewlines), "done")
    }

    func testTimeoutStopsTheWholeProcessGroup() {
        let runner = GitScriptRunner(marker: GitScriptRunner.newMarker())
        let started = Date()
        guard case .timedOut = runner.start(script: "sleep 30 & sleep 30; wait", environment: [:], timeout: 0.5) else { return XCTFail("No timeout") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testABackgroundProcessDoesNotHoldTheEnd() {
        let runner = GitScriptRunner(marker: GitScriptRunner.newMarker())
        let started = Date()
        guard case .exited(0, let output) = runner.start(script: "sleep 30 & echo finished", environment: [:], timeout: 10) else { return XCTFail("Not ended") }
        XCTAssertEqual(output.text.trimmingCharacters(in: .whitespacesAndNewlines), "finished")
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    func testDiscoveryPassesOverAGitThatDoesNotRun() {
        let candidates = ["/bin/sh", "/bin/ls"]
        XCTAssertNil(GitStatusService.discover(candidates: candidates, runs: { _ in false }))
        XCTAssertEqual(GitStatusService.discover(candidates: candidates, runs: { $0.path == "/bin/ls" })?.path, "/bin/ls")
        XCTAssertNil(GitStatusService.discover(candidates: ["/nonexistent/git"], runs: { _ in true }))
        XCTAssertTrue(GitStatusService.runsVersion(git))
        XCTAssertFalse(GitStatusService.runsVersion(URL(fileURLWithPath: "/usr/bin/false")))
    }

    func testDiscoveryFollowsTheSelectedDeveloperFolder() throws {
        XCTAssertEqual(GitStatusService.candidates(selectedDeveloper: nil), ["/opt/homebrew/bin/git", "/usr/local/bin/git",
            "/Library/Developer/CommandLineTools/usr/bin/git", "/Applications/Xcode.app/Contents/Developer/usr/bin/git"])
        let beta = GitStatusService.candidates(selectedDeveloper: URL(fileURLWithPath: "/Applications/Xcode-beta.app/Contents/Developer"))
        XCTAssertEqual(beta[2], "/Applications/Xcode-beta.app/Contents/Developer/usr/bin/git")
        XCTAssertEqual(beta.count, 5)
        let tools = GitStatusService.candidates(selectedDeveloper: URL(fileURLWithPath: "/Library/Developer/CommandLineTools/"))
        XCTAssertEqual(tools, GitStatusService.candidates(selectedDeveloper: nil), "no duplicate")
        XCTAssertFalse(GitStatusService.candidates(selectedDeveloper: URL(fileURLWithPath: "/")).contains("/usr/bin/git"))

        let link = root.appendingPathComponent("xcode_select_link").path
        XCTAssertNil(GitStatusService.selectedDeveloperDirectory(link: link))
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/Applications/Xcode-beta.app/Contents/Developer")
        XCTAssertEqual(GitStatusService.selectedDeveloperDirectory(link: link)?.path, "/Applications/Xcode-beta.app/Contents/Developer")
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "Tools/Developer")
        XCTAssertEqual(GitStatusService.selectedDeveloperDirectory(link: link)?.path, root.appendingPathComponent("Tools/Developer").path)
    }

    func testFailureClassification() {
        XCTAssertEqual(GitScriptFailure.classify(".git/hooks/pre-commit: line 2: npx: command not found"), .hook)
        XCTAssertEqual(GitScriptFailure.classify("fatal: could not read Username for 'https://github.com': terminal prompts disabled"), .credentials)
        XCTAssertEqual(GitScriptFailure.classify("git@github.com: Permission denied (publickey)."), .credentials)
        XCTAssertEqual(GitScriptFailure.classify("fatal: unable to access 'https://x/': Could not resolve host: x"), .network)
        XCTAssertNil(GitScriptFailure.classify("error: pathspec 'x' did not match"))
        XCTAssertEqual(GitScriptFailure.classify("fatal: Authentication failed for 'https://github.com/a/b.git/'"), .credentials)
        XCTAssertEqual(GitScriptFailure.classify("remote: Invalid username or password.\nfatal: Authentication failed for 'https://x/'"), .credentials)
        XCTAssertEqual(GitScriptFailure.classify("Host key verification failed.\nfatal: Could not read from remote repository."), .credentials)
        XCTAssertEqual(GitScriptFailure.classify("ssh: Could not resolve hostname x: nodename nor servname provided\nfatal: Could not read from remote repository."), .network)
        XCTAssertEqual(GitScriptFailure.classify(" ! [remote rejected] main -> main (pre-receive hook declined)\nerror: failed to push some refs to 'x'"), .hook)
        XCTAssertEqual(GitScriptFailure.classify("*** Please tell me who you are.\nfatal: no email was given and auto-detection is disabled"), .identity)
        // The words of a hook or a server, not of Git: no category.
        XCTAssertNil(GitScriptFailure.classify("lint: authentication failed for the registry, skipping\nchecking hooks: 3 not found"))
        XCTAssertNil(GitScriptFailure.classify("remote: Authentication failed for the CI bot\nremote: connection refused by the tracker"))
        XCTAssertNil(GitScriptFailure.classify("Please tell me who you are, said the test"))
        XCTAssertTrue(GitRepositoryIdentity.isValid(name: "Ana", email: "ana@example.com"))
        XCTAssertFalse(GitRepositoryIdentity.isValid(name: "", email: "ana@example.com"))
        XCTAssertFalse(GitRepositoryIdentity.isValid(name: "Ana <x>", email: "ana@example.com"))
        XCTAssertFalse(GitRepositoryIdentity.isValid(name: "Ana", email: "ana example.com"))
        XCTAssertFalse(GitRepositoryIdentity.isValid(name: "Ana\n", email: "ana@example.com"))
    }
}
