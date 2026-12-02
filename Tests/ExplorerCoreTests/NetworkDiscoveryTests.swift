// SPDX-License-Identifier: Apache-2.0
import ExplorerCore
import XCTest

final class NetworkDiscoveryTests: XCTestCase {
    typealias A = NetworkDiscovery.Announcement

    func testOneServerPerNameWithServicesInPreferenceOrder() {
        var discovery = NetworkDiscovery()
        discovery.add(A(name: "NAS", service: .ftp, host: "nas.local.", port: 21))
        discovery.add(A(name: "NAS", service: .smb, host: "nas.local.", port: 445, model: "Xserve"))
        discovery.add(A(name: "NAS", service: .webdav, host: "nas.local.", port: 8080, path: "dav/share"))
        discovery.add(A(name: "Estúdio", service: .nfs, host: "studio.local", port: 2049))
        discovery.add(A(name: "aparelho", service: .webdavSecure, host: "fe80::1", port: 5006))
        let servers = discovery.servers
        XCTAssertEqual(servers.map(\.name), ["aparelho", "Estúdio", "NAS"])
        let nas = servers[2]
        XCTAssertEqual(nas.services, [.smb, .webdav, .ftp])
        XCTAssertEqual(nas.model, "Xserve")
        XCTAssertEqual(nas.addresses.map(\.url.absoluteString), ["smb://nas.local", "http://nas.local:8080/dav/share", "ftp://nas.local"])
        XCTAssertEqual(nas.preferred?.absoluteString, "smb://nas.local")
        XCTAssertEqual(servers[1].preferred?.absoluteString, "nfs://studio.local")
        XCTAssertEqual(servers[0].preferred?.absoluteString, "https://[fe80::1]:5006")
    }

    func testServersGoAwayAndBrowsersReplaceWhatTheySaw() {
        var discovery = NetworkDiscovery()
        discovery.add(A(name: "NAS", service: .smb, host: "nas.local", port: 445))
        discovery.add(A(name: "NAS", service: .ftp, host: "nas.local", port: 21))
        discovery.remove(name: "NAS", service: .smb)
        XCTAssertEqual(discovery.servers.first?.services, [.ftp])
        discovery.replace(.smb, with: [A(name: "Mac", service: .smb, host: "mac.local"), A(name: "Ignored", service: .ftp, host: "x")])
        XCTAssertEqual(discovery.servers.map(\.name), ["Mac", "NAS"])
        discovery.replace(.ftp, with: [])
        discovery.replace(.smb, with: [])
        XCTAssertTrue(discovery.servers.isEmpty)
    }

    func testAnUnusableHostGivesNoAddress() {
        var discovery = NetworkDiscovery()
        discovery.add(A(name: "Quebrado", service: .smb, host: "ho st"))
        XCTAssertEqual(discovery.servers.first?.addresses.count, 0)
        XCTAssertNil(discovery.servers.first?.preferred)
    }
}
