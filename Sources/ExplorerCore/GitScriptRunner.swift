// SPDX-License-Identifier: Apache-2.0
import Foundation
import Darwin

/// Runs a `GitInteractiveAction` script inside the app, in two phases: the preview (everything the
/// script prints before it asks for confirmation) and, once the person confirms, the action. Used in
/// the App Store version, where a script file would be quarantined and refused by Gatekeeper in
/// Terminal, and in the direct version when the person chooses it (docs/APP-STORE.md, delivery G).
///
/// The script is passed to `/bin/sh -c`: nothing is written to disk. The shell runs in its own
/// process group, so cancelling stops Git and its helpers (`git-remote-https`, `ssh`) too. Output
/// (standard output and error together) is kept up to `outputLimit` and the rest is read and
/// dropped, so a large preview never blocks the script.
public final class GitScriptRunner: @unchecked Sendable {
    public struct Output: Sendable, Equatable {
        public var text: String
        public var truncated: Bool
    }
    public enum Stop: Sendable, Equatable {
        /// The script asks for confirmation; `Output` is its preview.
        case confirm(Output)
        /// The script ended (status 0 is success).
        case exited(Int32, Output)
        case timedOut(Output)
        case cancelled(Output)
    }

    /// The same isolation as the badge reads: no global or system configuration, no prompts. The
    /// identity keys given (`user.name`, `user.email`) are the ones the repository lacks: a value
    /// passed here would win over the repository's own. Hooks run (owner's decision), so the usual
    /// tool folders are on the path after the system's.
    public static func environment(identity: [String: String] = [:]) -> [String: String] {
        var environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin", "HOME": "/var/empty", "XDG_CONFIG_HOME": "/var/empty",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_SYSTEM": "/dev/null", "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_TERMINAL_PROMPT": "0", "GIT_ASKPASS": "/usr/bin/false", "SSH_ASKPASS": "/usr/bin/false",
            "GIT_SSH_COMMAND": "ssh -o BatchMode=yes", "GIT_EDITOR": "/usr/bin/false", "GIT_PAGER": "cat",
            "LC_ALL": "C", "LANG": "C"]
        let keys = identity.keys.filter { $0 == "user.name" || $0 == "user.email" }.sorted()
        if !keys.isEmpty {
            environment["GIT_CONFIG_COUNT"] = String(keys.count)
            for (index, key) in keys.enumerated() {
                environment["GIT_CONFIG_KEY_\(index)"] = key; environment["GIT_CONFIG_VALUE_\(index)"] = identity[key]
            }
        }
        return environment
    }

    /// A marker no repository content can know in advance.
    public static func newMarker() -> String { "\u{1E}MXCONFIRM-" + UUID().uuidString }

    private let lock = NSLock()
    private let marker: Data
    private let outputLimit: Int
    private var pid: pid_t = 0
    private var input: Int32 = -1
    private var output: Int32 = -1
    private var status: Int32?
    private var cancelRequested = false
    private var pending = Data()

    public init(marker: String, outputLimit: Int = 1_048_576) {
        self.marker = Data(("\n" + marker + "\n").utf8)
        self.outputLimit = max(1024, outputLimit)
    }

    /// Starts the script and reads until it asks for confirmation or ends.
    public func start(script: String, environment: [String: String], timeout: TimeInterval = 30) -> Stop {
        guard spawn(script: script, environment: environment) else { return .exited(127, Output(text: "", truncated: false)) }
        return read(until: true, timeout: timeout)
    }

    /// Answers the confirmation and reads until the script ends.
    public func confirm(timeout: TimeInterval) -> Stop {
        let fd = lock.withLock { input }
        if fd >= 0 {
            let answer = Array("OK\n".utf8)
            _ = answer.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        }
        closeInput()
        return read(until: false, timeout: timeout)
    }

    /// Declines (or stops) the script: its input closes, so the confirmation fails; then the whole
    /// process group gets SIGTERM, and SIGKILL if it is still there. Safe from any thread.
    public func cancel() {
        let group: pid_t = lock.withLock { cancelRequested = true; return status == nil ? pid : 0 }
        closeInput()
        guard group > 0 else { return }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1) { [self] in
            guard lock.withLock({ status == nil }) else { return }
            Darwin.kill(-group, SIGTERM)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1) { [self] in
                if lock.withLock({ status == nil }) { Darwin.kill(-group, SIGKILL) }
            }
        }
    }

    private func closeInput() {
        let fd: Int32 = lock.withLock { let old = input; input = -1; return old }
        if fd >= 0 { Darwin.close(fd) }
    }

    private func spawn(script: String, environment: [String: String]) -> Bool {
        var stdinPipe: [Int32] = [-1, -1], outputPipe: [Int32] = [-1, -1]
        guard pipe(&stdinPipe) == 0 else { return false }
        guard pipe(&outputPipe) == 0 else { Darwin.close(stdinPipe[0]); Darwin.close(stdinPipe[1]); return false }
        var actions: posix_spawn_file_actions_t? = nil, attributes: posix_spawnattr_t? = nil
        posix_spawn_file_actions_init(&actions); posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        posix_spawn_file_actions_adddup2(&actions, stdinPipe[0], 0)
        posix_spawn_file_actions_adddup2(&actions, outputPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, outputPipe[1], 2)
        // Only 0, 1 and 2 reach the shell; it leads a process group of its own.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attributes, 0)
        let arguments = ["/bin/sh", "-c", script]
        let variables = environment.map { "\($0.key)=\($0.value)" }
        var argv = arguments.map { strdup($0) } + [nil], envp = variables.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var child: pid_t = 0
        let result = posix_spawn(&child, "/bin/sh", &actions, &attributes, &argv, &envp)
        Darwin.close(stdinPipe[0]); Darwin.close(outputPipe[1])
        guard result == 0 else { Darwin.close(stdinPipe[1]); Darwin.close(outputPipe[0]); return false }
        _ = fcntl(stdinPipe[1], F_SETNOSIGPIPE, 1)
        _ = fcntl(outputPipe[0], F_SETFL, fcntl(outputPipe[0], F_GETFL) | O_NONBLOCK)
        lock.withLock { pid = child; input = stdinPipe[1]; output = outputPipe[0] }
        return true
    }

    /// Reads the shared output. With `until` true, stops at the confirmation marker.
    private func read(until confirmation: Bool, timeout: TimeInterval) -> Stop {
        var kept = pending, truncated = false, scan = pending
        pending = Data()
        if kept.count > outputLimit { kept = kept.prefix(outputLimit); truncated = true }
        func result() -> Output { Output(text: String(decoding: kept, as: UTF8.self), truncated: truncated) }
        func markerFound() -> Bool {
            guard confirmation, let range = scan.range(of: marker) else { return false }
            // What follows the marker belongs to the next phase.
            pending = Data(scan[range.upperBound...])
            // Without truncation the kept text ends with the scanned bytes: drop the marker and after.
            let before = scan.count - range.lowerBound
            if !truncated, kept.count >= before { kept.removeLast(before) }
            return true
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let fd = lock.withLock { output }
        guard fd >= 0 else { return .exited(lock.withLock { status } ?? 127, result()) }
        if markerFound() { return .confirm(result()) }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            if lock.withLock({ cancelRequested }), confirmation { cancel(); return finish(.cancelled(result()), fd: fd) }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { cancel(); return finish(.timedOut(result()), fd: fd) }
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            _ = poll(&item, 1, Int32(min(250, max(1, remaining * 1000))))
            // A process left running by a hook may hold the output open after the shell ends: the
            // shell's exit is the end; what is left is read for a moment, then the group stops.
            if exitedEarly(fd: fd, kept: &kept, truncated: &truncated) {
                Darwin.close(fd); lock.withLock { output = -1 }; closeInput()
                let code = lock.withLock { status } ?? 127
                if lock.withLock({ cancelRequested }) { return .cancelled(result()) }
                return .exited(code, result())
            }
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                let chunk = Data(buffer.prefix(count))
                let room = max(0, outputLimit - kept.count)
                if chunk.count > room { truncated = true }
                kept.append(chunk.prefix(room))
                // Only the marker's length is needed from the past to find it across reads.
                scan.append(chunk)
                if markerFound() { return .confirm(result()) }
                if scan.count > marker.count * 4 { scan = Data(scan.suffix(marker.count)) }
                continue
            }
            if count == 0 {
                let code = reap()
                Darwin.close(fd); lock.withLock { output = -1 }
                closeInput()
                if lock.withLock({ cancelRequested }) { return .cancelled(result()) }
                return .exited(code, result())
            }
            if errno != EAGAIN && errno != EINTR { cancel(); return finish(.exited(reap(), result()), fd: fd) }
        }
    }

    /// True when the shell has exited (its status is kept); drains the output for up to 200 ms and
    /// stops whatever of its group is left.
    private func exitedEarly(fd: Int32, kept: inout Data, truncated: inout Bool) -> Bool {
        let child = lock.withLock { pid }
        guard child > 0, lock.withLock({ status == nil }) else { return false }
        var raw: Int32 = 0
        guard waitpid(child, &raw, WNOHANG) == child else { return false }
        let code: Int32 = (raw & 0x7f) == 0 ? (raw >> 8) & 0xff : 128 + (raw & 0x7f)
        lock.withLock { status = code }
        let until = ProcessInfo.processInfo.systemUptime + 0.2
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while ProcessInfo.processInfo.systemUptime < until {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                let room = max(0, outputLimit - kept.count)
                if count > room { truncated = true }
                kept.append(contentsOf: buffer.prefix(min(count, room)))
                continue
            }
            if count == 0 { break }
            if errno != EAGAIN && errno != EINTR { break }
            usleep(10_000)
        }
        Darwin.kill(-child, SIGTERM)
        return true
    }

    private func finish(_ stop: Stop, fd: Int32) -> Stop {
        _ = reap()
        Darwin.close(fd); lock.withLock { output = -1 }
        return stop
    }

    /// Waits for the shell and returns its exit status (128 + signal when killed).
    private func reap() -> Int32 {
        if let status = lock.withLock({ status }) { return status }
        let child = lock.withLock { pid }
        guard child > 0 else { return 127 }
        var raw: Int32 = 0
        while waitpid(child, &raw, 0) < 0 && errno == EINTR {}
        let code: Int32 = (raw & 0x7f) == 0 ? (raw >> 8) & 0xff : 128 + (raw & 0x7f)
        lock.withLock { status = code }
        return code
    }
}

