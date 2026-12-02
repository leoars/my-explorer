// SPDX-License-Identifier: Apache-2.0
import Crypto
import ExplorerCore
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSH

/// An SFTP server, signed in to and ready: one SSH connection with the "sftp" subsystem.
/// Every operation is a `RemoteFileSystem` one; the connection stays open until `close()`.
public final class SFTPClient: RemoteFileSystem, @unchecked Sendable {
    public struct Server: Equatable, Sendable {
        public let host: String
        public let port: Int
        public let user: String
        public init(host: String, port: Int = 22, user: String) { self.host = host; self.port = port; self.user = user }
    }
    public enum Authentication: Sendable {
        case password(String)
        case key(NIOSSHPrivateKey)
    }
    /// What the app knows of a server's key: trust it (kept or just accepted), refuse it, or it
    /// differs from the one kept, which always stops the connection.
    public enum HostKeyVerdict: Sendable, Equatable {
        case trusted
        case rejected
        case changed(expected: String)
    }
    /// Asked once per connection with the key's type and SHA256 fingerprint.
    public typealias HostKeyCheck = @Sendable (_ type: String, _ fingerprint: String) async -> HostKeyVerdict

    public let capabilities: RemoteCapabilities = .all
    /// Bytes asked per read and sent per write, and how many may be under way at once.
    static let chunk = 32 * 1024
    static let window = 16

    private let channel: Channel
    private let session: Channel
    private let handler: SFTPChannelHandler
    private let extensions: [String: String]
    private let ids = NIOLockedValueBox<UInt32>(0)

    private init(channel: Channel, session: Channel, handler: SFTPChannelHandler, extensions: [String: String]) {
        self.channel = channel; self.session = session; self.handler = handler; self.extensions = extensions
    }

    public static let defaultGroup: EventLoopGroup = MultiThreadedEventLoopGroup.singleton

    // MARK: Connecting

