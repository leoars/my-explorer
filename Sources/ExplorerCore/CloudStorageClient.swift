// SPDX-License-Identifier: Apache-2.0
import Foundation
import Darwin
import CryptoKit

public struct CloudStorageClient: Sendable {
    public let connection: CloudConnection
    private let backend: any CloudProviderBackend
    private let transport: any CloudTransport
    /// One-request uploads only in this version; multipart/resumable uploads are a later stage.
    public static let maximumUploadBytes: Int64 = 5_000_000_000

    public init(connection: CloudConnection, credentials: CloudCredentials,
                transport: any CloudTransport = URLSessionCloudTransport()) throws {
        self.connection = connection; self.transport = transport
        switch connection.provider {
        case .s3: backend = try S3CloudBackend(connection: connection, credentials: credentials)
        case .azure: backend = try AzureCloudBackend(connection: connection, credentials: credentials)
        case .gcs: backend = try GCSCloudBackend(connection: connection, credentials: credentials)
        // SFTP is a RemoteFileSystem of its own (ExplorerSFTP), not an object store.
        case .sftp: throw CloudFailure(.invalidConfiguration)
        }
    }

    public func list(prefix: String = "", continuationToken: String? = nil, pageSize: Int = 1000) async throws -> CloudPage {
        try Self.checkCancellation()
        try Self.validateKey(prefix, allowEmpty: true)
        guard (1...1000).contains(pageSize) else { throw CloudFailure(.invalidConfiguration) }
        let request = try backend.listRequest(prefix: prefix, continuationToken: continuationToken, pageSize: pageSize)
        try Self.validate(request)
        let response = try await requestResult { try await transport.send(request) }
        try Self.checkStatus(response, provider: connection.provider)
        let page = try backend.parseList(response)
        guard page.nextToken == nil || page.nextToken != continuationToken else { throw CloudFailure(.malformedResponse) }
        return page
    }

