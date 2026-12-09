import XCTest
@testable import EasyFTPCore

/// The rwx grid and octal forms, and changing permissions on the real test servers.
final class UnixModeTests: XCTestCase {
    func testSymbolicRoundTrip() {
        XCTAssertEqual(UnixMode(symbolic: "rwxr-xr-x")?.octal, "755")
        XCTAssertEqual(UnixMode(symbolic: "drwxr-x---")?.octal, "750")
        XCTAssertEqual(UnixMode(symbolic: "-rw-r--r--")?.octal, "644")
        XCTAssertEqual(UnixMode(bits: 0o640).symbolic, "rw-r-----")
        XCTAssertNil(UnixMode(symbolic: "rwx"))
    }

    func testSpecialBitsCountAsExecute() {
        XCTAssertEqual(UnixMode(symbolic: "rwsr-xr-t")?.octal, "755")
    }

    func testOctalParsing() {
        XCTAssertEqual(UnixMode(octal: "644")?.bits, 0o644)
        XCTAssertEqual(UnixMode(octal: "0755")?.bits, 0o755)
        XCTAssertNil(UnixMode(octal: "800"))
        XCTAssertNil(UnixMode(octal: "64"))
        XCTAssertNil(UnixMode(octal: "4755"), "special bits are not offered")
        XCTAssertNil(UnixMode(octal: "rwx"))
    }

    func testGrid() {
        var m = UnixMode(bits: 0o600)
        XCTAssertTrue(m.has(.owner, .read))
        XCTAssertFalse(m.has(.group, .read))
        m.set(.group, .read, true)
        m.set(.others, .execute, true)
        m.set(.owner, .write, false)
        XCTAssertEqual(m.octal, "441")
    }
}

final class PermissionsIntegrationTests: XCTestCase {
    override func setUp() async throws {
        try TestEnv.requireServers()
        TestEnv.isolate()
    }

    private func check(_ target: ConnectionTarget, prompter: ScriptedPrompter, base: String) async throws {
        let conn = RemoteConnection(target: target)
        try await conn.connect(prompter: prompter)
        defer { conn.close() }
        XCTAssertTrue(conn.capabilities.contains(.chmod))
        let file = RemotePath.join(base, "perm-\(UUID().uuidString.prefix(8)).txt")
        let data = Data("permissions".utf8)
        try await conn.run { b, c in
            var sent = false
            try b.write(file, offset: 0, size: Int64(data.count), mtime: nil, cancel: c) { buf in
                guard !sent else { return 0 }
                sent = true
                data.copyBytes(to: buf.bindMemory(to: UInt8.self), count: data.count)
                return data.count
            }
        }
        for mode: UInt32 in [0o600, 0o640, 0o755] {
            try await conn.run { b, _ in try b.setPermissions(file, mode: mode) }
            let st = try await conn.run { b, c in try b.list(base, cancel: c) }.first { $0.path == file || $0.name == RemotePath.name(file) }
            XCTAssertEqual(st?.permissions.flatMap(UnixMode.init(symbolic:))?.bits, mode, "mode \(String(mode, radix: 8))")
        }
        do {
            try await conn.run { b, _ in try b.setPermissions(file, mode: 0o1777) }
            XCTFail("out-of-range mode accepted")
        } catch {}
        try await conn.run { b, _ in try b.remove(file, isDirectory: false) }
    }

    func testSFTPChmod() async throws {
        try await check(TestEnv.sftp(), prompter: ScriptedPrompter(), base: "/home/tester/upload")
    }

    func testFTPSChmod() async throws {
        try await check(TestEnv.ftp(.ftpsExplicit, port: 2122), prompter: ScriptedPrompter(password: "easyftp-test-pw"), base: "/upload")
    }

    func testSCPOnlyCannotChmod() async throws {
        let conn = RemoteConnection(target: TestEnv.sftp(protocolKind: .scp, port: 2223, scpOnly: true))
        try await conn.connect(prompter: ScriptedPrompter())
        defer { conn.close() }
        XCTAssertFalse(conn.capabilities.contains(.chmod))
    }
}