    public static func connect(to server: Server, authentication: Authentication, hostKey check: @escaping HostKeyCheck,
                               timeout: Duration = .seconds(20), group: EventLoopGroup = defaultGroup) async throws -> SFTPClient {
        let loop = group.next()
        let signedIn = loop.makePromise(of: Void.self)
        let failure = NIOLockedValueBox<SFTPError?>(nil)
        let auth = UserAuth(user: server.user, authentication: authentication) {
            failure.withLockedValue { $0 = $0 ?? .authenticationFailed }
            signedIn.fail(SFTPError.authenticationFailed)
        }
        // The time limit stops while the person looks at the server's key, and starts again after.
        let clock = SignInClock(loop: loop, amount: .seconds(max(1, timeout.components.seconds))) {
            signedIn.fail(SFTPError.timedOut)
        }
        let hostKey = HostKeyDelegate(check: check, clock: clock) { error in
            failure.withLockedValue { $0 = $0 ?? error }
            signedIn.fail(error)
        }
        let watch = ConnectionWatch(hostKey: hostKey) { error in
            failure.withLockedValue { $0 = $0 ?? error }
            signedIn.fail(error)
        }
        clock.start()
        let channel: Channel
        do {
            channel = try await ClientBootstrap(group: loop)
                .connectTimeout(.seconds(Int64(timeout.components.seconds)))
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        // Before the SSH handler, which does not pass on the end of the connection.
                        try channel.pipeline.syncOperations.addHandler(watch)
                        try channel.pipeline.syncOperations.addHandler(NIOSSHHandler(
                            role: .client(.init(userAuthDelegate: auth, serverAuthDelegate: hostKey)),
                            allocator: channel.allocator, inboundChildChannelInitializer: nil))
                        try channel.pipeline.syncOperations.addHandler(SignInWatch(signedIn))
                    }
                }
                .connect(host: server.host, port: server.port).get()
        } catch {
            clock.stop()
            signedIn.fail(SFTPError.unreachable)
            throw failure.withLockedValue { $0 } ?? SFTPError.unreachable
        }
        do {
            // Cancelling the connection also closes the question about the key, if one is open.
            try await withTaskCancellationHandler {
                try await signedIn.futureResult.get()
            } onCancel: {
                failure.withLockedValue { $0 = $0 ?? .cancelled }
                hostKey.cancelCheck()
                signedIn.fail(SFTPError.cancelled)
            }
            clock.stop()
        } catch {
            clock.stop()
            hostKey.cancelCheck()
            // Refused sign-in leaves the connection open on some servers: it is closed here.
            try? await channel.close().get()
            throw failure.withLockedValue { $0 } ?? (error as? SFTPError) ?? .connectionLost
        }
        do {
            let handler = SFTPChannelHandler()
            let session: Channel = try await channel.pipeline.handler(type: NIOSSHHandler.self).flatMap { ssh in
                let promise = channel.eventLoop.makePromise(of: Channel.self)
                ssh.createChannel(promise) { child, type in
                    guard type == .session else { return child.eventLoop.makeFailedFuture(SFTPError.badReply) }
                    return child.eventLoop.makeCompletedFuture { try child.pipeline.syncOperations.addHandler(handler) }
                }
                return promise.futureResult
            }.get()
            try await session.triggerUserOutboundEvent(SSHChannelRequestEvent.SubsystemRequest(subsystem: "sftp", wantReply: true)).get()
            guard case .version(let version, let extensions) = try await handler.send(SFTPRequest.initialize(), id: nil, on: session).get(),
                  version >= 3 else { throw SFTPError.badReply }
            return SFTPClient(channel: channel, session: session, handler: handler, extensions: extensions)
        } catch {
            try? await channel.close().get()
            throw (error as? SFTPError) ?? .connectionLost
        }
    }

    public func close() async {
        try? await channel.close().get()
    }

    // MARK: Requests

    private func nextID() -> UInt32 { ids.withLockedValue { $0 &+= 1; return $0 } }

    private func request(_ make: (UInt32) -> ByteBuffer) async throws -> SFTPReply {
        let id = nextID()
        return try await handler.send(make(id), id: id, on: session).get()
    }

    /// A STATUS reply: OK, or the server's error.
    private func expectOK(_ reply: SFTPReply) throws {
        guard case .status(_, let code, let message) = reply else { throw SFTPError.badReply }
        guard code == SFTPStatusCode.ok.rawValue else { throw SFTPError.status(SFTPStatusCode(rawValue: code), message: message) }
    }
    private func handle(_ reply: SFTPReply) throws -> ByteBuffer {
        if case .handle(_, let handle) = reply { return handle }
        try expectOK(reply)
        throw SFTPError.badReply
    }
    private func closeHandle(_ handle: ByteBuffer) async {
        _ = try? await request { SFTPRequest.handle(.close, id: $0, handle) }
    }

    // MARK: RemoteFileSystem

    public func home() async throws -> String {
        let reply = try await request { SFTPRequest.path(.realpath, id: $0, ".") }
        guard case .name(_, let names) = reply, let first = names.first else { try expectOK(reply); throw SFTPError.badReply }
        return first.name
    }

    public func list(_ path: String) async throws -> [RemoteItem] {
        let directory = try handle(try await request { SFTPRequest.path(.opendir, id: $0, path) })
        var items: [RemoteItem] = []
        do {
            while true {
                try Task.checkCancellation()
                let reply = try await request { SFTPRequest.handle(.readdir, id: $0, directory) }
                if case .status(_, let code, _) = reply, code == SFTPStatusCode.eof.rawValue { break }
                guard case .name(_, let names) = reply else { try expectOK(reply); throw SFTPError.badReply }
                for entry in names where entry.name != "." && entry.name != ".." {
                    items.append(try await item(entry.name, in: path, attributes: entry.attributes))
                }
            }
        } catch {
            await closeHandle(directory)
            throw error is CancellationError ? SFTPError.cancelled : error
        }
        await closeHandle(directory)
        return items
    }

    /// A link to a folder lists as a folder: its target is asked for.
    private func item(_ name: String, in folder: String, attributes: SFTPAttributes) async throws -> RemoteItem {
        var target = attributes
        if attributes.isSymbolicLink, let path = try? RemotePath.join(folder, name),
           case .attrs(_, let followed)? = try? await request({ SFTPRequest.path(.stat, id: $0, path) }) {
            target = followed
        }
        return RemoteItem(name: name, isDirectory: target.isDirectory, isSymbolicLink: attributes.isSymbolicLink,
                          size: target.isDirectory ? nil : target.size.map { Int64(clamping: $0) }, modified: target.modified,
                          permissions: target.permissions)
    }

    private func attributes(_ path: String, follow: Bool = true) async throws -> SFTPAttributes {
        let reply = try await request { SFTPRequest.path(follow ? .stat : .lstat, id: $0, path) }
        guard case .attrs(_, let attributes) = reply else { try expectOK(reply); throw SFTPError.badReply }
        return attributes
    }

    public func item(at path: String) async throws -> RemoteItem {
        let linked = try await attributes(path, follow: false)
        return try await item(RemotePath.name(path), in: RemotePath.parent(path), attributes: linked)
    }

    public func itemIfPresent(at path: String) async throws -> RemoteItem? {
        do { return try await item(at: path) }
        catch SFTPError.status(.noSuchFile, _) { return nil }
    }

    public func setModified(_ path: String, _ date: Date) async throws {
        try expectOK(try await request { SFTPRequest.setTimes(id: $0, path, modified: date) })
    }

    public func download(_ path: String, to destination: URL, progress: RemoteProgress?) async throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path) else { throw CocoaError(.fileWriteFileExists) }
        let partial = destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString.prefix(8)).part")
        guard fm.createFile(atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteNoPermission) }
        let file = try FileHandle(forWritingTo: partial)
        let remote = try handle(try await request { SFTPRequest.open(id: $0, path, flags: .read) })
        do {
            let total = Int64(clamping: try await attributes(path).size ?? 0)
            var pending: [(offset: UInt64, length: UInt32, reply: EventLoopFuture<SFTPReply>)] = []
            var next: UInt64 = 0, done: Int64 = 0, ended = false
            func ask(_ offset: UInt64, _ length: UInt32) -> EventLoopFuture<SFTPReply> {
                let id = nextID()
                return handler.send(SFTPRequest.read(id: id, handle: remote, offset: offset, length: length), id: id, on: session)
            }
            while !(ended && pending.isEmpty) {
                try Task.checkCancellation()
                while !ended, pending.count < Self.window {
                    pending.append((next, UInt32(Self.chunk), ask(next, UInt32(Self.chunk))))
                    next += UInt64(Self.chunk)
                    if total > 0, next >= UInt64(total) { ended = true }
                }
                guard !pending.isEmpty else { break }
                let first = pending.removeFirst()
                switch try await first.reply.get() {
                case .data(_, let bytes):
                    try file.seek(toOffset: first.offset)
                    try file.write(contentsOf: Data(bytes.readableBytesView))
                    done += Int64(bytes.readableBytes)
                    progress?(done, max(total, done))
                    // A short read: the rest of that piece is asked for again, first.
                    if bytes.readableBytes < Int(first.length), bytes.readableBytes > 0 {
                        let offset = first.offset + UInt64(bytes.readableBytes), length = first.length - UInt32(bytes.readableBytes)
                        pending.insert((offset, length, ask(offset, length)), at: 0)
                    }
                case .status(_, let code, let message):
                    guard code == SFTPStatusCode.eof.rawValue else { throw SFTPError.status(SFTPStatusCode(rawValue: code), message: message) }
                    // The end: whatever was asked past it ends the same way.
                    ended = true
                    for rest in pending { _ = try? await rest.reply.get() }
                    pending.removeAll()
                default: throw SFTPError.badReply
                }
            }
            try file.close()
            await closeHandle(remote)
            // Published only whole, and never over a file that appeared meanwhile.
            guard renamex_np(partial.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                throw errno == EEXIST ? CocoaError(.fileWriteFileExists) : CocoaError(.fileWriteUnknown)
            }
        } catch {
            try? file.close()
            await closeHandle(remote)
            try? fm.removeItem(at: partial)
            throw error is CancellationError ? SFTPError.cancelled : error
        }
    }

    public func upload(_ source: URL, to path: String, replacing: Bool, progress: RemoteProgress?) async throws {
        let folder = RemotePath.parent(path), name = RemotePath.name(path)
        let temporary = try RemotePath.join(folder, ".\(name).\(UUID().uuidString.prefix(8)).part")
        let file = try FileHandle(forReadingFrom: source)
        defer { try? file.close() }
        let total = Int64((try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let remote = try handle(try await request { SFTPRequest.open(id: $0, temporary, flags: [.write, .create, .exclusive], permissions: 0o644) })
        do {
            var pending: [EventLoopFuture<SFTPReply>] = []
            var offset: UInt64 = 0, done: Int64 = 0
            while true {
                try Task.checkCancellation()
                let data = try file.read(upToCount: Self.chunk) ?? Data()
                if data.isEmpty { break }
                let id = nextID()
                pending.append(handler.send(SFTPRequest.write(id: id, handle: remote, offset: offset, data: ByteBuffer(bytes: data)), id: id, on: session))
                offset += UInt64(data.count)
                if pending.count >= Self.window {
                    try expectOK(try await pending.removeFirst().get())
                    done = Int64(offset) - Int64(pending.count * Self.chunk)
                    progress?(max(0, done), total)
                }
            }
            for reply in pending { try expectOK(try await reply.get()) }
            progress?(Int64(offset), total)
            try expectOK(try await request { SFTPRequest.handle(.close, id: $0, remote) })
            try await rename(temporary, to: path, replacing: replacing)
        } catch {
            await closeHandle(remote)
            _ = try? await request { SFTPRequest.path(.remove, id: $0, temporary) }
            throw error is CancellationError ? SFTPError.cancelled : error
        }
    }

    public func makeFolder(_ path: String) async throws {
        try expectOK(try await request { SFTPRequest.mkdir(id: $0, path) })
    }

    public func rename(_ path: String, to destination: String, replacing: Bool) async throws {
        if replacing, extensions["posix-rename@openssh.com"] != nil {
            try expectOK(try await request { SFTPRequest.posixRename(id: $0, from: path, to: destination) })
            return
        }
        if replacing, (try? await attributes(destination, follow: false)) != nil {
            try await delete(destination, recursive: false)
        }
        try expectOK(try await request { SFTPRequest.rename(id: $0, from: path, to: destination) })
    }

    public func delete(_ path: String, recursive: Bool) async throws {
        let linked = try await attributes(path, follow: false)
        // A link is removed, never followed.
        guard linked.isDirectory, !linked.isSymbolicLink else {
            try expectOK(try await request { SFTPRequest.path(.remove, id: $0, path) })
            return
        }
        if recursive {
            for child in try await list(path) {
                try Task.checkCancellation()
                try await delete(try RemotePath.join(path, child.name), recursive: true)
            }
        }
        try expectOK(try await request { SFTPRequest.path(.rmdir, id: $0, path) })
    }
}

// MARK: - Channel

/// Frames the bytes of the SFTP channel and hands each reply to the request that waits for it.
final class SFTPChannelHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData
    private var framer = SFTPFramer()
    private var waiting: [UInt32: EventLoopPromise<SFTPReply>] = [:]
    private var version: EventLoopPromise<SFTPReply>?

    /// Sends a request body; `id` nil is the INIT, answered by VERSION.
    func send(_ body: ByteBuffer, id: UInt32?, on channel: Channel) -> EventLoopFuture<SFTPReply> {
        let promise = channel.eventLoop.makePromise(of: SFTPReply.self)
        channel.eventLoop.execute {
            guard channel.isActive else { promise.fail(SFTPError.connectionLost); return }
            if let id { self.waiting[id] = promise } else { self.version = promise }
            let packet = SFTPFramer.frame(body)
            channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(packet)), promise: nil)
        }
        return promise.futureResult
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard message.type == .channel, case .byteBuffer(let bytes) = message.data else { return }
        do {
            for packet in try framer.append(bytes) {
                let reply = try SFTPReply.read(packet)
                if let id = reply.id { waiting.removeValue(forKey: id)?.succeed(reply) }
                else { version?.succeed(reply); version = nil }
            }
        } catch {
            failAll(SFTPError.badReply)
            context.close(promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        failAll(SFTPError.connectionLost)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        failAll(SFTPError.connectionLost)
        context.close(promise: nil)
    }

    private func failAll(_ error: SFTPError) {
        let promises = Array(waiting.values) + (version.map { [$0] } ?? [])
        waiting.removeAll(); version = nil
        promises.forEach { $0.fail(error) }
    }
}

