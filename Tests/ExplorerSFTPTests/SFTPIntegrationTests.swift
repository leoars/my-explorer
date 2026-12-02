// SPDX-License-Identifier: Apache-2.0
import ExplorerCore
import Foundation
import NIOSSH
import XCTest
@testable import ExplorerSFTP

/// Against the throwaway sshd of scripts/sftp-test-server.sh; skipped unless its variables are set.
final class SFTPIntegrationTests: XCTestCase {
    private struct Setup {
        let server: SFTPClient.Server, key: NIOSSHPrivateKey, otherKey: NIOSSHPrivateKey, root: String, fingerprint: String
    }

    private func setup() throws -> Setup {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["SFTP_TEST_HOST"], let port = env["SFTP_TEST_PORT"].flatMap(Int.init), let user = env["SFTP_TEST_USER"],
              let key = env["SFTP_TEST_KEY"], let other = env["SFTP_TEST_OTHER_KEY"], let root = env["SFTP_TEST_ROOT"],
              let fingerprint = env["SFTP_TEST_HOST_FINGERPRINT"] else {
            throw XCTSkip("scripts/sftp-test-server.sh start não foi rodado")
        }
        return Setup(server: .init(host: host, port: port, user: user),
                     key: try SFTPKeyReader.read(String(contentsOfFile: key, encoding: .utf8)),
                     otherKey: try SFTPKeyReader.read(String(contentsOfFile: other, encoding: .utf8)),
                     root: root, fingerprint: fingerprint)
    }

    private func trusting(_ expected: String) -> SFTPClient.HostKeyCheck {
        { _, found in found == expected ? .trusted : .changed(expected: expected) }
    }

    private func folder(_ setup: Setup) throws -> String {
        let name = "t-\(UUID().uuidString.prefix(8))"
        let path = try RemotePath.join(setup.root, name)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        return path
    }

