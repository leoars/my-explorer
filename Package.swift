// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MyExplorer",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "MyExplorerApp", targets: ["MyExplorer"]),
        .executable(name: "myexplorer", targets: ["ExplorerCLI"]),
        .library(name: "ExplorerCore", targets: ["ExplorerCore"]),
        // The App Store build (MyExplorer.xcodeproj) compiles Sources/MyExplorer itself and links these.
        .library(name: "ExplorerClipboard", targets: ["ExplorerClipboard"]),
        .library(name: "ExplorerLocalization", targets: ["ExplorerLocalization"]),
        .library(name: "ExplorerAutomation", targets: ["ExplorerAutomation"]),
        .library(name: "ExplorerSFTP", targets: ["ExplorerSFTP"])
    ],
    // The one outside dependency, for SFTP: Apple's SSH over SwiftNIO, whose cryptography is the
    // system's (CryptoKit) on Apple platforms. Kept to the SFTP target.
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio-ssh.git", .upToNextMinor(from: "0.15.2")),
        // Already brought in by swift-nio-ssh; named so the SFTP target can use them directly.
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.105.2"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.2.0")
    ],
    targets: [
        .target(name: "CArchive", exclude: ["README.md"], publicHeadersPath: "include", linkerSettings: [.linkedLibrary("archive")]),
        .target(name: "CPDFio", exclude: ["LICENSE", "NOTICE"], publicHeadersPath: "include",
                linkerSettings: [.linkedLibrary("z")]),
        .systemLibrary(name: "CRemovefile"),
        .target(name: "CMarkGFM", exclude: ["COPYING", "README.md", "src/case_fold_switch.inc", "src/entities.inc"],
                publicHeadersPath: "include",
                cSettings: [.headerSearchPath("src"), .headerSearchPath("extensions")]),
        .target(name: "ExplorerCore", dependencies: ["CArchive", "CPDFio", "CRemovefile", "CMarkGFM"]),
        .target(name: "ExplorerClipboard", dependencies: ["ExplorerCore"]),
        .target(name: "ExplorerLocalization", resources: [.process("Resources")]),
        .target(name: "ExplorerAutomation", dependencies: ["ExplorerCore"]),
        .executableTarget(name: "ExplorerCLI", dependencies: ["ExplorerAutomation"]),
        .target(name: "ExplorerSFTP", dependencies: ["ExplorerCore", .product(name: "NIOSSH", package: "swift-nio-ssh"),
                                                    .product(name: "NIOCore", package: "swift-nio"),
                                                    .product(name: "NIOPosix", package: "swift-nio"),
                                                    .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                                                    .product(name: "Crypto", package: "swift-crypto")]),
        .executableTarget(name: "MyExplorer", dependencies: ["ExplorerCore", "ExplorerClipboard", "ExplorerLocalization", "ExplorerAutomation", "ExplorerSFTP"]),
        .testTarget(name: "ExplorerAutomationTests", dependencies: ["ExplorerAutomation"]),
        .testTarget(name: "ExplorerCoreTests", dependencies: ["ExplorerCore"]),
        .testTarget(name: "ExplorerClipboardTests", dependencies: ["ExplorerClipboard"]),
        .testTarget(name: "ExplorerLocalizationTests", dependencies: ["ExplorerLocalization"]),
        .testTarget(name: "ExplorerSFTPTests", dependencies: ["ExplorerSFTP"])
    ]
)
