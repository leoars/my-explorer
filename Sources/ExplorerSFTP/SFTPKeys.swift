// SPDX-License-Identifier: Apache-2.0
import Crypto
import Foundation
import NIOSSH

/// Reads a private key for SFTP sign-in: OpenSSH keys without a passphrase (Ed25519 and ECDSA)
/// and ECDSA keys in PEM. Keys protected by a passphrase and RSA keys are refused with their own
/// reason: the app never implements cryptography of its own (the system's CryptoKit does it all).
public enum SFTPKeyReader {
    public enum Refusal: Error, Equatable, Sendable {
        /// Protected by a passphrase (bcrypt and a cipher in OpenSSH, ENCRYPTED in PEM).
        case passphraseProtected
        /// RSA, DSA or another kind the client does not sign with.
        case unsupportedType(String)
        /// Not a private key the reader knows.
        case unreadable
    }

    public static func read(_ text: String) throws -> NIOSSHPrivateKey {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("-----BEGIN OPENSSH PRIVATE KEY-----") { return try readOpenSSH(trimmed) }
        if trimmed.contains("ENCRYPTED") { throw Refusal.passphraseProtected }
        if trimmed.contains("-----BEGIN RSA PRIVATE KEY-----") { throw Refusal.unsupportedType("RSA") }
        if trimmed.contains("-----BEGIN DSA PRIVATE KEY-----") { throw Refusal.unsupportedType("DSA") }
        if trimmed.contains("PRIVATE KEY-----") {
            if let key = try? P256.Signing.PrivateKey(pemRepresentation: trimmed) { return NIOSSHPrivateKey(p256Key: key) }
            if let key = try? P384.Signing.PrivateKey(pemRepresentation: trimmed) { return NIOSSHPrivateKey(p384Key: key) }
            if let key = try? P521.Signing.PrivateKey(pemRepresentation: trimmed) { return NIOSSHPrivateKey(p521Key: key) }
            // ssh-keygen -m PEM writes the curve out in full, which CryptoKit does not take: the
            // scalar is read from the SEC1 structure and its size names the curve.
            if trimmed.contains("-----BEGIN EC PRIVATE KEY-----"), let scalar = sec1Scalar(trimmed) {
                switch scalar.count {
                // A size the curve does not have is refused below, never guessed.
                case 32: return NIOSSHPrivateKey(p256Key: try P256.Signing.PrivateKey(rawRepresentation: scalar))
                case 48: return NIOSSHPrivateKey(p384Key: try P384.Signing.PrivateKey(rawRepresentation: scalar))
                case 66: return NIOSSHPrivateKey(p521Key: try P521.Signing.PrivateKey(rawRepresentation: scalar))
                default: throw Refusal.unreadable
                }
            }
            // A PKCS#8 key of another kind (RSA in "BEGIN PRIVATE KEY", say).
            throw Refusal.unsupportedType("PKCS#8")
        }
        throw Refusal.unreadable
    }

