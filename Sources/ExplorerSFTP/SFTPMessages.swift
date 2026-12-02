// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOCore

/// The SFTP version 3 messages the client uses (draft-ietf-secsh-filexfer-02), as written to and
/// read from the "sftp" subsystem of an SSH session: each packet is a length and a body.
enum SFTPType: UInt8 {
    case initialize = 1, version = 2, open = 3, close = 4, read = 5, write = 6, lstat = 7, fstat = 8
    case setstat = 9
    case opendir = 11, readdir = 12, remove = 13, mkdir = 14, rmdir = 15, realpath = 16, stat = 17, rename = 18
    case status = 101, handle = 102, data = 103, name = 104, attrs = 105
    case extended = 200, extendedReply = 201
}

/// SSH_FX_* codes of a STATUS reply.
public enum SFTPStatusCode: UInt32, Sendable {
    case ok = 0, eof = 1, noSuchFile = 2, permissionDenied = 3, failure = 4, badMessage = 5
    case noConnection = 6, connectionLost = 7, operationUnsupported = 8
}

/// File attributes, as far as the client reads them.
public struct SFTPAttributes: Equatable, Sendable {
    public var size: UInt64?
    public var permissions: UInt32?
    public var modified: Date?
    public init(size: UInt64? = nil, permissions: UInt32? = nil, modified: Date? = nil) {
        self.size = size; self.permissions = permissions; self.modified = modified
    }
    public var isDirectory: Bool { permissions.map { $0 & 0o170000 == 0o040000 } ?? false }
    public var isSymbolicLink: Bool { permissions.map { $0 & 0o170000 == 0o120000 } ?? false }

    static let sizeFlag: UInt32 = 0x1, ownersFlag: UInt32 = 0x2, permissionsFlag: UInt32 = 0x4, timesFlag: UInt32 = 0x8
    static let extendedFlag: UInt32 = 0x8000_0000

    static func read(_ buffer: inout ByteBuffer) throws -> SFTPAttributes {
        guard let flags = buffer.readInteger(as: UInt32.self) else { throw SFTPError.badReply }
        var attributes = SFTPAttributes()
        if flags & sizeFlag != 0 { attributes.size = try buffer.require(UInt64.self) }
        if flags & ownersFlag != 0 { _ = try buffer.require(UInt32.self); _ = try buffer.require(UInt32.self) }
        if flags & permissionsFlag != 0 { attributes.permissions = try buffer.require(UInt32.self) }
        if flags & timesFlag != 0 {
            _ = try buffer.require(UInt32.self) // access time
            attributes.modified = Date(timeIntervalSince1970: TimeInterval(try buffer.require(UInt32.self)))
        }
        if flags & extendedFlag != 0 {
            let count = try buffer.require(UInt32.self)
            for _ in 0..<count { _ = try buffer.readSSHString(); _ = try buffer.readSSHString() }
        }
        return attributes
    }

    /// Only permissions are ever sent (for a new folder or file); nothing else is changed.
    func write(to buffer: inout ByteBuffer) {
        if let permissions {
            buffer.writeInteger(Self.permissionsFlag)
            buffer.writeInteger(permissions)
        } else {
            buffer.writeInteger(UInt32(0))
        }
    }
}

public struct SFTPName: Equatable, Sendable {
    public let name: String
    public let attributes: SFTPAttributes
}

/// A reply of the server, by request id.
enum SFTPReply {
    case version(UInt32, extensions: [String: String])
    case status(id: UInt32, code: UInt32, message: String)
    case handle(id: UInt32, ByteBuffer)
    case data(id: UInt32, ByteBuffer)
    case name(id: UInt32, [SFTPName])
    case attrs(id: UInt32, SFTPAttributes)
    case extendedReply(id: UInt32, ByteBuffer)

    var id: UInt32? {
        switch self {
        case .version: nil
        case .status(let id, _, _), .handle(let id, _), .data(let id, _), .name(let id, _), .attrs(let id, _), .extendedReply(let id, _): id
        }
    }

    /// Reads one packet body (without its length).
    static func read(_ packet: ByteBuffer) throws -> SFTPReply {
        var body = packet
        guard let raw = body.readInteger(as: UInt8.self), let type = SFTPType(rawValue: raw) else { throw SFTPError.badReply }
        if type == .version {
            let version = try body.require(UInt32.self)
            var extensions: [String: String] = [:]
            while body.readableBytes > 0 {
                let name = try body.readSSHString(), value = try body.readSSHString()
                extensions[name] = value
            }
            return .version(version, extensions: extensions)
        }
        let id = try body.require(UInt32.self)
        switch type {
        case .status:
            let code = try body.require(UInt32.self)
            // Servers of version 3 may leave out the message and language.
            let message = body.readableBytes >= 4 ? (try? body.readSSHString()) ?? "" : ""
            return .status(id: id, code: code, message: message)
        case .handle: return .handle(id: id, try body.readSSHBytes())
        case .data: return .data(id: id, try body.readSSHBytes())
        case .name:
            let count = try body.require(UInt32.self)
            var names: [SFTPName] = []
            names.reserveCapacity(Int(min(count, 10_000)))
            for _ in 0..<count {
                let name = try body.readSSHString()
                _ = try body.readSSHString() // the long name, as ls shows it
                names.append(SFTPName(name: name, attributes: try SFTPAttributes.read(&body)))
            }
            return .name(id: id, names)
        case .attrs: return .attrs(id: id, try SFTPAttributes.read(&body))
        case .extendedReply: return .extendedReply(id: id, body)
        default: throw SFTPError.badReply
        }
    }
}