    /// Creates the zero-byte marker used by the S3 console to represent an empty folder.
    /// A general-purpose bucket has separate keys for a file and its namesake prefix.
    /// Check both in the parent listing, then conditionally write only the marker.
    public func createS3Folder(prefix: String, name: String) async throws -> String {
        guard connection.provider == .s3 else { throw CloudFailure(.invalidConfiguration) }
        guard FileMutationService.validName(name), !name.utf8.contains(0x2F), !name.utf8.contains(0x5C),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CloudFailure(.invalidKey) }
        if !prefix.isEmpty {
            guard prefix.utf8.first != 0x2F, prefix.utf8.last == 0x2F, !prefix.contains(":"), !prefix.contains("\\") else { throw CloudFailure(.invalidKey) }
            let parts = prefix.utf8.dropLast().split(separator: 0x2F, omittingEmptySubsequences: false)
            guard parts.allSatisfy({ !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8) })
                else { throw CloudFailure(.invalidKey) }
        }
        let fileKey = prefix + name
        let marker = fileKey + "/"
        try Self.validateKey(marker)
        var token: String?
        var seenTokens = Set<String>()
        repeat {
            let page = try await list(prefix: prefix, continuationToken: token)
            if page.objects.contains(where: { $0.key.utf8.elementsEqual(fileKey.utf8) || $0.key.utf8.elementsEqual(marker.utf8) }) {
                throw CloudFailure(.conflict)
            }
            token = page.nextToken
            if let token, !seenTokens.insert(token).inserted { throw CloudFailure(.malformedResponse) }
        } while token != nil

        let integrity = CloudUploadIntegrity(size: 0, sha256Hex: S3SignatureV4.emptyPayloadHash,
                                            sha256Base64: Data(SHA256.hash(data: Data())).base64EncodedString())
        let request = try backend.uploadRequest(key: marker, condition: .absent, integrity: integrity)
        try Self.validate(request)
        let response = try await requestResult(checkCancellationAfterResponse: false) { try await transport.send(request) }
        if response.statusCode == 412 { throw CloudFailure(.conflict) }
        try Self.checkStatus(response, provider: .s3)
        _ = try backend.parseUpload(response, key: marker, size: 0)
        return marker
    }

    public func stat(key: String) async throws -> CloudObject? {
        try Self.checkCancellation()
        try Self.validateKey(key)
        let request = try backend.statRequest(key: key)
        try Self.validate(request)
        let response = try await requestResult { try await transport.send(request) }
        if response.statusCode == 404 { return nil }
        try Self.checkStatus(response, provider: connection.provider)
        return try backend.parseStat(response, key: key)
    }

    /// Deletes only the current object with an observed version. Never targets recovery snapshots or historical versions.
    /// Transport errors after dispatch are indeterminate; callers must not automatically retry them.
    public func delete(key: String, matchingVersion: String) async throws -> CloudDeletionOutcome {
        try Self.checkCancellation()
        try Self.validateKey(key)
        let request = try backend.deleteRequest(key: key, matchingVersion: matchingVersion)
        try Self.validate(request)
        try Self.checkCancellation()
        let response: CloudResponse
        do { response = try await transport.send(request) }
        catch { return .indeterminate }
        // A confirmed response remains authoritative even when cancellation arrived after dispatch.
        switch response.statusCode {
        case 202, 204: return .acknowledged
        case 404: return .absent
        case 412: return .changed
        case 500...599: return .indeterminate
        default:
            try Self.checkStatus(response, provider: connection.provider)
            return .indeterminate
        }
    }

    public func upload(fileURL: URL, key: String, condition: CloudWriteCondition = .absent,
                       s3Metadata: S3ObjectMetadata? = nil, progress: CloudProgressHandler? = nil) async throws -> CloudObject {
        try Self.checkCancellation()
        try Self.validateKey(key)
        if case .matches(let version) = condition, version.isEmpty || version.contains("\r") || version.contains("\n") {
            throw CloudFailure(.invalidConfiguration)
        }
        let worker = Task.detached(priority: .userInitiated) {
            try CloudUploadSnapshot.make(source: fileURL, maximumBytes: Self.maximumUploadBytes)
        }
        let snapshot = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        defer { snapshot.remove() }
        try Self.checkCancellation()
        let size = snapshot.integrity.size
        var request: URLRequest
        if let s3Metadata {
            guard let s3 = backend as? S3CloudBackend else { throw CloudFailure(.invalidConfiguration) }
            request = try s3.uploadRequest(key: key, condition: condition, integrity: snapshot.integrity, metadata: s3Metadata)
        } else {
            request = try backend.uploadRequest(key: key, condition: condition, integrity: snapshot.integrity)
        }
        request.setValue(String(size), forHTTPHeaderField: "Content-Length")
        try Self.validate(request)
        progress?(CloudTransferProgress(completedBytes: 0, totalBytes: size))
        // A server-confirmed PUT is authoritative even if cancellation arrived after dispatch.
        // Return its original receipt so callers can account for a publication without a later HEAD.
        let response = try await requestResult(checkCancellationAfterResponse: false) {
            try await transport.upload(request, fileURL: snapshot.payload, progress: progress)
        }
        try Self.checkStatus(response, provider: connection.provider)
        let object = try backend.parseUpload(response, key: key, size: size)
        progress?(CloudTransferProgress(completedBytes: size, totalBytes: size))
        return object
    }

    public func download(key: String, to destination: URL, matchingVersion: String? = nil, progress: CloudProgressHandler? = nil) async throws -> URL {
        _ = try await downloadPayload(key: key, to: destination, matchingVersion: matchingVersion,
                                      preserveS3Metadata: false, progress: progress)
        return destination
    }

    public func downloadS3Backup(key: String, to destination: URL, matchingVersion: String) async throws -> S3ObjectMetadata {
        guard connection.provider == .s3 else { throw CloudFailure(.invalidConfiguration) }
        guard let metadata = try await downloadPayload(key: key, to: destination, matchingVersion: matchingVersion,
                                                       preserveS3Metadata: true, progress: nil) else {
            throw CloudFailure(.malformedResponse)
        }
        return metadata
    }

    private func downloadPayload(key: String, to destination: URL, matchingVersion: String?, preserveS3Metadata: Bool,
                                 progress: CloudProgressHandler?) async throws -> S3ObjectMetadata? {
        try Self.checkCancellation()
        try Self.validateKey(key)
        var request = try backend.downloadRequest(key: key, matchingVersion: matchingVersion)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        try Self.validate(request)
        let staging = try await Task.detached(priority: .userInitiated) { try Self.prepareDownload(destination) }.value
        defer { try? FileManager.default.removeItem(at: staging) }
        let payload = staging.appendingPathComponent("payload")
        progress?(CloudTransferProgress(completedBytes: 0, totalBytes: nil))
        let response = try await requestResult { try await transport.download(request, to: payload, progress: progress) }
        try Self.checkStatus(response, provider: connection.provider)
        guard response.statusCode == 200 else { throw CloudFailure(.malformedResponse, detail: "Unexpected partial download") }
        // URLSession may transparently decode Content-Encoding. Refuse instead of silently changing object bytes.
        if let encoding = response.header("Content-Encoding"), !encoding.isEmpty, encoding.lowercased() != "identity" {
            throw CloudFailure(.malformedResponse, detail: "Encoded object responses are not supported")
        }
        if let matchingVersion {
            let actual = response.header(connection.provider == .gcs ? "x-goog-generation" : "ETag")
            guard actual == matchingVersion else { throw CloudFailure(.preconditionFailed, detail: "Downloaded object changed") }
        }
        let metadata = preserveS3Metadata ? try S3ObjectMetadata(response: response) : nil
        let verifyWorker = Task.detached(priority: .userInitiated) {
            try CloudUploadSnapshot.verifyDownload(payload, response: response, provider: connection.provider)
        }
        let size = try await withTaskCancellationHandler { try await verifyWorker.value } onCancel: { verifyWorker.cancel() }
        try Self.checkCancellation()
        guard renamex_np(payload.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw CloudFailure(errno == EEXIST || errno == ENOTEMPTY ? .localConflict : .io)
        }
        progress?(CloudTransferProgress(completedBytes: size, totalBytes: size))
        return metadata
    }

    private func requestResult(checkCancellationAfterResponse: Bool = true,
                               _ operation: () async throws -> CloudResponse) async throws -> CloudResponse {
        try Self.checkCancellation()
        do {
            let result = try await operation()
            if checkCancellationAfterResponse { try Self.checkCancellation() }
            return result
        } catch let failure as CloudFailure { throw failure }
        catch is CancellationError { throw CloudFailure(.cancelled) }
        catch {
            let code = (error as NSError).code
            throw CloudFailure(Task.isCancelled || code == NSURLErrorCancelled ? .cancelled : .io,
                               detail: "Transport failed")
        }
    }

    private static func validateKey(_ key: String, allowEmpty: Bool = false) throws {
        guard (allowEmpty || !key.isEmpty), !key.utf8.contains(0), key.utf8.count <= 1024 else { throw CloudFailure(.invalidKey) }
    }
    private static func validate(_ request: URLRequest) throws {
        guard CloudRedirectPolicy.secure(request.url) else { throw CloudFailure(.insecureTransport) }
    }
    private static func checkCancellation() throws {
        if Task.isCancelled { throw CloudFailure(.cancelled) }
    }
    static func checkStatus(_ response: CloudResponse, provider: CloudProvider) throws {
        if provider == .s3, let reason = S3ErrorResponse.reason(for: response) {
            throw CloudFailure(reason)
        }
        switch response.statusCode {
        case 200..<300: return
        case 401: throw CloudFailure(.authenticationRequired)
        case 403: throw CloudFailure(.permissionDenied)
        case 404: throw CloudFailure(.notFound)
        case 409: throw CloudFailure(.conflict)
        case 412: throw CloudFailure(.preconditionFailed)
        case 429: throw CloudFailure(.rateLimited)
        case 500...599: throw CloudFailure(.serviceUnavailable)
        case 300...399: throw CloudFailure(.insecureTransport)
        default: throw CloudFailure(.io, detail: "HTTP \(response.statusCode)")
        }
    }
    private static func prepareDownload(_ destination: URL) throws -> URL {
        try CloudUploadSnapshot.validateLocalURL(destination)
        guard destination.path != "/" else { throw CloudFailure(.io) }
        var info = Darwin.stat()
        if lstat(destination.path, &info) == 0 { throw CloudFailure(.localConflict) }
        guard errno == ENOENT else { throw CloudFailure(.io) }
        let parent = destination.deletingLastPathComponent()
        guard fstatat(AT_FDCWD, parent.path, &info, 0) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw CloudFailure(.io) }
        let directory = parent.appendingPathComponent(".my-explorer-cloud-\(UUID().uuidString)")
        guard mkdir(directory.path, 0o700) == 0 else { throw CloudFailure(.io) }
        return directory
    }
}

