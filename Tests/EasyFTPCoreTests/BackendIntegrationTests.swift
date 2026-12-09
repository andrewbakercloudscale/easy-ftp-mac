import CryptoKit
import XCTest
@testable import EasyFTPCore

/// Each protocol against a real server: connect, verify, sign in, and the full set of
/// operations its capabilities promise, comparing file hashes end to end.
final class BackendIntegrationTests: XCTestCase {
    override func setUp() async throws {
        try TestEnv.requireServers()
        TestEnv.isolate()
    }

    private func roundTrip(_ target: ConnectionTarget, prompter: ScriptedPrompter, base: String, size: Int = 3_000_000) async throws {
        let conn = RemoteConnection(target: target)
        try await conn.connect(prompter: prompter)
        defer { conn.close() }
        let dir = RemotePath.join(base, "it-\(UUID().uuidString.prefix(8)) ünï cödé")
        let data = TestEnv.randomData(size)
        let caps = conn.capabilities

        if caps.contains(.mkdir) { try await conn.run { b, _ in try b.mkdir(dir) } }
        let target = caps.contains(.mkdir) ? dir : base
        let file = RemotePath.join(target, "file with spaces €.bin")

        // Upload.
        try await conn.run { b, c in
            var offset = 0
            try b.write(file, offset: 0, size: Int64(data.count), mtime: Date(timeIntervalSince1970: 1_700_000_000), cancel: c) { buf in
                let n = min(buf.count, data.count - offset)
                data.copyBytes(to: buf.bindMemory(to: UInt8.self), from: offset..<(offset + n))
                offset += n
                return n
            }
        }
        if caps.contains(.list) {
            let entries = try await conn.run { b, c in try b.list(target, cancel: c) }
            let e = try XCTUnwrap(entries.first { $0.name == "file with spaces €.bin" })
            XCTAssertEqual(e.size, Int64(data.count))
            XCTAssertEqual(e.kind, .file)
        }
        // Download and compare hashes.
        let back = try await conn.run { b, c -> Data in
            var out = Data()
            try b.read(file, offset: 0, cancel: c) { out.append(contentsOf: $0) }
            return out
        }
        XCTAssertEqual(SHA256.hash(data: back), SHA256.hash(data: data), "downloaded bytes differ")

        if caps.contains(.resume) && size > 1000 {
            let tail = try await conn.run { b, c -> Data in
                var out = Data()
                try b.read(file, offset: 1000, cancel: c) { out.append(contentsOf: $0) }
                return out
            }
            XCTAssertEqual(tail, data.subdata(in: 1000..<data.count))
        }
        if caps.contains(.rename) {
            let renamed = RemotePath.join(target, "renamed.bin")
            try await conn.run { b, _ in try b.rename(file, renamed) }
            let st = try await conn.run { b, _ in try b.stat(renamed) }
            XCTAssertEqual(st.size, Int64(data.count))
            do {
                _ = try await conn.run { b, _ in try b.stat(file) }
                XCTFail("old name still exists")
            } catch FTPError.notFound {}
            if caps.contains(.remove) {
                try await conn.run { b, _ in try b.remove(renamed, isDirectory: false) }
                try await conn.run { b, _ in try b.remove(dir, isDirectory: true) }
            }
        }
    }

    func testSFTPKey() async throws {
        let p = ScriptedPrompter()
        try await roundTrip(TestEnv.sftp(), prompter: p, base: "/home/tester/upload")
        XCTAssertFalse(p.asked.contains { $0.hasPrefix("hostkey:changed") })
    }

    func testSFTPPassword() async throws {
        try await roundTrip(TestEnv.sftp(auth: .password, key: nil), prompter: ScriptedPrompter(password: "easyftp-test-pw"), base: "/home/tester/upload", size: 10)
    }

