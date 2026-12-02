// SPDX-License-Identifier: Apache-2.0
import ExplorerCore
import NIOCore
import NIOSSH
import XCTest
@testable import ExplorerSFTP

final class SFTPCodecTests: XCTestCase {
    private func body(_ type: UInt8, id: UInt32?, _ fill: (inout ByteBuffer) -> Void) -> ByteBuffer {
        var buffer = ByteBuffer()
        buffer.writeInteger(type)
        if let id { buffer.writeInteger(id) }
        fill(&buffer)
        return buffer
    }

    func testFramerJoinsAndSplitsPackets() throws {
        var framer = SFTPFramer()
        let first = SFTPFramer.frame(body(101, id: 7) { $0.writeInteger(UInt32(0)) })
        let second = SFTPFramer.frame(body(101, id: 8) { $0.writeInteger(UInt32(1)) })
        var both = first; var copy = second; both.writeBuffer(&copy)
        // Split in an awkward place: the middle of the second length.
        let cut = first.readableBytes + 2
        XCTAssertEqual(try framer.append(both.getSlice(at: 0, length: cut)!).count, 1)
        let rest = try framer.append(both.getSlice(at: cut, length: both.readableBytes - cut)!)
        XCTAssertEqual(rest.count, 1)
        guard case .status(8, 1, _) = try SFTPReply.read(rest[0]) else { return XCTFail() }
    }

    func testFramerRefusesHugePacket() {
        var framer = SFTPFramer()
        var bytes = ByteBuffer(); bytes.writeInteger(UInt32(1 << 24))
        XCTAssertThrowsError(try framer.append(bytes))
    }

    func testStatusWithoutMessage() throws {
        guard case .status(3, 2, "") = try SFTPReply.read(body(101, id: 3) { $0.writeInteger(UInt32(2)) }) else { return XCTFail() }
    }

    func testVersionWithExtensions() throws {
        let reply = try SFTPReply.read(body(2, id: nil) {
            $0.writeInteger(UInt32(3)); $0.writeSSHString("posix-rename@openssh.com"); $0.writeSSHString("1")
        })
        guard case .version(3, let extensions) = reply else { return XCTFail() }
        XCTAssertEqual(extensions["posix-rename@openssh.com"], "1")
        XCTAssertNil(reply.id)
    }

    func testNameReplyReadsAttributes() throws {
        let reply = try SFTPReply.read(body(104, id: 9) {
            $0.writeInteger(UInt32(2))
            $0.writeSSHString("pasta"); $0.writeSSHString("drwxr-xr-x pasta")
            $0.writeInteger(UInt32(0x4 | 0x8)); $0.writeInteger(UInt32(0o040755)); $0.writeInteger(UInt32(0)); $0.writeInteger(UInt32(1_700_000_000))
            $0.writeSSHString("link"); $0.writeSSHString("")
            $0.writeInteger(UInt32(0x1 | 0x2 | 0x4 | 0x8000_0000)); $0.writeInteger(UInt64(12)); $0.writeInteger(UInt32(501)); $0.writeInteger(UInt32(20))
            $0.writeInteger(UInt32(0o120777)); $0.writeInteger(UInt32(1)); $0.writeSSHString("x"); $0.writeSSHString("y")
        })
        guard case .name(9, let names) = reply else { return XCTFail() }
        XCTAssertEqual(names.map(\.name), ["pasta", "link"])
        XCTAssertTrue(names[0].attributes.isDirectory)
        XCTAssertEqual(names[0].attributes.modified, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertTrue(names[1].attributes.isSymbolicLink)
        XCTAssertEqual(names[1].attributes.size, 12)
    }

    func testTruncatedReplyIsBad() {
        XCTAssertThrowsError(try SFTPReply.read(body(103, id: 1) { $0.writeInteger(UInt32(100)); $0.writeString("abc") }))
        XCTAssertThrowsError(try SFTPReply.read(body(250, id: 1) { _ in }))
    }

    func testRequestsAreWrittenAsTheDraftSays() {
        var open = SFTPRequest.open(id: 5, "/a b", flags: [.write, .create, .exclusive], permissions: 0o644)
        XCTAssertEqual(open.readInteger(as: UInt8.self), 3)
        XCTAssertEqual(open.readInteger(as: UInt32.self), 5)
        XCTAssertEqual(try open.readSSHString(), "/a b")
        XCTAssertEqual(open.readInteger(as: UInt32.self), 0x2A)
        XCTAssertEqual(open.readInteger(as: UInt32.self), 0x4)
        XCTAssertEqual(open.readInteger(as: UInt32.self), 0o644)
        XCTAssertEqual(open.readableBytes, 0)

        var rename = SFTPRequest.posixRename(id: 6, from: "/x", to: "/y")
        XCTAssertEqual(rename.readInteger(as: UInt8.self), 200)
        XCTAssertEqual(rename.readInteger(as: UInt32.self), 6)
        XCTAssertEqual(try rename.readSSHString(), "posix-rename@openssh.com")
        XCTAssertEqual(try rename.readSSHString(), "/x")
        XCTAssertEqual(try rename.readSSHString(), "/y")
    }

    func testRemotePaths() throws {
        XCTAssertEqual(try RemotePath.join("/home/a", "b"), "/home/a/b")
        XCTAssertEqual(try RemotePath.join("/", "b"), "/b")
        for bad in ["", ".", "..", "a/b", "a\0"] { XCTAssertThrowsError(try RemotePath.join("/x", bad)) }
        XCTAssertEqual(RemotePath.parent("/home/a/b"), "/home/a")
        XCTAssertEqual(RemotePath.parent("/b"), "/")
        XCTAssertEqual(RemotePath.parent("/home/a/"), "/home")
        XCTAssertEqual(RemotePath.name("/home/a/"), "a")
        XCTAssertEqual(RemotePath.name("/"), "/")
    }
}

/// Keys made by the system's ssh-keygen, read the way the app reads them.
final class SFTPKeyTests: XCTestCase {
    private func keygen(_ arguments: [String]) throws -> (private: String, public: String) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sftp-keys-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("key")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = arguments + ["-q", "-C", "teste", "-f", file.path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return (try String(contentsOf: file, encoding: .utf8), try String(contentsOf: file.appendingPathExtension("pub"), encoding: .utf8))
    }