/// Offers the one way of signing in the connection has; with none left, reports it.
final class UserAuth: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    private let user: String
    private let authentication: SFTPClient.Authentication
    private let exhausted: () -> Void
    private var offered = false
    init(user: String, authentication: SFTPClient.Authentication, exhausted: @escaping () -> Void) {
        self.user = user; self.authentication = authentication; self.exhausted = exhausted
    }
    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        guard !offered else { exhausted(); nextChallengePromise.succeed(nil); return }
        offered = true
        switch authentication {
        case .password(let password) where availableMethods.contains(.password):
            nextChallengePromise.succeed(.init(username: user, serviceName: "", offer: .password(.init(password: password))))
        case .key(let key) where availableMethods.contains(.publicKey):
            nextChallengePromise.succeed(.init(username: user, serviceName: "", offer: .privateKey(.init(privateKey: key))))
        default:
            exhausted(); nextChallengePromise.succeed(nil)
        }
    }
}

/// Asks the app about the server's key; a refused or changed key stops the connection.
/// The question is asked in a task of its own, kept so that a connection that goes away (or is
/// cancelled) cancels it: the app closes its sheet then.
final class HostKeyDelegate: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let check: SFTPClient.HostKeyCheck
    private let clock: SignInClock
    private let refused: (SFTPError) -> Void
    private let task = NIOLockedValueBox<Task<Void, Never>?>(nil)
    init(check: @escaping SFTPClient.HostKeyCheck, clock: SignInClock, refused: @escaping (SFTPError) -> Void) {
        self.check = check; self.clock = clock; self.refused = refused
    }
    func cancelCheck() { task.withLockedValue { $0?.cancel() } }
    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let type = SFTPFingerprint.type(hostKey), fingerprint = SFTPFingerprint.of(hostKey)
        let check = self.check, refused = self.refused, clock = self.clock
        clock.stop()
        let question = Task {
            let verdict = await check(type, fingerprint)
            guard !Task.isCancelled else { validationCompletePromise.fail(SFTPError.connectionLost); return }
            clock.start()
            switch verdict {
            case .trusted: validationCompletePromise.succeed(())
            case .rejected: refused(.hostKeyRejected); validationCompletePromise.fail(SFTPError.hostKeyRejected)
            case .changed(let expected):
                let error = SFTPError.hostKeyChanged(expected: expected, found: fingerprint)
                refused(error); validationCompletePromise.fail(error)
            }
        }
        task.withLockedValue { $0 = question }
    }
}