    func testSFTPEncryptedKeyAsksPassphrase() async throws {
        let p = ScriptedPrompter(passphrase: "test-passphrase")
        try await roundTrip(TestEnv.sftp(key: TestEnv.encryptedKey), prompter: p, base: "/home/tester/upload", size: 0)
        XCTAssertTrue(p.asked.contains("passphrase"))
    }

    func testSCPWithSFTPBrowsing() async throws {
        try await roundTrip(TestEnv.sftp(protocolKind: .scp), prompter: ScriptedPrompter(), base: "/home/tester/upload")
    }

    func testSCPOnlyServerUsesLegacySCP() async throws {
        let conn = RemoteConnection(target: TestEnv.sftp(protocolKind: .scp, port: 2223, scpOnly: true))
        try await conn.connect(prompter: ScriptedPrompter())
        defer { conn.close() }
        XCTAssertFalse(conn.capabilities.contains(.list))
        XCTAssertTrue(conn.protocolDescription.contains("legacy"))
        let data = TestEnv.randomData(500_000)
        let path = "/home/tester/upload/scp only test.bin"
        try await conn.run { b, c in
            var off = 0
            try b.write(path, offset: 0, size: Int64(data.count), mtime: nil, cancel: c) { buf in
                let n = min(buf.count, data.count - off)
                data.copyBytes(to: buf.bindMemory(to: UInt8.self), from: off..<(off + n)); off += n; return n
            }
        }
        let back = try await conn.run { b, c -> Data in
            var out = Data(); try b.read(path, offset: 0, cancel: c) { out.append(contentsOf: $0) }; return out
        }
        XCTAssertEqual(back, data)
    }

    func testSFTPRefusedOnSCPOnlyServer() async throws {
        let conn = RemoteConnection(target: TestEnv.sftp(port: 2223))
        do {
            try await conn.connect(prompter: ScriptedPrompter())
            XCTFail("connected to an SFTP-less server as SFTP")
        } catch FTPError.unsupported {}
    }

    func testFTPSExplicit() async throws {
        try await roundTrip(TestEnv.ftp(.ftpsExplicit, port: 2122), prompter: ScriptedPrompter(password: "easyftp-test-pw"), base: "/upload")
    }

    func testFTPSImplicit() async throws {
        try await roundTrip(TestEnv.ftp(.ftpsImplicit, port: 2990), prompter: ScriptedPrompter(password: "easyftp-test-pw"), base: "/upload")
    }

    func testPlainFTP() async throws {
        try await roundTrip(TestEnv.ftp(.ftp, port: 2121, ca: nil), prompter: ScriptedPrompter(password: "easyftp-test-pw"), base: "/upload", size: 100_000)
    }

    func testFTPSRejectsUntrustedCertificate() async throws {
        // The CA is not in the system store and not supplied: must fail, never downgrade.
        let conn = RemoteConnection(target: TestEnv.ftp(.ftpsExplicit, port: 2122, ca: nil))
        do {
            try await conn.connect(prompter: ScriptedPrompter(password: "easyftp-test-pw"))
            XCTFail("accepted an untrusted certificate")
        } catch FTPError.tlsFailure {}
    }

    func testFTPSRejectsSelfSignedEvenWithCA() async throws {
        let conn = RemoteConnection(target: TestEnv.ftp(.ftpsExplicit, port: 2123))
        do {
            try await conn.connect(prompter: ScriptedPrompter(password: "easyftp-test-pw"))
            XCTFail("accepted a self-signed certificate")
        } catch FTPError.tlsFailure {}
    }

    func testFTPSRejectsWrongHostname() async throws {
        // Certificate is for localhost/127.0.0.1; connect by another name for the same machine.
        let conn = RemoteConnection(target: TestEnv.ftp(.ftpsExplicit, port: 2122, host: "127.0.0.1.nip.io"))
        do {
            try await conn.connect(prompter: ScriptedPrompter(password: "easyftp-test-pw"))
            XCTFail("accepted a certificate for another name")
        } catch let e as FTPError {
            XCTAssertTrue(e.isSecurity || { if case .connectionFailed = e { return true }; return false }(), "\(e)")
        }
    }