    /// ECPrivateKey (RFC 5915): SEQUENCE { INTEGER 1, OCTET STRING privateKey, ... }.
    static func sec1Scalar(_ text: String) -> Data? {
        let body = text.components(separatedBy: .newlines).filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded: body).map({ [UInt8]($0) }) else { return nil }
        var index = 0
        func header(_ tag: UInt8) -> Int? {
            guard index + 2 <= der.count, der[index] == tag else { return nil }
            var length = Int(der[index + 1]); index += 2
            if length & 0x80 != 0 {
                let count = length & 0x7F
                guard count <= 2, index + count <= der.count else { return nil }
                length = der[index..<(index + count)].reduce(0) { $0 << 8 | Int($1) }; index += count
            }
            return index + length <= der.count ? length : nil
        }
        guard header(0x30) != nil, header(0x02) == 1, der[index] == 1 else { return nil }
        index += 1
        guard let length = header(0x04) else { return nil }
        // Some writers leave out the scalar's leading zeros (a P-521 key, half of the time).
        let scalar = der[index..<(index + length)].drop { $0 == 0 }
        index += length
        // The curve's size comes from the public point (0x04, X, Y), in [1] after the parameters.
        if index < der.count, der[index] == 0xA0, let parameters = header(0xA0) { index += parameters }
        guard index < der.count, der[index] == 0xA1, header(0xA1) != nil, let point = header(0x03),
              point >= 2, der[index] == 0, der[index + 1] == 0x04 else { return nil }
        let size = (point - 2) / 2
        guard [32, 48, 66].contains(size), scalar.count <= size else { return nil }
        return Data(repeating: 0, count: size - scalar.count) + Data(scalar)
    }

    /// The "openssh-key-v1" format (PROTOCOL.key of OpenSSH): read field by field, no cipher.
    static func readOpenSSH(_ text: String) throws -> NIOSSHPrivateKey {
        let body = text.components(separatedBy: .newlines).filter { !$0.hasPrefix("-----") }.joined()
        guard let data = Data(base64Encoded: body) else { throw Refusal.unreadable }
        var reader = Reader(data)
        guard reader.take(15) == Data("openssh-key-v1\0".utf8) else { throw Refusal.unreadable }
        let cipher = try reader.string(), kdf = try reader.string()
        _ = try reader.bytes() // kdf options
        // The passphrase is found out here, before anything of the key is read.
        guard cipher == "none", kdf == "none" else { throw Refusal.passphraseProtected }
        guard try reader.uint32() == 1 else { throw Refusal.unreadable }
        _ = try reader.bytes() // the public key
        var secret = Reader(try reader.bytes())
        guard try secret.uint32() == (try secret.uint32()) else { throw Refusal.unreadable }
        let type = try secret.string()
        switch type {
        case "ssh-ed25519":
            _ = try secret.bytes() // public
            let both = try secret.bytes() // seed and public, 64 bytes
            guard both.count == 64 else { throw Refusal.unreadable }
            return NIOSSHPrivateKey(ed25519Key: try Curve25519.Signing.PrivateKey(rawRepresentation: both.prefix(32)))
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            _ = try secret.string() // curve name
            _ = try secret.bytes() // public point
            let scalar = try secret.bytes()
            func raw(_ size: Int) -> Data {
                // An mpint: a leading zero when the top bit is set; padded to the curve's size.
                let digits = scalar.drop { $0 == 0 }
                return Data(repeating: 0, count: max(0, size - digits.count)) + digits.suffix(size)
            }
            switch type {
            case "ecdsa-sha2-nistp256": return NIOSSHPrivateKey(p256Key: try P256.Signing.PrivateKey(rawRepresentation: raw(32)))
            case "ecdsa-sha2-nistp384": return NIOSSHPrivateKey(p384Key: try P384.Signing.PrivateKey(rawRepresentation: raw(48)))
            default: return NIOSSHPrivateKey(p521Key: try P521.Signing.PrivateKey(rawRepresentation: raw(66)))
            }
        case "ssh-rsa": throw Refusal.unsupportedType("RSA")
        case "ssh-dss": throw Refusal.unsupportedType("DSA")
        default: throw Refusal.unsupportedType(type)
        }
    }

    struct Reader {
        private let data: Data
        private var offset = 0
        init(_ data: Data) { self.data = Data(data) }
        mutating func take(_ count: Int) -> Data? {
            guard count >= 0, offset + count <= data.count else { return nil }
            defer { offset += count }
            return data.subdata(in: offset..<(offset + count))
        }
        mutating func uint32() throws -> UInt32 {
            guard let bytes = take(4) else { throw Refusal.unreadable }
            return bytes.reduce(0) { $0 << 8 | UInt32($1) }
        }
        mutating func bytes() throws -> Data {
            let length = Int(try uint32())
            guard length <= 1 << 16, let bytes = take(length) else { throw Refusal.unreadable }
            return bytes
        }
        mutating func string() throws -> String {
            guard let text = String(data: try bytes(), encoding: .utf8) else { throw Refusal.unreadable }
            return text
        }
    }
}

/// The SHA256 fingerprint of a host key, as `ssh-keygen -l` writes it ("SHA256:…").
public enum SFTPFingerprint {
    public static func of(_ key: NIOSSHPublicKey) -> String {
        let parts = String(openSSHPublicKey: key).split(separator: " ")
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else { return "" }
        return "SHA256:" + Data(SHA256.hash(data: blob)).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }
    public static func type(_ key: NIOSSHPublicKey) -> String {
        String(String(openSSHPublicKey: key).split(separator: " ").first ?? "")
    }
}