    private func local() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sftp-local-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testFullRoundTrip() async throws {
        let setup = try setup(), base = try folder(setup), here = try local()
        let client = try await SFTPClient.connect(to: setup.server, authentication: .key(setup.key), hostKey: trusting(setup.fingerprint))
        defer { Task { await client.close() } }
        let home = try await client.home()
        XCTAssertFalse(home.isEmpty)

        // 3 MB and a bit: many blocks in flight, and a last short one.
        var bytes = Data(count: 3 * 1024 * 1024 + 1234)
        bytes.withUnsafeMutableBytes { for i in 0..<$0.count { $0[i] = UInt8(truncatingIfNeeded: i &* 31 &+ i >> 9) } }
        let source = here.appendingPathComponent("grande.bin"); try bytes.write(to: source)
        let remote = try RemotePath.join(base, "grande.bin")
        let seen = LockedBox<Int64>(0)
        try await client.upload(source, to: remote, replacing: false) { done, _ in seen.set(done) }
        XCTAssertEqual(seen.value, Int64(bytes.count))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: remote)), bytes)
        // Nothing temporary left beside it.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base), ["grande.bin"])

        // Replacing is asked for, never implied.
        do { try await client.upload(source, to: remote, replacing: false, progress: nil); XCTFail("replaced") } catch {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base), ["grande.bin"])
        try await client.upload(source, to: remote, replacing: true, progress: nil)

        let back = here.appendingPathComponent("volta.bin")
        try await client.download(remote, to: back, progress: nil)
        XCTAssertEqual(try Data(contentsOf: back), bytes)
        do { try await client.download(remote, to: back, progress: nil); XCTFail("overwrote") } catch {}

        let empty = here.appendingPathComponent("vazio"); try Data().write(to: empty)
        try await client.upload(empty, to: try RemotePath.join(base, "vazio"), replacing: false, progress: nil)
        let emptyBack = here.appendingPathComponent("vazio-volta")
        try await client.download(try RemotePath.join(base, "vazio"), to: emptyBack, progress: nil)
        XCTAssertEqual(try Data(contentsOf: emptyBack), Data())

        let sub = try RemotePath.join(base, "pasta com espaço")
        try await client.makeFolder(sub)
        try await client.rename(try RemotePath.join(base, "vazio"), to: try RemotePath.join(sub, "vazio"), replacing: false)
        try FileManager.default.createSymbolicLink(atPath: try RemotePath.join(base, "atalho"), withDestinationPath: sub)

        let items = try await client.list(base).sorted { $0.name < $1.name }
        XCTAssertEqual(items.map(\.name), ["atalho", "grande.bin", "pasta com espaço"])
        XCTAssertTrue(items[0].isDirectory && items[0].isSymbolicLink)
        XCTAssertEqual(items[1].size, Int64(bytes.count))
        XCTAssertTrue(items[2].isDirectory && !items[2].isSymbolicLink)
        XCTAssertEqual(items[2].permissionText, "rwxr-xr-x")
        XCTAssertNotNil(items[1].permissions)
        let subItem = try await client.item(at: sub)
        XCTAssertTrue(subItem.isDirectory)

        // The link goes, never what it points to.
        try await client.delete(try RemotePath.join(base, "atalho"), recursive: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try RemotePath.join(sub, "vazio")))
        do { try await client.delete(sub, recursive: false); XCTFail("removed a full folder") } catch {}
        try await client.delete(sub, recursive: true)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base), ["grande.bin"])

        do { _ = try await client.list(try RemotePath.join(base, "não existe")); XCTFail() } catch SFTPError.status(let code, _) {
            XCTAssertEqual(code, .noSuchFile)
        }
    }

    func testCancelledTransfersLeaveNothing() async throws {
        let setup = try setup(), base = try folder(setup), here = try local()
        let client = try await SFTPClient.connect(to: setup.server, authentication: .key(setup.key), hostKey: trusting(setup.fingerprint))
        defer { Task { await client.close() } }
        let big = here.appendingPathComponent("big"); try Data(count: 64 * 1024 * 1024).write(to: big)
        let remote = try RemotePath.join(base, "big")

        let upload = Task { try await client.upload(big, to: remote, replacing: false) { done, _ in if done > 1_000_000 { withUnsafeCurrentTask { $0?.cancel() } } } }
        do { try await upload.value; XCTFail("not cancelled") } catch { XCTAssertEqual(error as? SFTPError, .cancelled) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base), [])

        try FileManager.default.copyItem(atPath: big.path, toPath: remote)
        let target = here.appendingPathComponent("back")
        let download = Task { try await client.download(remote, to: target) { done, _ in if done > 1_000_000 { withUnsafeCurrentTask { $0?.cancel() } } } }
        do { try await download.value; XCTFail("not cancelled") } catch { XCTAssertEqual(error as? SFTPError, .cancelled) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: here.path), ["big"])
        // The connection is still good after both.
        let after = try await client.list(base)
        XCTAssertEqual(after.map(\.name), ["big"])
    }

    func testChangedHostKeyIsBlocked() async throws {
        let setup = try setup()
        let asked = LockedBox<Int64>(0)
        do {
            _ = try await SFTPClient.connect(to: setup.server, authentication: .key(setup.key)) { _, _ in
                asked.set(1); return .changed(expected: "SHA256:outra")
            }
            XCTFail("connected")
        } catch {
            XCTAssertEqual(error as? SFTPError, .hostKeyChanged(expected: "SHA256:outra", found: setup.fingerprint))
        }
        XCTAssertEqual(asked.value, 1)
        do {
            _ = try await SFTPClient.connect(to: setup.server, authentication: .key(setup.key)) { _, _ in .rejected }
            XCTFail("connected")
        } catch { XCTAssertEqual(error as? SFTPError, .hostKeyRejected) }
    }

    func testRefusedSignInEndsQuickly() async throws {
        let setup = try setup(), start = Date()
        for authentication: SFTPClient.Authentication in [.key(setup.otherKey), .password("errada")] {
            do {
                _ = try await SFTPClient.connect(to: setup.server, authentication: authentication, hostKey: trusting(setup.fingerprint),
                                                 timeout: .seconds(10))
                XCTFail("signed in")
            } catch { XCTAssertEqual(error as? SFTPError, .authenticationFailed) }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    /// Hidden items and names beyond ASCII come back as written; the list hides what starts with ".".
    func testUnicodeAndHiddenNames() async throws {
        let setup = try setup(), base = try folder(setup)
        for name in ["ação", "日本語.txt", ".oculto", "com espaço"] {
            FileManager.default.createFile(atPath: try RemotePath.join(base, name), contents: Data("x".utf8))
        }
        let client = try await SFTPClient.connect(to: setup.server, authentication: .key(setup.key), hostKey: trusting(setup.fingerprint))
        defer { Task { await client.close() } }
        let items = try await client.list(base)
        XCTAssertEqual(Set(items.map(\.name)), ["ação", "日本語.txt", ".oculto", "com espaço"])
        let id = UUID()
        let shown = RemoteEntries.entries(items, connectionID: id, folderKey: "", showHidden: false).map(\.name)
        XCTAssertEqual(Set(shown), ["ação", "日本語.txt", "com espaço"])
        XCTAssertNotNil(items.first?.permissions)
    }

    /// The transfer service over a real server: a tree both ways, replacing, moving, deleting, dates.
    func testTransfersOverSFTP() async throws {
        let setup = try setup(), base = try folder(setup), here = try local()
        let client = try await SFTPClient.connect(to: setup.server, authentication: .key(setup.key), hostKey: trusting(setup.fingerprint))
        defer { Task { await client.close() } }
        let id = UUID()
        let service = RemoteTransferService { _ in RemoteSessions.Session(fileSystem: client, root: base) }
        let tree = here.appendingPathComponent("Fotos de 2026")
        try FileManager.default.createDirectory(at: tree.appendingPathComponent("ação e espaço"), withIntermediateDirectories: true)
        try Data("日本".utf8).write(to: tree.appendingPathComponent("ação e espaço/日本.txt"))
        let old = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: tree.appendingPathComponent("ação e espaço/日本.txt").path)
        let sent = try await service.copy([tree], to: RemoteLocation.url(connectionID: id), resolveConflict: { _ in .cancel })
        XCTAssertEqual(sent, [RemoteLocation.url(connectionID: id, key: "Fotos de 2026/")])
        let remoteFile = base + "/Fotos de 2026/ação e espaço/日本.txt"
        XCTAssertEqual(try String(contentsOfFile: remoteFile, encoding: .utf8), "日本")
        let remoteDate = try FileManager.default.attributesOfItem(atPath: remoteFile)[.modificationDate] as? Date
        XCTAssertEqual(remoteDate, old)
        // Replacing a file goes through the server's own rename that replaces.
        try Data("novo".utf8).write(to: tree.appendingPathComponent("ação e espaço/日本.txt"))
        _ = try await service.copy([tree.appendingPathComponent("ação e espaço/日本.txt")],
                                   to: RemoteLocation.url(connectionID: id, key: "Fotos de 2026/ação e espaço/"), resolveConflict: { _ in .replace })
        XCTAssertEqual(try String(contentsOfFile: remoteFile, encoding: .utf8), "novo")
        // Back to this Mac, with the dates.
        let back = here.appendingPathComponent("volta")
        try FileManager.default.createDirectory(at: back, withIntermediateDirectories: true)
        _ = try await service.copy([RemoteLocation.url(connectionID: id, key: "Fotos de 2026/")], to: back, resolveConflict: { _ in .cancel })
        XCTAssertEqual(try String(contentsOf: back.appendingPathComponent("Fotos de 2026/ação e espaço/日本.txt"), encoding: .utf8), "novo")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: back.path), ["Fotos de 2026"])
        // Moved on the server, then deleted with everything inside.
        _ = try await service.makeFolder(in: RemoteLocation.url(connectionID: id), named: "destino")
        let moved = try await service.move([RemoteLocation.url(connectionID: id, key: "Fotos de 2026/")],
                                           to: RemoteLocation.url(connectionID: id, key: "destino/"), resolveConflict: { _ in .cancel })
        XCTAssertEqual(moved, [RemoteLocation.url(connectionID: id, key: "destino/Fotos de 2026/")])
        let deleted = try await service.delete([RemoteLocation.url(connectionID: id, key: "destino/")])
        XCTAssertEqual(deleted, 4)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base), [])
        // A big upload stopped: nothing left on the server.
        let big = here.appendingPathComponent("grande.bin"); try Data(count: 64 * 1024 * 1024).write(to: big)
        let upload = Task {
            try await service.copy([big], to: RemoteLocation.url(connectionID: id), resolveConflict: { _ in .cancel }) { progress in
                if progress.bytesCompleted > 2_000_000 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do { _ = try await upload.value; XCTFail("not stopped") }
        catch let failure as RemoteTransferFailure { XCTAssertEqual(failure.reason, .cancelled) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base), [])
    }

    /// The person may take longer than the time limit to look at the key.
    func testSlowAnswerAboutTheKeyStillConnects() async throws {
        let setup = try setup()
        let client = try await SFTPClient.connect(to: setup.server, authentication: .key(setup.key), hostKey: { _, found in
            try? await Task.sleep(for: .seconds(3))
            return found == setup.fingerprint ? .trusted : .rejected
        }, timeout: .seconds(1))
        let home = try await client.home()
        XCTAssertFalse(home.isEmpty)
        await client.close()
    }

    /// A connection that goes away while the question is open closes the question.
    func testDroppedConnectionCancelsTheQuestion() async throws {
        let setup = try setup()
        guard let pidFile = ProcessInfo.processInfo.environment["SFTP_TEST_PID_FILE"],
              let pid = try? String(contentsOfFile: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw XCTSkip("sem SFTP_TEST_PID_FILE")
        }
        let cancelled = LockedBox<Int64>(0)
        do {
            _ = try await SFTPClient.connect(to: setup.server, authentication: .key(setup.key), hostKey: { _, _ in
                // The server's processes for this connection go away (the listening one stays):
                // each child of the listener with its own children, which keep the socket too.
                let kill = Process()
                kill.executableURL = URL(fileURLWithPath: "/bin/sh")
                kill.arguments = ["-c", "for c in $(pgrep -P \"$1\"); do kill $(pgrep -P $c) $c; done", "sh", pid]
                try? kill.run(); kill.waitUntilExit()
                await withTaskCancellationHandler {
                    // Bounded, so that a failure here is a failed test and not a stuck one.
                    for _ in 0..<500 where !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
                } onCancel: { cancelled.set(1) }
                return .trusted
            }, timeout: .seconds(10))
            XCTFail("connected")
        } catch { XCTAssertEqual(error as? SFTPError, .connectionLost) }
        XCTAssertEqual(cancelled.value, 1)
    }

    func testCancellingCancelsTheQuestion() async throws {
        let setup = try setup()
        let cancelled = LockedBox<Int64>(0), asked = LockedBox<Int64>(0)
        let attempt = Task {
            try await SFTPClient.connect(to: setup.server, authentication: .key(setup.key), hostKey: { _, _ in
                asked.set(1)
                await withTaskCancellationHandler {
                    // Bounded, so that a failure here is a failed test and not a stuck one.
                    for _ in 0..<500 where !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
                } onCancel: { cancelled.set(1) }
                return .trusted
            })
        }
        while asked.value == 0 { try await Task.sleep(for: .milliseconds(20)) }
        attempt.cancel()
        do { _ = try await attempt.value; XCTFail("connected") } catch { XCTAssertEqual(error as? SFTPError, .cancelled) }
        XCTAssertEqual(cancelled.value, 1)
    }

    /// OpenSSH drops, for some seconds, a source whose last connection gave up before signing in.
    func testServerDroppingOnArrivalIsToldApart() async throws {
        let setup = try setup()
        guard let port = ProcessInfo.processInfo.environment["SFTP_TEST_STRICT_PORT"].flatMap(Int.init) else { throw XCTSkip("sem SFTP_TEST_STRICT_PORT") }
        let strict = SFTPClient.Server(host: setup.server.host, port: port, user: setup.server.user)
        // Refused sign-ins add up until the penalty starts (15 seconds by default).
        var seen: [SFTPError] = []
        for _ in 0..<30 where seen.last != .closedBeforeGreeting {
            do { _ = try await SFTPClient.connect(to: strict, authentication: .key(setup.otherKey), hostKey: trusting(setup.fingerprint)) }
            catch { seen.append(error as? SFTPError ?? .badReply) }
        }
        XCTAssertEqual(seen.last, .closedBeforeGreeting, "\(seen)")
        XCTAssertTrue(seen.dropLast().allSatisfy { $0 == .authenticationFailed }, "\(seen)")
    }

    func testNothingListening() async throws {
        let setup = try setup()
        do {
            _ = try await SFTPClient.connect(to: .init(host: "127.0.0.1", port: 1, user: setup.server.user), authentication: .key(setup.key),
                                             hostKey: trusting(setup.fingerprint))
            XCTFail("connected")
        } catch { XCTAssertEqual(error as? SFTPError, .unreachable) }
    }
}

final class LockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock(); private var stored: T
    init(_ value: T) { stored = value }
    var value: T { lock.withLock { stored } }
    func set(_ value: T) { lock.withLock { stored = value } }
}