    func testWrongPasswordIsNotRetried() async throws {
        let p = ScriptedPrompter(password: "wrong")
        let conn = RemoteConnection(target: TestEnv.sftp(auth: .password, key: nil))
        do {
            try await conn.connect(prompter: p)
            XCTFail("signed in with a wrong password")
        } catch FTPError.authenticationFailed {}
        XCTAssertEqual(p.asked.filter { $0.hasPrefix("password") }.count, 1, "asked again: \(p.asked)")
    }

    func testChangedHostKeyBlocks() async throws {
        let t = TestEnv.sftp()
        try TrustStore.shared.trust(HostKeyInfo(endpoint: t.endpoint, keyType: "ssh-ed25519", fingerprint: "SHA256:notthekey"), replacing: true)
        let p = ScriptedPrompter(trust: false)
        let conn = RemoteConnection(target: t)
        do {
            try await conn.connect(prompter: p)
            XCTFail("connected despite a changed host key")
        } catch FTPError.hostKeyChanged {}
        XCTAssertTrue(p.asked.first?.hasPrefix("hostkey:changed") == true)
        try TrustStore.shared.forget(t.endpoint)
    }

    func testDeclinedHostKeySendsNoCredentials() async throws {
        let p = ScriptedPrompter(trust: false, password: "easyftp-test-pw")
        let conn = RemoteConnection(target: TestEnv.sftp(auth: .password, key: nil))
        do {
            try await conn.connect(prompter: p)
            XCTFail("connected to an untrusted host")
        } catch FTPError.hostKeyUnknown {}
        XCTAssertFalse(p.asked.contains { $0.hasPrefix("password") })
    }

    func testPermissionDeniedOnReadOnlyFolder() async throws {
        let conn = RemoteConnection(target: TestEnv.sftp())
        try await conn.connect(prompter: ScriptedPrompter())
        defer { conn.close() }
        do {
            try await conn.run { b, _ in try b.mkdir("/home/tester/readonly/nope") }
            XCTFail("created a folder in a read-only folder")
        } catch FTPError.permissionDenied {}
    }

    /// The host hashes with sha256sum over an exec channel; both directions report a hash match.
    func testSFTPChecksumBothWays() async throws {
        let conn = RemoteConnection(target: TestEnv.sftp())
        try await conn.connect(prompter: ScriptedPrompter())
        defer { conn.close() }
        let data = TestEnv.randomData(1_500_000)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sha-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("it's a file.bin")
        try data.write(to: src)
        let remote = "/home/tester/upload/sha \(UUID().uuidString.prefix(6)) it's.bin"
        let profile = HostProfile(label: "t", host: "h", username: "u")
        let up = TransferJob(id: UUID(), batchID: UUID(), direction: .upload, kind: .file, localPath: src.path, remotePath: remote,
                             profile: profile, dependsOn: nil, state: .pending, bytesDone: 0, totalBytes: nil, bytesPerSecond: 0,
                             created: Date(), attempts: 0, sourceSize: nil, sourceModified: nil, replaceApproved: false)
        let r1 = try await conn.run { b, c in try TransferEngine.upload(up, backend: b, cancel: c, verifyHash: true, progress: { _ in }, phase: { _ in }) }
        XCTAssertTrue(r1.verification.hasPrefix("SHA-256 matched"), r1.verification)
        var down = up
        down.id = UUID()
        down.direction = .download
        down.localPath = dir.appendingPathComponent("back.bin").path
        let downJob = down
        let r2 = try await conn.run { b, c in try TransferEngine.download(downJob, backend: b, root: dir, cancel: c, verifyHash: true, progress: { _ in }, phase: { _ in }) }
        XCTAssertTrue(r2.verification.hasPrefix("SHA-256 matched"), r2.verification)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: down.localPath)), data)
        try await conn.run { b, _ in try b.remove(remote, isDirectory: false) }
    }
}
