// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
import ExplorerCore

struct SMBAddressTests {
    @Test func recentAddressesContainOnlyServerAndShare() {
        #expect(SMBAddress.parse("SMB://SERVER/Team%20Files/")?.absoluteString == "smb://server/Team%20Files")
        #expect(SMBAddress.parse("smb://example.net:445")?.host == "example.net")
        for input in ["smb://me:password@host/share", "smb://me@host", "smb://host/share?token=abc",
                      "smb://host/share#token", "smb://host/../", "smb://host/sh%2Fare",
                      "file:///Volumes/test", "smb:///nohost", "smb://host/share/subdirectory"] {
            #expect(SMBAddress.parse(input) == nil)
        }
    }
    @Test func systemVolumeIsNotEjectable() throws {
        #expect(try VolumeMount.identify(at: URL(fileURLWithPath: "/")).removal == nil)
    }
}

struct ServerAddressTests {
    @Test func eachProtocolTheSystemMounts() {
        let cases: [(String, String, ServerAddress.Kind)] = [
            ("SMB://NAS/Fotos/", "smb://nas/Fotos", .smb),
            ("cifs://nas", "smb://nas", .smb),
            ("nfs://Server.local/exports/data/", "nfs://server.local/exports/data", .nfs),
            ("http://127.0.0.1:8088/dav/pasta", "http://127.0.0.1:8088/dav/pasta", .webdav),
            ("HTTPS://Cloud.Example.com/remote.php/dav/files/x", "https://cloud.example.com/remote.php/dav/files/x", .webdavSecure),
            ("ftp://ftp.example.org/pub/", "ftp://ftp.example.org/pub", .ftp),
            ("ftp://[::1]:2121", "ftp://[::1]:2121", .ftp)
        ]
        for (input, expected, kind) in cases {
            let address = ServerAddress.parse(input)
            #expect(address?.url.absoluteString == expected, "\(input)")
            #expect(address?.kind == kind, "\(input)")
        }
        // An empty piece of the path is dropped.
        #expect(ServerAddress.parse("https://host/a//b/")?.url.absoluteString == "https://host/a/b")
        #expect(ServerAddress.Kind.ftp.isReadOnlyUnencrypted)
        #expect(!ServerAddress.Kind.webdavSecure.isReadOnlyUnencrypted)
    }

    @Test func refusedWithAReason() {
        #expect(ServerAddress.check("afp://old-mac/Share") == .unsupported(.afp))
        #expect(ServerAddress.check("sftp://host/home") == .sftp(SFTPAddress(host: "host", port: 22, username: nil, path: "/home")))
        #expect(ServerAddress.check("ssh://host") == .sftp(SFTPAddress(host: "host", port: 22, username: nil, path: "")))
        for input in ["https://me:secret@host/dav", "ftp://anonymous@host", "nfs://host/a?x=1", "http://host/a#b",
                      "http://host/a/../b", "https://host:70000", "gopher://host", "host/share", "", "nfs:///export",
                      "http://ho st/a"] {
            #expect(ServerAddress.check(input) == .invalid, "\(input)")
        }
    }

    @Test func recentSMBAddressesStillRead() {
        // What the history kept before other protocols were accepted.
        for kept in ["smb://server/Team%20Files", "smb://example.net:445", "smb://nas"] {
            #expect(ServerAddress.parse(kept)?.url.absoluteString == kept)
            #expect(ServerAddress.parse(kept)?.kind == .smb)
        }
    }
}