/// Why an action that ran inside the app failed, from Git's messages (`LC_ALL=C`).
public enum GitScriptFailure: String, Sendable {
    case credentials, network, identity, hook

    /// Looks only at the lines Git and ssh write themselves (`fatal:`, `error:`, `ssh:`, a host's
    /// "Permission denied (publickey)"), and at the shell's own error for a hook: a hook or a server
    /// that prints "authentication failed" in its own words does not make a credential failure.
    public static func classify(_ output: String) -> Self? {
        let lines = output.lowercased().split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        func git(_ line: String) -> Bool { line.hasPrefix("fatal: ") || line.hasPrefix("error: ") }
        // The shell names the hook file in its own error; a server names its hook in the rejection.
        let hookLine = { (line: String) -> Bool in
            (line.contains("/hooks/") && (line.hasSuffix(": command not found") || line.hasSuffix(": not found")
                || line.hasSuffix(": no such file or directory") || line.hasSuffix(": permission denied")))
            || (line.hasPrefix("! [remote rejected]") && line.contains("hook declined"))
        }
        if lines.contains(where: hookLine) { return .hook }
        let identity = ["unable to auto-detect email address", "no email was given", "no name was given", "empty ident name"]
        if lines.contains(where: { git($0) && identity.contains(where: $0.contains) }) { return .identity }
        let credentials = ["terminal prompts disabled", "could not read username", "could not read password", "authentication failed for",
                           "the requested url returned error: 401", "the requested url returned error: 403"]
        if lines.contains(where: { line in
            (git(line) && credentials.contains(where: line.contains))
                || (line.hasPrefix("remote: ") && line.contains("invalid username or password"))
                || line.hasSuffix(": permission denied (publickey).") || line.contains(": permission denied (publickey,")
                || line == "host key verification failed."
        }) { return .credentials }
        let network = ["could not resolve host", "failed to connect", "connection refused", "connection timed out",
                       "network is unreachable", "operation timed out"]
        if lines.contains(where: { line in
            ((git(line) || line.hasPrefix("ssh: ")) && network.contains(where: line.contains))
        }) { return .network }
        return nil
    }
}

