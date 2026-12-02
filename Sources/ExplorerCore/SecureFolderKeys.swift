// SPDX-License-Identifier: Apache-2.0
import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// Where the key of a protected folder is kept so that a fingerprint opens it, one item per
/// folder (by the `id` of its credentials). Behind a protocol: the smoke run and most tests use
/// `SecureFolderKeyStoreFake`, and never show a system prompt.
public protocol SecureFolderKeyStore: Sendable {
    /// Whether a fingerprint can open folders on this Mac, in this build.
    var isAvailable: Bool { get }
    /// Whether a key is kept for the folder. Nothing is asked.
    func holds(_ id: UUID) -> Bool
    func store(_ key: Data, for id: UUID) throws
    /// Asks for the fingerprint. nil: cancelled or refused, the key stays. Throws when the key
    /// can no longer be read (the fingerprints of this Mac changed): it is then removed.
    func key(for id: UUID, reason: String) async throws -> Data?
    func remove(_ id: UUID)
}

public struct SecureFolderKeyUnreadable: Error {}

/// The Secure Enclave: one key per folder that never leaves this Mac's chip and that the chip
/// uses only for a fingerprint enrolled when it was made (`.biometryCurrentSet`: no fallback to
/// the Mac's password, useless when the fingerprints change). The folder's key is sealed to it
/// (an ephemeral P-256 agreement, HKDF-SHA256, AES-GCM) and kept in a file of the app's own,
/// `<directory>/<id>.json`, with the chip's opaque form of its key: neither opens anything
/// without the chip and the finger.
///
/// Not the Keychain, on purpose: its biometric items need a build signed with an application
/// identifier (a provisioning profile), which the direct build does not have (-34018, measured
/// in docs/PROTECTED-FOLDERS.md). The difference that matters: the file is readable by any
/// program of this user, which could then ask the chip itself, and the person would see a
/// fingerprint prompt in that program's name.
public final class SecureFolderEnclave: SecureFolderKeyStore, @unchecked Sendable {
    private struct Record: Codable {
        var version = 1
        /// The chip's opaque form of its private key: only this Mac's chip can use it.
        let key: Data
        /// The public half of the one-time key the folder's key was sealed with.
        let ephemeral: Data
        /// The folder's key, AES-GCM (nonce, ciphertext, tag).
        let sealed: Data
        /// The set of fingerprints when it was stored, as the system names it.
        let biometry: Data?
        /// The major version of the macOS that named it: the name may change between major
        /// versions with the same fingerprints, so it is compared only within one.
        var system: Int?
    }

    private let directory: URL
    private let flags: SecAccessControlCreateFlags
    private var asksFinger: Bool { flags.contains(.biometryCurrentSet) }

    public convenience init(directory: URL) { self.init(directory: directory, flags: [.privateKeyUsage, .biometryCurrentSet]) }
    /// Tests give flags without the fingerprint, to go through the chip with no prompt.
    package init(directory: URL, flags: SecAccessControlCreateFlags) { self.directory = directory; self.flags = flags }

    public var isAvailable: Bool {
        guard SecureEnclave.isAvailable else { return false }
        return !asksFinger || LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    private func file(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }
    private func record(_ id: UUID) -> Record? {
        guard let data = try? Data(contentsOf: file(id)), let record = try? JSONDecoder().decode(Record.self, from: data),
              record.version == 1 else { return nil }
        return record
    }

    /// The name the system gives the current set of fingerprints; nil when it gives none.
    private static func biometryState() -> Data? {
        let context = LAContext()
        if #available(macOS 15, *) { return context.domainState.biometry.stateHash }
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { return nil }
        return context.evaluatedPolicyDomainState
    }

    private static func sealingKey(_ shared: SharedSecret, id: UUID, ephemeral: Data, enclave: Data) -> SymmetricKey {
        shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(id.uuidString.utf8),
                                       sharedInfo: Data("MyExplorer.SecureFolder.TouchID.v1".utf8) + ephemeral + enclave, outputByteCount: 32)
    }

    public func holds(_ id: UUID) -> Bool { record(id) != nil }