/// Builds request bodies; the connection frames them with their length.
enum SFTPRequest {
    static func initialize() -> ByteBuffer {
        var buffer = ByteBuffer()
        buffer.writeInteger(SFTPType.initialize.rawValue)
        buffer.writeInteger(UInt32(3))
        return buffer
    }

    static func make(_ type: SFTPType, id: UInt32, _ fill: (inout ByteBuffer) -> Void = { _ in }) -> ByteBuffer {
        var buffer = ByteBuffer()
        buffer.writeInteger(type.rawValue)
        buffer.writeInteger(id)
        fill(&buffer)
        return buffer
    }

    static func path(_ type: SFTPType, id: UInt32, _ path: String) -> ByteBuffer {
        make(type, id: id) { $0.writeSSHString(path) }
    }

    /// SSH_FXF_* open flags.
    struct OpenFlags: OptionSet {
        let rawValue: UInt32
        static let read = OpenFlags(rawValue: 0x01), write = OpenFlags(rawValue: 0x02)
        static let create = OpenFlags(rawValue: 0x08), truncate = OpenFlags(rawValue: 0x10), exclusive = OpenFlags(rawValue: 0x20)
    }

    static func open(id: UInt32, _ path: String, flags: OpenFlags, permissions: UInt32? = nil) -> ByteBuffer {
        make(.open, id: id) {
            $0.writeSSHString(path)
            $0.writeInteger(flags.rawValue)
            SFTPAttributes(permissions: permissions).write(to: &$0)
        }
    }

    static func handle(_ type: SFTPType, id: UInt32, _ handle: ByteBuffer) -> ByteBuffer {
        make(type, id: id) { $0.writeSSHBytes(handle) }
    }

    static func read(id: UInt32, handle: ByteBuffer, offset: UInt64, length: UInt32) -> ByteBuffer {
        make(.read, id: id) { $0.writeSSHBytes(handle); $0.writeInteger(offset); $0.writeInteger(length) }
    }

    static func write(id: UInt32, handle: ByteBuffer, offset: UInt64, data: ByteBuffer) -> ByteBuffer {
        make(.write, id: id) { $0.writeSSHBytes(handle); $0.writeInteger(offset); $0.writeSSHBytes(data) }
    }

    /// SETSTAT with the access and modification times only.
    static func setTimes(id: UInt32, _ path: String, modified: Date) -> ByteBuffer {
        make(.setstat, id: id) {
            $0.writeSSHString(path)
            $0.writeInteger(SFTPAttributes.timesFlag)
            let seconds = UInt32(clamping: Int64(modified.timeIntervalSince1970.rounded(.down)))
            $0.writeInteger(seconds); $0.writeInteger(seconds)
        }
    }

    static func mkdir(id: UInt32, _ path: String) -> ByteBuffer {
        make(.mkdir, id: id) { $0.writeSSHString(path); SFTPAttributes(permissions: 0o755).write(to: &$0) }
    }

    static func rename(id: UInt32, from: String, to: String) -> ByteBuffer {
        make(.rename, id: id) { $0.writeSSHString(from); $0.writeSSHString(to) }
    }

    /// OpenSSH's rename that replaces the target in one step.
    static func posixRename(id: UInt32, from: String, to: String) -> ByteBuffer {
        make(.extended, id: id) { $0.writeSSHString("posix-rename@openssh.com"); $0.writeSSHString(from); $0.writeSSHString(to) }
    }
}

/// Splits the bytes of the channel into packet bodies.
struct SFTPFramer {
    private var pending = ByteBuffer()
    /// Packets larger than this are a broken stream, not data (reads ask for 32 KB).
    static let limit = 1 << 20

    mutating func append(_ bytes: ByteBuffer) throws -> [ByteBuffer] {
        var bytes = bytes
        pending.writeBuffer(&bytes)
        var packets: [ByteBuffer] = []
        while pending.readableBytes >= 4, let length = pending.getInteger(at: pending.readerIndex, as: UInt32.self) {
            guard length <= Self.limit else { throw SFTPError.badReply }
            guard pending.readableBytes >= 4 + Int(length) else { break }
            pending.moveReaderIndex(forwardBy: 4)
            packets.append(pending.readSlice(length: Int(length))!)
        }
        pending.discardReadBytes()
        return packets
    }

    static func frame(_ body: ByteBuffer) -> ByteBuffer {
        var packet = ByteBuffer()
        packet.reserveCapacity(body.readableBytes + 4)
        packet.writeInteger(UInt32(body.readableBytes))
        var body = body
        packet.writeBuffer(&body)
        return packet
    }
}

extension ByteBuffer {
    mutating func require<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        guard let value = readInteger(as: T.self) else { throw SFTPError.badReply }
        return value
    }
    mutating func readSSHBytes() throws -> ByteBuffer {
        let length = try require(UInt32.self)
        guard let slice = readSlice(length: Int(length)) else { throw SFTPError.badReply }
        return slice
    }
    mutating func readSSHString() throws -> String {
        var bytes = try readSSHBytes()
        // Names that are not UTF-8 keep their bytes as Latin-1, so they can still be shown.
        return bytes.readString(length: bytes.readableBytes) ?? String(decoding: bytes.readableBytesView, as: UTF8.self)
    }
    mutating func writeSSHString(_ text: String) {
        writeInteger(UInt32(text.utf8.count)); writeString(text)
    }
    mutating func writeSSHBytes(_ bytes: ByteBuffer) {
        writeInteger(UInt32(bytes.readableBytes))
        var copy = bytes
        writeBuffer(&copy)
    }
}
