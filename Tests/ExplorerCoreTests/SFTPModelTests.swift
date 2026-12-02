// SPDX-License-Identifier: Apache-2.0
import XCTest
@testable import ExplorerCore

final class SFTPModelTests: XCTestCase {
    func testConnectionsSavedBeforeSFTPStillRead() throws {
        let old = #"[{"id":"0C3A3B4E-1B2C-4D5E-8F90-A1B2C3D4E5F6","name":"Fotos","provider":"s3","bucket":"fotos","region":"sa-east-1"}]"#
        let connections = try JSONDecoder().decode([CloudConnection].self, from: Data(old.utf8))
        XCTAssertEqual(connections.first?.bucket, "fotos")
        XCTAssertNil(connections.first?.host)
        let sftp = CloudConnection(name: "Servidor", provider: .sftp, bucket: "", host: "exemplo.local", port: 2222,
                                   username: "ana", startPath: "/srv/dados")
        let again = try JSONDecoder().decode(CloudConnection.self, from: JSONEncoder().encode(sftp))
        XCTAssertEqual(again, sftp)
        XCTAssertEqual(CloudConnection(name: "x", provider: .sftp, bucket: "", host: "h").sftpPort, 22)
        // The password or key is never part of a connection.
        let text = String(decoding: try JSONEncoder().encode(sftp), as: UTF8.self)
        XCTAssertFalse(text.contains("password") || text.contains("privateKey"))
    }

    func testObjectStoreClientRefusesSFTP() {
        XCTAssertThrowsError(try CloudStorageClient(connection: CloudConnection(name: "x", provider: .sftp, bucket: "", host: "h"),
                                                    credentials: CloudCredentials(password: "p")))
    }

    func testKeysAndPaths() throws {
        XCTAssertEqual(try SFTPPaths.absolute(key: "", root: "/home/ana"), "/home/ana")
        XCTAssertEqual(try SFTPPaths.absolute(key: "Fotos de 2026/Julho/", root: "/home/ana"), "/home/ana/Fotos de 2026/Julho")
        XCTAssertEqual(try SFTPPaths.absolute(key: "ação/日本.txt", root: "/"), "/ação/日本.txt")
        XCTAssertEqual(try SFTPPaths.absolute(key: "a/", root: ""), "/a")
        XCTAssertThrowsError(try SFTPPaths.absolute(key: "a/../b", root: "/home"))
        XCTAssertEqual(SFTPPaths.key(absolute: "/home/ana/Fotos de 2026/Julho", root: "/home/ana", isDirectory: true), "Fotos de 2026/Julho/")
        XCTAssertEqual(SFTPPaths.key(absolute: "/home/ana/a.txt", root: "/home/ana/", isDirectory: false), "a.txt")
        XCTAssertEqual(SFTPPaths.key(absolute: "/home/ana", root: "/home/ana", isDirectory: true), "")
        XCTAssertEqual(SFTPPaths.key(absolute: "/x", root: "/", isDirectory: true), "x/")
        XCTAssertNil(SFTPPaths.key(absolute: "/home/anabela/x", root: "/home/ana", isDirectory: false))
        // Round trip through the app's location.
        let id = UUID(), key = "Fotos de 2026/ação/"
        let location = RemoteLocation.parse(RemoteLocation.url(connectionID: id, key: key))
        XCTAssertEqual(location?.key, key)
        XCTAssertEqual(SFTPPaths.key(absolute: try SFTPPaths.absolute(key: key, root: "/srv"), root: "/srv", isDirectory: true), key)
    }

    func testKnownHosts() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("known-\(UUID())/SFTPKnownHosts.json")
        addTeardownBlock { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let hosts = SFTPKnownHosts(file: file)
        XCTAssertEqual(hosts.check(host: "Servidor.Local", port: 22, type: "ssh-ed25519", fingerprint: "SHA256:a"), .unknown)
        try hosts.trust(host: "Servidor.Local", port: 22, type: "ssh-ed25519", fingerprint: "SHA256:a")
        XCTAssertEqual(hosts.check(host: "servidor.local", port: 22, type: "ssh-ed25519", fingerprint: "SHA256:a"), .trusted)
        XCTAssertEqual(hosts.check(host: "servidor.local", port: 22, type: "ssh-ed25519", fingerprint: "SHA256:b"), .changed(expected: "SHA256:a"))
        XCTAssertEqual(hosts.check(host: "servidor.local", port: 22, type: "ecdsa-sha2-nistp256", fingerprint: "SHA256:a"), .changed(expected: "SHA256:a"))
        XCTAssertEqual(hosts.check(host: "servidor.local", port: 2222, type: "ssh-ed25519", fingerprint: "SHA256:a"), .unknown)
        // Kept on disk, for another instance.
        XCTAssertEqual(SFTPKnownHosts(file: file).check(host: "servidor.local", port: 22, type: "ssh-ed25519", fingerprint: "SHA256:a"), .trusted)
        XCTAssertEqual(SFTPKnownHosts.name(host: "::1", port: 22), "[::1]:22")
        try hosts.forget(host: "servidor.local", port: 22)
        XCTAssertEqual(SFTPKnownHosts(file: file).check(host: "servidor.local", port: 22, type: "ssh-ed25519", fingerprint: "SHA256:a"), .unknown)
        try hosts.forget(host: "nunca.visto", port: 22)
        try hosts.removeAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try hosts.removeAll()
    }

    func testSFTPAddresses() {
        XCTAssertEqual(ServerAddress.check("sftp://ana@Exemplo.Local:2222/srv/meus%20dados/"),
                       .sftp(SFTPAddress(host: "exemplo.local", port: 2222, username: "ana", path: "/srv/meus dados")))
        XCTAssertEqual(ServerAddress.check("ssh://exemplo.local"), .sftp(SFTPAddress(host: "exemplo.local", port: 22, username: nil, path: "")))
        XCTAssertEqual(ServerAddress.check("sftp://ana:segredo@exemplo.local"), .invalid)
        XCTAssertEqual(ServerAddress.check("sftp://exemplo.local/a/../b"), .invalid)
        XCTAssertEqual(ServerAddress.check("sftp://exemplo.local:0"), .invalid)
        XCTAssertEqual(ServerAddress.check("sftp://exemplo.local?x=1"), .invalid)
    }

    func testPermissionText() {
        XCTAssertEqual(RemoteItem(name: "a", isDirectory: true, permissions: 0o040755).permissionText, "rwxr-xr-x")
        XCTAssertEqual(RemoteItem(name: "a", isDirectory: false, permissions: 0o100640).permissionText, "rw-r-----")
        XCTAssertNil(RemoteItem(name: "a", isDirectory: false).permissionText)
    }
}