    private func fingerprint(_ publicKey: String) throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sftp-fp-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("key.pub")
        try publicKey.write(to: file, atomically: true, encoding: .utf8)
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = ["-l", "-E", "sha256", "-f", file.path]
        process.standardOutput = pipe
        try process.run(); process.waitUntilExit()
        let line = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return String(line.split(separator: " ")[1])
    }

    /// The key read signs as the public key ssh-keygen wrote, with the fingerprint it shows.
    private func assertSamePublicKey(_ key: NIOSSHPrivateKey, _ publicKey: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let written = publicKey.split(separator: " ").prefix(2).joined(separator: " ")
        XCTAssertEqual(String(openSSHPublicKey: key.publicKey), written, file: file, line: line)
        XCTAssertEqual(SFTPFingerprint.of(key.publicKey), try fingerprint(publicKey), file: file, line: line)
    }

    func testEd25519WithoutPassphrase() throws {
        let pair = try keygen(["-t", "ed25519", "-N", ""])
        try assertSamePublicKey(try SFTPKeyReader.read(pair.private), pair.public)
        XCTAssertEqual(SFTPFingerprint.type(try SFTPKeyReader.read(pair.private).publicKey), "ssh-ed25519")
    }

    func testECDSAWithoutPassphrase() throws {
        for bits in ["256", "384", "521"] {
            let pair = try keygen(["-t", "ecdsa", "-b", bits, "-N", ""])
            try assertSamePublicKey(try SFTPKeyReader.read(pair.private), pair.public)
            let pem = try keygen(["-t", "ecdsa", "-b", bits, "-N", "", "-m", "PEM"])
            try assertSamePublicKey(try SFTPKeyReader.read(pem.private), pem.public)
        }
    }

    /// ssh-keygen writes a P-521 scalar without its leading zeros about half of the time.
    func testShortPEMScalars() throws {
        for _ in 0..<12 {
            let pem = try keygen(["-t", "ecdsa", "-b", "521", "-N", "", "-m", "PEM"])
            try assertSamePublicKey(try SFTPKeyReader.read(pem.private), pem.public)
        }
    }

    func testPassphraseIsRefused() throws {
        let pair = try keygen(["-t", "ed25519", "-N", "uma frase"])
        XCTAssertThrowsError(try SFTPKeyReader.read(pair.private)) { XCTAssertEqual($0 as? SFTPKeyReader.Refusal, .passphraseProtected) }
        let pem = try keygen(["-t", "ecdsa", "-N", "uma frase", "-m", "PEM"])
        XCTAssertThrowsError(try SFTPKeyReader.read(pem.private)) { XCTAssertEqual($0 as? SFTPKeyReader.Refusal, .passphraseProtected) }
    }

    func testRSAIsRefused() throws {
        for format in [[], ["-m", "PEM"], ["-m", "PKCS8"]] {
            let pair = try keygen(["-t", "rsa", "-b", "2048", "-N", ""] + format)
            XCTAssertThrowsError(try SFTPKeyReader.read(pair.private)) {
                guard case .unsupportedType? = $0 as? SFTPKeyReader.Refusal else { return XCTFail("\(format): \($0)") }
            }
        }
    }

    func testGarbageIsUnreadable() {
        XCTAssertThrowsError(try SFTPKeyReader.read("não é uma chave")) { XCTAssertEqual($0 as? SFTPKeyReader.Refusal, .unreadable) }
        XCTAssertThrowsError(try SFTPKeyReader.read("-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n-----END OPENSSH PRIVATE KEY-----")) {
            XCTAssertEqual($0 as? SFTPKeyReader.Refusal, .unreadable)
        }
    }
}