/// A bounded-memory, private copy. The original path is never handed to URLSession.
internal struct CloudUploadSnapshot: Sendable {
    let directory: URL
    let payload: URL
    let integrity: CloudUploadIntegrity
    func remove() { try? FileManager.default.removeItem(at: directory) }

    static func validateLocalURL(_ url: URL) throws {
        guard url.isFileURL,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.host == nil || components.host == "" || components.host == "localhost",
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              let decodedPath = components.percentEncodedPath.removingPercentEncoding,
              !decodedPath.utf8.contains(0) else { throw CloudFailure(.io) }
    }

    static func make(source: URL, maximumBytes: Int64,
                     stagingParent: URL = FileManager.default.temporaryDirectory,
                     afterChunk: (@Sendable (Int64) throws -> Void)? = nil) throws -> Self {
        try checkCancellation()
        try validateLocalURL(source)
        try LocalTransferRecovery.assertExportable(source)
        var original = Darwin.stat()
        guard lstat(source.path, &original) == 0, original.st_mode & S_IFMT == S_IFREG,
              original.st_size >= 0 else { throw CloudFailure(.io, detail: "Upload source must be a readable regular file") }
        guard original.st_size <= maximumBytes else { throw CloudFailure(.limitExceeded) }
        let input = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard input >= 0 else { throw CloudFailure(.io) }
        defer { close(input) }
        var opened = Darwin.stat()
        guard fstat(input, &opened) == 0, unchanged(original, opened) else { throw CloudFailure(.localConflict) }
        let directory = stagingParent.appendingPathComponent(".my-explorer-upload-\(UUID().uuidString)")
        guard mkdir(directory.path, 0o700) == 0 else { throw CloudFailure(.io) }
        let payload = directory.appendingPathComponent("payload")
        var succeeded = false
        defer { if !succeeded { try? FileManager.default.removeItem(at: directory) } }
        let output = open(payload.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw CloudFailure(.io) }
        defer { close(output) }
        var hash = SHA256(), count: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        while true {
            try checkCancellation()
            let amount = read(input, &buffer, buffer.count)
            if amount < 0 { if errno == EINTR { continue }; throw CloudFailure(.io) }
            if amount == 0 { break }
            count += Int64(amount)
            guard count <= original.st_size, count <= maximumBytes else { throw CloudFailure(.localConflict) }
            try buffer.withUnsafeBytes { bytes in
                var offset = 0
                while offset < amount {
                    try checkCancellation()
                    let written = write(output, bytes.baseAddress!.advanced(by: offset), amount - offset)
                    if written < 0 && errno == EINTR { continue }
                    guard written > 0 else { throw CloudFailure(.io) }
                    offset += written
                }
                hash.update(bufferPointer: UnsafeRawBufferPointer(start: bytes.baseAddress, count: amount))
            }
            try afterChunk?(count)
        }
        var finalFD = Darwin.stat(), finalPath = Darwin.stat()
        guard count == original.st_size, fstat(input, &finalFD) == 0, lstat(source.path, &finalPath) == 0,
              unchanged(original, finalFD), unchanged(original, finalPath) else { throw CloudFailure(.localConflict) }
        try LocalTransferRecovery.assertExportable(source)
        try checkCancellation()
        guard fsync(output) == 0 else { throw CloudFailure(.io) }
        let digest = Data(hash.finalize())
        succeeded = true
        return Self(directory: directory, payload: payload,
                    integrity: CloudUploadIntegrity(size: count, sha256Hex: digest.map { String(format: "%02x", $0) }.joined(),
                                                    sha256Base64: digest.base64EncodedString()))
    }