/// The commit identity a repository's own configuration gives (global configuration is never read,
/// as in every Git process of the app).
public enum GitRepositoryIdentity {
    /// `user.name` and `user.email` from the repository's configuration, each one only when set.
    public static func read(root: URL, executable: URL) -> [String: String] {
        var values: [String: String] = [:]
        for key in ["user.name", "user.email"] {
            let marker = GitScriptRunner.newMarker()
            let runner = GitScriptRunner(marker: marker, outputLimit: 4096)
            let quoted = "'" + executable.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            let path = "'" + root.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            // A configuration that includes a FIFO or a slow volume must not hold the dialog.
            guard case .exited(0, let output) = runner.start(script: "cd -P -- \(path) && \(quoted) config --get \(key) </dev/null",
                                                              environment: GitScriptRunner.environment(), timeout: 3) else { continue }
            let text = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, !text.contains("\n") { values[key] = text }
        }
        return values
    }

    /// A name and e-mail the app may pass to Git: not empty, one line, no angle brackets, an "@".
    public static func isValid(name: String, email: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespaces), email = email.trimmingCharacters(in: .whitespaces)
        func clean(_ text: String) -> Bool { !text.unicodeScalars.contains { $0.properties.generalCategory == .control || $0 == "<" || $0 == ">" } }
        return !name.isEmpty && name.count <= 200 && clean(name) && email.count <= 254 && clean(email)
            && email.contains("@") && !email.contains(" ") && !email.hasPrefix("@") && !email.hasSuffix("@")
    }
}
