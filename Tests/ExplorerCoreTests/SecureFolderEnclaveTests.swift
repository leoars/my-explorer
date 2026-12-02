// SPDX-License-Identifier: Apache-2.0
import XCTest
import CryptoKit
import LocalAuthentication
@testable import ExplorerCore

/// The real Secure Enclave, with no prompt: a key made without the fingerprint goes the whole way
/// round, and one made with it is never released to a context that may not ask.
final class SecureFolderEnclaveTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        try XCTSkipUnless(SecureEnclave.isAvailable, "No Secure Enclave on this Mac")
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("enclave-\(UUID().uuidString)")
    }

    override func tearDown() { if let directory { try? FileManager.default.removeItem(at: directory) } }

    private func quiet() -> LAContext { let context = LAContext(); context.interactionNotAllowed = true; return context }
    private func file(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }

    func testAKeyGoesThroughTheChipAndTheFileHoldsNothingReadable() throws {
        let store = SecureFolderEnclave(directory: directory, flags: [.privateKeyUsage])
        XCTAssertTrue(store.isAvailable)
        let id = UUID(), other = UUID()
        let secret = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        XCTAssertFalse(store.holds(id))
        XCTAssertThrowsError(try store.key(for: id, context: quiet())) { XCTAssertTrue($0 is SecureFolderKeyUnreadable) }

        try store.store(secret, for: id)
        XCTAssertTrue(store.holds(id))
        XCTAssertFalse(store.holds(other))
        XCTAssertEqual(try store.key(for: id, context: quiet()), secret)

        let written = try Data(contentsOf: file(id))
        XCTAssertNil(written.range(of: secret))
        XCTAssertNil(written.range(of: Data(secret.base64EncodedString().utf8)))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file(id).path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [id.uuidString + ".json"])

        // Stored again: a new key of the chip, the old file replaced.
        let second = Data(repeating: 9, count: 32)
        try store.store(second, for: id)
        XCTAssertEqual(try store.key(for: id, context: quiet()), second)
        XCTAssertNotEqual(try Data(contentsOf: file(id)), written)

        // Another folder's file does not open under this folder's name.
        try FileManager.default.copyItem(at: file(id), to: file(other))
        XCTAssertThrowsError(try store.key(for: other, context: quiet())) { XCTAssertTrue($0 is SecureFolderKeyUnreadable) }

        store.remove(id)
        XCTAssertFalse(store.holds(id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file(id).path))
    }

    func testAChangedFileIsUnreadable() throws {
        let store = SecureFolderEnclave(directory: directory, flags: [.privateKeyUsage])
        let id = UUID()
        try store.store(Data(repeating: 3, count: 32), for: id)
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file(id))) as? [String: Any])
        for field in ["sealed", "ephemeral", "key"] {
            var changed = original
            var bytes = try XCTUnwrap(Data(base64Encoded: changed[field] as? String ?? ""))
            bytes[bytes.count - 1] ^= 1
            changed[field] = bytes.base64EncodedString()
            try JSONSerialization.data(withJSONObject: changed).write(to: file(id))
            XCTAssertTrue(store.holds(id))
            XCTAssertThrowsError(try store.key(for: id, context: quiet()), field) { XCTAssertTrue($0 is SecureFolderKeyUnreadable) }
        }
        try Data("{}".utf8).write(to: file(id))
        XCTAssertFalse(store.holds(id))
    }

    func testAKeyOfTheFingerprintIsNotReleasedWithoutIt() throws {
        let store = SecureFolderEnclave(directory: directory)
        let id = UUID()
        let secret = Data(repeating: 5, count: 32)
        // Made without a prompt; a Mac with no fingerprint enrolled may refuse to make it.
        do { try store.store(secret, for: id) } catch { throw XCTSkip("No key of the fingerprint on this Mac: \(error)") }
        XCTAssertTrue(store.holds(id))
        // No finger can be asked for: nothing comes out, and the key stays for the next time.
        XCTAssertNil(try store.key(for: id, context: quiet()))
        XCTAssertTrue(store.holds(id))

        // Stored under another set of fingerprints: refused before the chip is asked, on any Mac that names its set.
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file(id))) as? [String: Any])
        guard record["biometry"] != nil else { return }
        record["biometry"] = Data(repeating: 1, count: 32).base64EncodedString()
        try JSONSerialization.data(withJSONObject: record).write(to: file(id))
        XCTAssertThrowsError(try store.key(for: id, context: quiet())) { XCTAssertTrue($0 is SecureFolderKeyUnreadable) }

        // Named by another major version of macOS: not compared, the chip decides (here it may not ask).
        record["system"] = 1
        try JSONSerialization.data(withJSONObject: record).write(to: file(id))
        XCTAssertNil(try store.key(for: id, context: quiet()))
        XCTAssertTrue(store.holds(id))
    }
}