    public func store(_ key: Data, for id: UUID) throws {
        var failure: Unmanaged<CFError>?
        guard let control = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, &failure) else {
            throw failure?.takeRetainedValue() ?? CocoaError(.featureUnsupported) as Error
        }
        let enclave = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: control)
        let oneTime = P256.KeyAgreement.PrivateKey()
        let ephemeral = oneTime.publicKey.x963Representation
        let shared = try oneTime.sharedSecretFromKeyAgreement(with: enclave.publicKey)
        let sealing = Self.sealingKey(shared, id: id, ephemeral: ephemeral, enclave: enclave.publicKey.x963Representation)
        guard let sealed = try AES.GCM.seal(key, using: sealing, authenticating: Data(id.uuidString.utf8)).combined else {
            throw CocoaError(.featureUnsupported)
        }
        let record = Record(key: enclave.dataRepresentation, ephemeral: ephemeral, sealed: sealed,
                            biometry: asksFinger ? Self.biometryState() : nil,
                            system: ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let draft = directory.appendingPathComponent(".\(id.uuidString).\(UUID().uuidString)")
        guard manager.createFile(atPath: draft.path, contents: try JSONEncoder().encode(record), attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(draft.path, file(id).path) == 0 else {
            try? manager.removeItem(at: draft)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    public func key(for id: UUID, reason: String) async throws -> Data? {
        // The chip waits for the finger: off the caller's thread.
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let context = LAContext()
                context.localizedReason = reason
                continuation.resume(with: Result { try self.key(for: id, context: context) })
            }
        }
    }

    /// nil: the finger was cancelled, refused or cannot be read now, and the key stays. Throws
    /// when what is kept can no longer open anything: the fingerprints changed, the file is not
    /// what was written, or the chip does not know the key.
    package func key(for id: UUID, context: LAContext) throws -> Data? {
        guard let record = record(id) else { throw SecureFolderKeyUnreadable() }
        // Other fingerprints: said before the chip is asked, so that no prompt is shown in vain.
        // After a major update the chip is the judge; a key it refuses then stays until the
        // password opens the folder and stores a new one.
        if asksFinger, record.system == ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
           let then = record.biometry, let now = Self.biometryState(), then != now { throw SecureFolderKeyUnreadable() }
        do {
            let enclave = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: record.key, authenticationContext: context)
            let shared = try enclave.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: record.ephemeral))
            let sealing = Self.sealingKey(shared, id: id, ephemeral: record.ephemeral, enclave: enclave.publicKey.x963Representation)
            return try AES.GCM.open(AES.GCM.SealedBox(combined: record.sealed), using: sealing, authenticating: Data(id.uuidString.utf8))
        } catch let error as NSError where error.domain == LAError.errorDomain {
            return nil // Cancelled, refused, locked out, the lid closed.
        } catch {
            throw SecureFolderKeyUnreadable()
        }
    }

    public func remove(_ id: UUID) { try? FileManager.default.removeItem(at: file(id)) }
}

/// Stands for the Secure Enclave and the fingerprint in tests and in the smoke run.
package final class SecureFolderKeyStoreFake: SecureFolderKeyStore, @unchecked Sendable {
    package enum Finger: Sendable { case accepted, cancelled, unreadable }
    private let lock = NSLock()
    private var kept: [UUID: Data] = [:]
    private var enrolled = true
    private var answer = Finger.accepted
    private var reasons: [String] = []

    package init() {}
    package var isAvailable: Bool { get { lock.withLock { enrolled } } set { lock.withLock { enrolled = newValue } } }
    /// What the next fingerprint prompts answer.
    package var finger: Finger { get { lock.withLock { answer } } set { lock.withLock { answer = newValue } } }
    /// The reason given at each fingerprint prompt.
    package var asked: [String] { get { lock.withLock { reasons } } set { lock.withLock { reasons = newValue } } }
    package var keys: [UUID: Data] { get { lock.withLock { kept } } set { lock.withLock { kept = newValue } } }
    package func holds(_ id: UUID) -> Bool { lock.withLock { kept[id] != nil } }
    package func store(_ key: Data, for id: UUID) throws { lock.withLock { kept[id] = key } }
    package func remove(_ id: UUID) { lock.withLock { kept[id] = nil } }
    package func key(for id: UUID, reason: String) async throws -> Data? {
        let (finger, key) = lock.withLock { reasons.append(reason); return (answer, kept[id]) }
        switch finger {
        case .accepted: return key
        case .cancelled: return nil
        case .unreadable: throw SecureFolderKeyUnreadable()
        }
    }
}
