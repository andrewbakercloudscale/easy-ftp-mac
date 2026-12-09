import XCTest
@testable import EasyFTPCore

/// "Download to the Bin before deleting", against the local SFTP container.
final class RemoteBackupTests: XCTestCase {
    override func setUp() async throws {
        try TestEnv.requireServers()
        TestEnv.isolate()
    }

    private func put(_ b: RemoteBackend, _ path: String, _ data: Data, _ c: CancelToken) throws {
        var off = 0
        try b.write(path, offset: 0, size: Int64(data.count), mtime: nil, cancel: c) { buf in
            let n = min(buf.count, data.count - off)
            data.copyBytes(to: buf.bindMemory(to: UInt8.self), from: off..<(off + n)); off += n; return n
        }
    }

    func testFolderIsCopiedInFullThenLimitRefuses() async throws {
        let conn = RemoteConnection(target: TestEnv.sftp())
        try await conn.connect(prompter: ScriptedPrompter())
        defer { conn.close() }
        let root = "/home/tester/upload/backup-\(UUID().uuidString.prefix(8))"
        let a = TestEnv.randomData(300_000), b = TestEnv.randomData(1234)
        let entry = try await conn.run { be, c -> DirectoryEntry in
            try be.mkdir(root)
            try be.mkdir(root + "/sub")
            try self.put(be, root + "/a.bin", a, c)
            try self.put(be, root + "/sub/b.txt", b, c)
            return try be.stat(root)
        }
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("rb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: local) }

        let summary = try await conn.run { be, c -> RemoteBackup.Summary in
            var s = RemoteBackup.Summary()
            try RemoteBackup.copy(entry, backend: be, cancel: c, into: local, maxBytes: 10_000_000, summary: &s)
            return s
        }
        XCTAssertEqual(summary.files, 2)
        XCTAssertEqual(summary.folders, 2)
        XCTAssertEqual(summary.bytes, Int64(a.count + b.count))
        let name = (root as NSString).lastPathComponent
        XCTAssertEqual(try Data(contentsOf: local.appendingPathComponent("\(name)/a.bin")), a)
        XCTAssertEqual(try Data(contentsOf: local.appendingPathComponent("\(name)/sub/b.txt")), b)

        // Over the limit: refused with an error, so the caller never deletes.
        let small = local.appendingPathComponent("small")
        try FileManager.default.createDirectory(at: small, withIntermediateDirectories: true)
        do {
            _ = try await conn.run { be, c -> RemoteBackup.Summary in
                var s = RemoteBackup.Summary()
                try RemoteBackup.copy(entry, backend: be, cancel: c, into: small, maxBytes: 100_000, summary: &s)
                return s
            }
            XCTFail("backup over the limit should throw")
        } catch FTPError.unsupported {}

        try await conn.run { be, c in
            try be.remove(root + "/sub/b.txt", isDirectory: false)
            try be.remove(root + "/sub", isDirectory: true)
            try be.remove(root + "/a.bin", isDirectory: false)
            try be.remove(root, isDirectory: true)
        }
    }

    func testStagingFolderNameIsSafe() throws {
        let d = try RemoteBackup.makeStagingFolder(host: "evil/../../x:\u{0007}")
        defer { try? FileManager.default.removeItem(at: d) }
        XCTAssertTrue(d.path.hasPrefix(RemoteBackup.stagingRoot.path))
        XCTAssertFalse(d.lastPathComponent.contains("/"))
        XCTAssertFalse(d.lastPathComponent.contains(":"))
    }
}
