// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import ExplorerCore

final class ArchiveBrowsingTests: XCTestCase, @unchecked Sendable {
    private let manager = FileManager.default
    private var root: URL!
    private let service = RemoteTransferService { _ in throw CocoaError(.featureUnsupported) }

    override func setUpWithError() throws {
        root = manager.temporaryDirectory.appendingPathComponent("MyExplorer.ArchiveBrowsing.\(UUID().uuidString)").resolvingSymlinksInPath()
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? manager.removeItem(at: root) }

    @discardableResult
    private func write(_ path: String, _ text: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }
    /// A ZIP made by the system's zip, as another program would make it.
    private func makeZip(_ name: String, from folder: String, _ arguments: [String] = ["-r"]) throws -> URL {
        let url = root.appendingPathComponent(name), process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = root.appendingPathComponent(folder)
        process.arguments = ["-q"] + arguments + [url.path, "."]
        try process.run(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return url
    }
    private func inside(_ zip: URL, _ key: String = "") -> URL { ArchiveLocation(archive: zip, key: key).url }
    private func names(_ zip: URL, _ path: String = "/") async throws -> [String] {
        try await ArchiveFileSystem(archive: zip).list(path).map { $0.name + ($0.isDirectory ? "/" : "") }.sorted()
    }
    private func text(_ zip: URL, _ path: String) async throws -> String {
        let copy = root.appendingPathComponent("copy-\(UUID().uuidString)")
        try await ArchiveFileSystem(archive: zip).download(path, to: copy, progress: nil)
        return try String(contentsOf: copy, encoding: .utf8)
    }
    private func systemAccepts(_ zip: URL) throws {
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-tqq", zip.path]
        try process.run(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "unzip refused the ZIP")
    }
    private func noLeftovers() throws {
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".my-explorer") }, [])
    }

    func testLocations() throws {
        let zip = URL(fileURLWithPath: "/a b/Relatório #1?.zip")
        let top = ArchiveLocation(archive: zip).url, folder = inside(zip, "docs/é %/"), file = inside(zip, "docs/x.txt")
        for url in [top, folder, file] {
            XCTAssertEqual(ArchiveLocation.parse(url)?.url, url)
            XCTAssertEqual(ArchiveLocation.parse(url)?.archive.path, zip.path)
            XCTAssertEqual(URL(string: url.absoluteString).flatMap(ArchiveLocation.parse)?.url, url)
            XCTAssertFalse(url.explorerIsRoot)
            XCTAssertEqual(StartupPreferences.safeLocation(url), url)
        }
        XCTAssertEqual(ArchiveLocation.parse(folder)?.key, "docs/é %/")
        XCTAssertEqual(top.lastPathComponent, zip.lastPathComponent)
        XCTAssertEqual(folder.explorerParent, inside(zip, "docs/"))
        XCTAssertEqual(file.explorerParent, inside(zip, "docs/"))
        XCTAssertEqual(inside(zip, "docs/").explorerParent, top)
        XCTAssertEqual(top.explorerParent.path, "/a b")
        XCTAssertEqual(top.explorerListedIdentity, zip.explorerIdentity)
        XCTAssertNil(ArchiveLocation.parse(URL(string: "myexplorer-zip://2/a.zip/")!))
        XCTAssertNil(ArchiveLocation.parse(URL(string: "myexplorer-zip://1/a.zip/../b")!))
        XCTAssertNil(ArchiveLocation.parse(zip))
    }

    func testRenamingAPlaceOnTheWay() {
        let zip = URL(fileURLWithPath: "/a/b.zip"), place = inside(zip, "docs/sub/")
        XCTAssertEqual(place.explorerRenaming(inside(zip, "docs/"), to: "x"), inside(zip, "x/sub/"))
        XCTAssertEqual(place.explorerRenaming(inside(zip), to: "c.zip"), inside(URL(fileURLWithPath: "/a/c.zip"), "docs/sub/"))
        XCTAssertEqual(place.explorerRenaming(URL(fileURLWithPath: "/a"), to: "z"), inside(URL(fileURLWithPath: "/z/b.zip"), "docs/sub/"))
        XCTAssertEqual(URL(fileURLWithPath: "/a/b/c").explorerRenaming(URL(fileURLWithPath: "/a/b"), to: "z").path, "/a/z/c")
    }

    func testResolveAndUpSelectsTheArchive() throws {
        let file = try write("a.txt", "a"), folder = root.appendingPathComponent("pasta.zip")
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        let zip = try write("x.ZIP", "z")
        XCTAssertEqual(ArchiveLocation.resolve(zip), inside(zip))
        XCTAssertEqual(ArchiveLocation.resolve(zip.appendingPathComponent("docs/sub")), inside(zip, "docs/sub/"))
        XCTAssertNil(ArchiveLocation.resolve(file)); XCTAssertNil(ArchiveLocation.resolve(folder))
        var history = NavigationHistory(url: inside(zip))
        history.goUp()
        XCTAssertEqual(history.current.url.path, root.path)
        XCTAssertEqual(history.current.selectedPaths, [zip.explorerIdentity])
        XCTAssertEqual(FileEntry(url: zip, name: "x.ZIP", isDirectory: false).browsingURL, inside(zip))
        XCTAssertNil(FileEntry(url: file, name: "a.txt", isDirectory: false).browsingURL)
        XCTAssertNil(FileEntry(url: zip, name: "x.ZIP", isDirectory: false, isSymbolicLink: true).browsingURL)
        XCTAssertNil(FileEntry(url: inside(zip, "n.zip"), name: "n.zip", isDirectory: false).browsingURL)
    }

    func testListsForeignArchivesWithoutFolderEntries() async throws {
        try write("src/docs/sub/a.txt", "a"); try write("src/Ação.txt", "b")
        // "." entries are named "./" by some tools; zip writes plain names. -D leaves folders out.
        let zip = try makeZip("f.zip", from: "src", ["-r", "-D"])
        let top = try await names(zip), docs = try await names(zip, "/docs"), sub = try await names(zip, "/DOCS/sub/")
        XCTAssertEqual(top.map(\.precomposedStringWithCanonicalMapping), ["Ação.txt", "docs/"])
        XCTAssertEqual(docs, ["sub/"]); XCTAssertEqual(sub, ["a.txt"])
        // Emptied, a folder the ZIP only implied stays.
        _ = try await service.delete([inside(zip, "docs/sub/a.txt")])
        let after = try await names(zip, "/docs/sub"), still = try await names(zip, "/docs")
        XCTAssertEqual(after, []); XCTAssertEqual(still, ["sub/"])
        try systemAccepts(zip)
    }

    func testCopyInOutRenameMoveFolderAndDelete() async throws {
        try write("src/docs/a.txt", "a"); try write("src/b.txt", "b")
        let zip = try makeZip("t.zip", from: "src")
        try write("new/n1.txt", "n1"); try write("new/deep/n2.txt", "n2")
        let added = try await service.copy([root.appendingPathComponent("new")], to: inside(zip, "docs/"), resolveConflict: { _ in .cancel })
        XCTAssertEqual(added, [inside(zip, "docs/new/")])
        let made = try await service.makeFolder(in: inside(zip), named: "Pasta")
        XCTAssertEqual(made, inside(zip, "Pasta/"))
        let renamed = try await service.rename(inside(zip, "b.txt"), to: "B.txt")
        XCTAssertEqual(renamed, inside(zip, "B.txt"))
        do { _ = try await service.rename(inside(zip, "B.txt"), to: "PASTA"); XCTFail("Renamed over a folder") }
        catch let failure as RemoteTransferFailure { XCTAssertEqual(failure.reason, .conflict) }
        let moved = try await service.move([inside(zip, "docs/new/")], to: inside(zip, "Pasta/"), resolveConflict: { _ in .cancel })
        XCTAssertEqual(moved, [inside(zip, "Pasta/new/")])
        let top = try await names(zip), docs = try await names(zip, "/docs")
        XCTAssertEqual(top, ["B.txt", "Pasta/", "docs/"]); XCTAssertEqual(docs, ["a.txt"])
        let deep = try await text(zip, "/Pasta/new/deep/n2.txt")
        XCTAssertEqual(deep, "n2")

        let out = root.appendingPathComponent("out"); try manager.createDirectory(at: out, withIntermediateDirectories: false)
        _ = try await service.copy([inside(zip, "Pasta/"), inside(zip, "B.txt")], to: out, resolveConflict: { _ in .cancel })
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("Pasta/new/n1.txt"), encoding: .utf8), "n1")
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("B.txt"), encoding: .utf8), "b")

        let count = try await service.delete([inside(zip, "Pasta/"), inside(zip, "B.txt")])
        XCTAssertEqual(count, 6)
        let left = try await names(zip)
        XCTAssertEqual(left, ["docs/"])
        try systemAccepts(zip); try noLeftovers()
    }

    func testConflictsAndCopiesWithinAndBetweenArchives() async throws {
        try write("src/a.txt", "old"); try write("src/d/x.txt", "x"); try write("other/o.txt", "o")
        let zip = try makeZip("t.zip", from: "src"), other = try makeZip("o.zip", from: "other")
        let new = try write("a.txt", "new")
        _ = try await service.copy([new], to: inside(zip), resolveConflict: { _ in .keepBoth })
        let both = try await names(zip)
        XCTAssertEqual(both, ["a (2).txt", "a.txt", "d/"])
        _ = try await service.copy([new], to: inside(zip), resolveConflict: { _ in .replace })
        let replaced = try await text(zip, "/a.txt")
        XCTAssertEqual(replaced, "new")
        _ = try await service.copy([inside(zip, "d/"), inside(zip, "a.txt")], to: inside(zip, "d/"), resolveConflict: { _ in .cancel })
        _ = try await service.copy([inside(other, "o.txt")], to: inside(zip, "d/"), resolveConflict: { _ in .cancel })
        let nested = try await names(zip, "/d"), deeper = try await names(zip, "/d/d")
        XCTAssertEqual(nested, ["a.txt", "d/", "o.txt", "x.txt"]); XCTAssertEqual(deeper, ["x.txt"])
        try systemAccepts(zip)
    }

    func testWhatFailsOrIsCancelledChangesNothing() async throws {
        try write("src/a.txt", "a"); try write("src/b.txt", "b")
        let zip = try makeZip("t.zip", from: "src"), before = try Data(contentsOf: zip)
        let one = try write("1.txt", "1"), clash = try write("b.txt", "other")
        do {
            _ = try await service.copy([one, clash], to: inside(zip), resolveConflict: { _ in .cancel })
            XCTFail("Cancelled copy went on")
        } catch let failure as RemoteTransferFailure {
            XCTAssertEqual(failure.reason, .cancelled); XCTAssertEqual(failure.completed, []); XCTAssertEqual(failure.completedItems, 0)
        }
        // The ZIP into itself.
        do { _ = try await service.copy([zip], to: inside(zip), resolveConflict: { _ in .replace }); XCTFail("ZIP went into itself") }
        catch is RemoteTransferFailure {}
        do { _ = try await service.delete([inside(zip, "nada.txt")]) } catch { XCTFail("\(error)") }
        XCTAssertEqual(try Data(contentsOf: zip), before)

        // Changed by someone else between the reading and the writing.
        let fileSystem = try await ArchiveFileSystem(archive: zip)
        try await fileSystem.delete("/a.txt", recursive: false)
        _ = try await ArchiveService().add(urls: [one], to: zip)
        let meanwhile = try Data(contentsOf: zip)
        do { try await fileSystem.commit(progress: nil); XCTFail("Wrote over a changed ZIP") } catch is ArchiveFailure {}
        XCTAssertEqual(try Data(contentsOf: zip), meanwhile)
        try noLeftovers()
    }

    func testLinksAreListedKeptAndLeftOutOfCopies() async throws {
        try write("src/a.txt", "a"); try write("src/d/r.txt", "r")
        try manager.createSymbolicLink(atPath: root.appendingPathComponent("src/d/l").path, withDestinationPath: "/etc/hosts")
        let zip = try makeZip("t.zip", from: "src", ["-r", "-y"])
        let item = try await ArchiveFileSystem(archive: zip).item(at: "/d/l")
        XCTAssertTrue(item.isSymbolicLink)
        _ = try await service.delete([inside(zip, "a.txt")])
        let out = root.appendingPathComponent("out"); try manager.createDirectory(at: out, withIntermediateDirectories: false)
        do {
            _ = try await service.copy([inside(zip, "d/")], to: out, resolveConflict: { _ in .cancel })
            XCTFail("The link was not reported")
        } catch let failure as RemoteTransferFailure { XCTAssertEqual(failure.reason, .skippedLinks); XCTAssertEqual(failure.skipped, ["d/l"]) }
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: out.appendingPathComponent("d").path), ["r.txt"])
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip"); process.arguments = ["-p", zip.path, "d/l"]; process.standardOutput = pipe
        try process.run(); process.waitUntilExit()
        XCTAssertEqual(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), "/etc/hosts")
    }

    func testWhatComesOutOfADownloadedArchiveKeepsTheQuarantine() async throws {
        func mark(_ url: URL) -> String? {
            var buffer = [UInt8](repeating: 0, count: 256)
            let count = getxattr(url.path, "com.apple.quarantine", &buffer, buffer.count, 0, 0)
            return count > 0 ? String(decoding: buffer.prefix(count), as: UTF8.self) : nil
        }
        try write("src/App.app/Contents/run.command", "#!/bin/sh"); try write("src/locked.sh", "#!/bin/sh")
        try manager.setAttributes([.posixPermissions: 0o444], ofItemAtPath: root.appendingPathComponent("src/locked.sh").path)
        // -D: the folders are only implied.
        let zip = try makeZip("t.zip", from: "src", ["-r", "-D"]), value = "0081;00000000;Safari;"
        XCTAssertEqual(setxattr(zip.path, "com.apple.quarantine", value, value.utf8.count, 0, 0), 0)
        // The ZIP keeps its own mark when it is written anew.
        _ = try await service.copy([try write("n.txt", "n")], to: inside(zip), resolveConflict: { _ in .cancel })
        XCTAssertTrue(mark(zip)?.contains("Safari") == true)

        let out = root.appendingPathComponent("out"), single = root.appendingPathComponent("opened.sh")
        try manager.createDirectory(at: out, withIntermediateDirectories: false)
        _ = try await service.copy([inside(zip, "App.app/"), inside(zip, "locked.sh")], to: out, resolveConflict: { _ in .cancel })
        try await ArchiveFileSystem(archive: zip).download("/locked.sh", to: single, progress: nil)
        let extracted = try await ArchiveService().extract(archiveURL: zip, to: root.appendingPathComponent("extracted"))
        for base in [out, extracted] {
            for path in ["App.app", "App.app/Contents", "App.app/Contents/run.command", "locked.sh"] {
                XCTAssertTrue(mark(base.appendingPathComponent(path))?.contains("Safari") == true, "\(base.lastPathComponent)/\(path)")
            }
        }
        XCTAssertTrue(mark(single)?.contains("Safari") == true); XCTAssertNil(mark(out))

        // A ZIP without the mark gives none.
        let plain = try makeZip("p.zip", from: "src"), clean = root.appendingPathComponent("clean.sh")
        try await ArchiveFileSystem(archive: plain).download("/locked.sh", to: clean, progress: nil)
        XCTAssertNil(mark(clean))
    }

    func testManyFilesAreWrittenOnce() async throws {
        for index in 0..<2_000 { try write("many/f\(index).txt", "\(index)") }
        try write("src/a.txt", "a")
        let zip = try makeZip("t.zip", from: "src"), start = Date()
        _ = try await service.copy([root.appendingPathComponent("many")], to: inside(zip), resolveConflict: { _ in .cancel })
        let out = root.appendingPathComponent("out"); try manager.createDirectory(at: out, withIntermediateDirectories: false)
        _ = try await service.copy([inside(zip, "many/")], to: out, resolveConflict: { _ in .cancel })
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: out.appendingPathComponent("many").path).count, 2_000)
        XCTAssertLessThan(Date().timeIntervalSince(start), 60)
    }
}