    static func verifyDownload(_ payload: URL, response: CloudResponse, provider: CloudProvider) throws -> Int64 {
        try checkCancellation()
        let descriptor = open(payload.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw CloudFailure(.io) }
        defer { close(descriptor) }
        var info = Darwin.stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { throw CloudFailure(.io) }
        if let length = response.header("Content-Length") {
            guard let expected = Int64(length), expected == info.st_size else { throw CloudFailure(.malformedResponse, detail: "Incomplete download") }
        }
        // Composite multipart SHA256 values are not hashes of the complete object bytes.
        if provider == .s3, let expected = response.header("x-amz-checksum-sha256"),
           response.header("x-amz-checksum-type") != "COMPOSITE" {
            guard Data(base64Encoded: expected)?.count == 32 else { throw CloudFailure(.malformedResponse) }
            var hash = SHA256(), buffer = [UInt8](repeating: 0, count: 1024 * 1024)
            while true {
                try checkCancellation()
                let count = read(descriptor, &buffer, buffer.count)
                if count < 0 { if errno == EINTR { continue }; throw CloudFailure(.io) }
                if count == 0 { break }
                buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(start: $0.baseAddress, count: count)) }
            }
            guard Data(hash.finalize()).base64EncodedString() == expected else {
                throw CloudFailure(.malformedResponse, detail: "Download checksum mismatch")
            }
        }
        var finalFD = Darwin.stat(), finalPath = Darwin.stat()
        guard fstat(descriptor, &finalFD) == 0, lstat(payload.path, &finalPath) == 0,
              unchanged(info, finalFD), unchanged(info, finalPath) else { throw CloudFailure(.localConflict) }
        return info.st_size
    }

    private static func unchanged(_ first: Darwin.stat, _ second: Darwin.stat) -> Bool {
        first.st_dev == second.st_dev && first.st_ino == second.st_ino && first.st_mode == second.st_mode &&
        first.st_size == second.st_size && first.st_mtimespec.tv_sec == second.st_mtimespec.tv_sec &&
        first.st_mtimespec.tv_nsec == second.st_mtimespec.tv_nsec && first.st_ctimespec.tv_sec == second.st_ctimespec.tv_sec &&
        first.st_ctimespec.tv_nsec == second.st_ctimespec.tv_nsec
    }
    private static func checkCancellation() throws { if Task.isCancelled { throw CloudFailure(.cancelled) } }
}

