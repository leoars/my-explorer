// SPDX-License-Identifier: Apache-2.0
import Foundation
import Darwin
import XCTest
@testable import ExplorerAutomation

final class AutomationLocationsTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("mx-locations-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testLocationsForGroupDirectAndSandbox() {
        let group = URL(fileURLWithPath: "/Users/someone/Library/Group Containers/TEAM.io.github.leoars.myexplorer", isDirectory: true)
        let privateFolder = URL(fileURLWithPath: "/Users/someone/Library/Application Support/MyExplorer/Automation", isDirectory: true)
        let store = AutomationLocations.resolve(groupContainer: group, sandboxed: true, privateDirectory: privateFolder)
        XCTAssertEqual(store?.socket.path, group.path + "/Automation/store.sock")
        XCTAssertEqual(store?.clients.path, group.path + "/Automation/clients")
        XCTAssertEqual(store?.state, privateFolder)
        XCTAssertEqual(store?.shared, true)
        let direct = AutomationLocations.resolve(groupContainer: group, sandboxed: false, privateDirectory: privateFolder)
        XCTAssertEqual(direct?.socket.lastPathComponent, "direct.sock")
        let adHoc = AutomationLocations.resolve(groupContainer: nil, sandboxed: false, privateDirectory: privateFolder, uid: 501)
        XCTAssertEqual(adHoc?.socket.path, "/tmp/myexplorer-501/automation.sock")
        XCTAssertEqual(adHoc?.clients.path, privateFolder.path + "/clients")
        XCTAssertEqual(adHoc?.shared, false)
        XCTAssertNil(AutomationLocations.resolve(groupContainer: nil, sandboxed: true, privateDirectory: privateFolder))
    }

    func testSocketPathOverSunPathLimitWorksRelativeToItsFolder() async throws {
        var folder = root!
        while folder.path.utf8.count < 130 { folder.appendPathComponent(String(repeating: "f", count: 20), isDirectory: true) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(folder.path, 0o700)
        let socket = folder.appendingPathComponent("direct.sock")
        XCTAssertGreaterThan(socket.path.utf8.count, UnixSocketAddress.capacity)
        let before = FileManager.default.currentDirectoryPath
        let broker = AutomationBroker(socketURL: socket, validatePeer: { _ in true }, handler: { request in
            AutomationResponse(ok: true, result: .string(request.method))
        })
        try broker.start()
        defer { broker.stop() }
        XCTAssertEqual(FileManager.default.currentDirectoryPath, before)
        var info = stat()
        XCTAssertEqual(lstat(socket.path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFSOCK)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        XCTAssertEqual(UnixSocketAddress.with(path: socket.path) { Darwin.connect(fd, $0, $1) }, 0)
        XCTAssertEqual(FileManager.default.currentDirectoryPath, before)
        var message = try AutomationWire.encode(AutomationRequest(method: "capabilities", arguments: .object([:]), clientID: "c", token: "t"))
        message.append(10)
        _ = message.withUnsafeBytes { write(fd, $0.baseAddress, message.count) }
        var buffer = [UInt8](repeating: 0, count: 4096), response = Data()
        while !response.contains(10) {
            let count = read(fd, &buffer, buffer.count)
            guard count > 0 else { break }
            response.append(contentsOf: buffer.prefix(count))
        }
        let decoded = try AutomationWire.decodeResponse(Data(response.prefix { $0 != 10 }))
        XCTAssertEqual(decoded.result, .string("capabilities"))

        // A second broker on the same live path is refused, also through the relative address.
        XCTAssertThrowsError(try AutomationBroker(socketURL: socket, validatePeer: { _ in true }, handler: { _ in AutomationResponse(ok: true) }).start())
        XCTAssertEqual(FileManager.default.currentDirectoryPath, before)
    }

    func testLastNameOverTheLimitIsRefused() {
        let path = "/tmp/" + String(repeating: "n", count: 120)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        XCTAssertEqual(UnixSocketAddress.with(path: path) { Darwin.connect(fd, $0, $1) }, -1)
        XCTAssertEqual(errno, ENAMETOOLONG)
    }

    func testMigrationRewritesOnlyTheSocket() throws {
        let config = root.appendingPathComponent("client.json")
        let original: [String: Any] = ["socketPath": "/tmp/myexplorer-501/automation.sock", "clientID": "ID-1", "tokenFile": "/x/access.token"]
        try JSONSerialization.data(withJSONObject: original).write(to: config)
        chmod(config.path, 0o600)
        XCTAssertTrue(try AutomationLocations.migrateClient(config: config, socketPath: "/g/Automation/direct.sock", clientID: "ID-1"))
        let migrated = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: String])
        XCTAssertEqual(migrated, ["socketPath": "/g/Automation/direct.sock", "clientID": "ID-1", "tokenFile": "/x/access.token"])
        var info = stat()
        XCTAssertEqual(lstat(config.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        XCTAssertFalse(try AutomationLocations.migrateClient(config: config, socketPath: "/g/Automation/direct.sock", clientID: "ID-1"))
        XCTAssertThrowsError(try AutomationLocations.migrateClient(config: config, socketPath: "/other", clientID: "ID-2"))
        XCTAssertFalse(try AutomationLocations.migrateClient(config: root.appendingPathComponent("missing.json"), socketPath: "/s", clientID: "ID-1"))
        let link = root.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: config)
        XCTAssertThrowsError(try AutomationLocations.migrateClient(config: link, socketPath: "/other", clientID: "ID-1"))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: String])?["socketPath"], "/g/Automation/direct.sock")
    }
}