/// The time limit of signing in, which can be stopped and started again (always from the start).
final class SignInClock: @unchecked Sendable {
    private let loop: EventLoop
    private let amount: TimeAmount
    private let expired: @Sendable () -> Void
    private var scheduled: Scheduled<Void>? // only touched on the loop
    init(loop: EventLoop, amount: TimeAmount, expired: @escaping @Sendable () -> Void) {
        self.loop = loop; self.amount = amount; self.expired = expired
    }
    func start() {
        loop.execute { self.scheduled?.cancel(); self.scheduled = self.loop.scheduleTask(in: self.amount, self.expired) }
    }
    func stop() {
        loop.execute { self.scheduled?.cancel(); self.scheduled = nil }
    }
}

/// The end of the connection while signing in, seen in front of the SSH handler (which does
/// not pass it on): it closes an open question about the key, and tells apart a server that
/// closed before its SSH greeting ("SSH-2.0-…"), which is one that dropped the connection on
/// arrival. A dropping OpenSSH writes a line of its own first ("Not allowed at this time").
final class ConnectionWatch: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let hostKey: HostKeyDelegate
    private let ended: (SFTPError) -> Void
    // Only touched on the loop.
    private var heard = false
    private var signedIn = false
    private var preamble: [UInt8] = []
    init(hostKey: HostKeyDelegate, ended: @escaping (SFTPError) -> Void) { self.hostKey = hostKey; self.ended = ended }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if !heard {
            // Lines before the greeting are allowed (RFC 4253, 4.2); the greeting starts a line.
            preamble += unwrapInboundIn(data).readableBytesView.prefix(8192 - preamble.count)
            heard = preamble.starts(with: Array("SSH-".utf8))
                || preamble.indices.contains { $0 > 0 && preamble[$0 - 1] == 0x0A && preamble[$0...].starts(with: Array("SSH-".utf8)) }
            if preamble.count >= 8192 { heard = true }
        }
        context.fireChannelRead(data)
    }
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent { signedIn = true }
        context.fireUserInboundEventTriggered(event)
    }
    func channelInactive(context: ChannelHandlerContext) {
        hostKey.cancelCheck()
        if !signedIn { ended(heard ? .connectionLost : .closedBeforeGreeting) }
        context.fireChannelInactive()
    }
    /// A server that drops on arrival resets the connection (OpenSSH does).
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if !signedIn, !heard { ended(.closedBeforeGreeting) }
        context.fireErrorCaught(error)
    }
}

/// Signed in, or the connection went away before.
/// Signed in, or an error before. Failing the promise after it succeeded does nothing: NIO
/// ignores a second completion.
final class SignInWatch: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = Any
    private let signedIn: EventLoopPromise<Void>
    init(_ signedIn: EventLoopPromise<Void>) { self.signedIn = signedIn }
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent { signedIn.succeed(()) }
        context.fireUserInboundEventTriggered(event)
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        signedIn.fail(SFTPError.connectionLost)
        context.fireErrorCaught(error)
    }
}