public struct S3MoveFailure: Error, Sendable {
    public enum Reason: Sendable { case copyUnconfirmed, sourceRetained, deleteUnconfirmed }
    public let reason: Reason
    public let sourceKey: String
    public let destinationKey: String
}

extension CloudStorageClient {
    public static func s3MoveDestination(key: String, into prefix: String) throws -> String {
        try Self.validateKey(key)
        guard prefix.isEmpty || prefix.utf8.last == 47 else { throw CloudFailure(.invalidKey) }
        let parts = key.utf8.split(separator: 47, omittingEmptySubsequences: false)
        let folders = prefix.utf8.dropLast().split(separator: 47, omittingEmptySubsequences: false)
        func validComponent(_ bytes: Substring.UTF8View) -> Bool {
            !bytes.isEmpty && !bytes.elementsEqual(".".utf8) && !bytes.elementsEqual("..".utf8)
        }
        guard parts.allSatisfy(validComponent), prefix.isEmpty || folders.allSatisfy(validComponent),
              let name = parts.last else { throw CloudFailure(.invalidKey) }
        let destination = prefix + String(decoding: name, as: UTF8.self)
        try Self.validateKey(destination)
        guard !key.utf8.elementsEqual(destination.utf8) else { throw CloudFailure(.conflict) }
        return destination
    }

    /// Moves one current object within the bucket. Neither step is retried after an ambiguous response.
    public func moveS3File(key: String, into prefix: String) async throws -> CloudObject {
        guard let s3 = backend as? S3CloudBackend else { throw CloudFailure(.invalidConfiguration) }
        let destination = try Self.s3MoveDestination(key: key, into: prefix)
        guard let source = try await stat(key: key) else { throw CloudFailure(.notFound) }
        guard let version = source.version, let size = source.size else { throw CloudFailure(.malformedResponse) }
        guard size <= Self.maximumUploadBytes else { throw CloudFailure(.limitExceeded) }
        // At the key length limit a namesake prefix cannot exist.
        if destination.utf8.count < 1024 {
            let page = try await list(prefix: destination + "/", pageSize: 1)
            guard page.objects.isEmpty && page.nextToken == nil else { throw CloudFailure(.conflict) }
        }

        func partial(_ reason: S3MoveFailure.Reason) -> S3MoveFailure {
            S3MoveFailure(reason: reason, sourceKey: key, destinationKey: destination)
        }
        let request = try s3.copyRequest(source: key, matchingVersion: version, destination: destination)
        try Self.validate(request)
        try Self.checkCancellation()
        let response: CloudResponse
        do { response = try await transport.send(request) }
        catch { throw partial(.copyUnconfirmed) }
        if (400..<500).contains(response.statusCode) { try Self.checkStatus(response, provider: .s3) }
        let copy: CloudObject
        do {
            let copiedVersion = try s3.copiedETag(response)
            guard let observed = try await stat(key: destination),
                  observed.version == copiedVersion, observed.size == size else { throw partial(.copyUnconfirmed) }
            copy = observed
        } catch { throw partial(.copyUnconfirmed) }
        let deletion: CloudDeletionOutcome
        do { deletion = try await delete(key: key, matchingVersion: version) }
        catch { throw partial(.sourceRetained) }
        switch deletion {
        case .acknowledged, .absent: return copy
        case .changed: throw partial(.sourceRetained)
        case .indeterminate: throw partial(.deleteUnconfirmed)
        }
    }
}
