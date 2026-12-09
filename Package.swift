// swift-tools-version:5.10
import PackageDescription
import Foundation

// libssh2 and OpenSSL are linked statically from Vendor/ (scripts/vendor-deps.sh), so the app
// carries its own SSH implementation and does not depend on Homebrew at run time.
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let vendorLib = root + "/Vendor/libssh2/lib"

let package = Package(
    name: "EasyFTP",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "CSSH2",
            cSettings: [.unsafeFlags(["-I" + root + "/Vendor/libssh2/include"])],
            linkerSettings: [
                .unsafeFlags([vendorLib + "/libssh2.a", vendorLib + "/libssl.a", vendorLib + "/libcrypto.a"]),
                .linkedLibrary("z"),
            ]
        ),
        // The system libcurl (SecureTransport): FTP and FTPS only. Its build has no SFTP/SCP,
        // which is why SSH goes through libssh2 directly.
        .target(name: "CCurl", linkerSettings: [.linkedLibrary("curl")]),
        // Everything that decides: protocols, queue, trust, storage, logging, updates. No UI.
        .target(name: "EasyFTPCore", dependencies: ["CSSH2", "CCurl"]),
        .executableTarget(name: "EasyFTP", dependencies: ["EasyFTPCore"]),
        .testTarget(name: "EasyFTPCoreTests", dependencies: ["EasyFTPCore"]),
    ]
)
