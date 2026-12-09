import CryptoKit
import XCTest
@testable import EasyFTPCore

/// S3 and WebDAV against the local rclone containers (TLS with the test CA).
final class CloudStorageTests: XCTestCase {
    private let s3Secret = "easyftp-test-secret"
    private let davPassword = "easyftp-test-pw"

    override func setUp() async throws {
        try TestEnv.requireServers()
        try TestEnv.requireServers(port: 2900)
        try TestEnv.requireServers(port: 2880)
        TestEnv.isolate()
        // The S3 container keeps its data in memory: make the test bucket when it is missing.
        let conn = try await connect(TestEnv.s3(), s3Secret)
        defer { conn.close() }
        do { try await conn.run { b, _ in try b.mkdir("/testbucket") } } catch FTPError.alreadyExists {}
    }

    private func connect(_ t: ConnectionTarget, _ password: String) async throws -> RemoteConnection {
        let conn = RemoteConnection(target: t)
        try await conn.connect(prompter: ScriptedPrompter(password: password))
        return conn
    }

    /// Upload, list, download, ranged read, rename, delete: bytes compared by hash.
    private func exercise(_ conn: RemoteConnection, base: String, size: Int) async throws {
        let dir = RemotePath.join(base, "it-\(UUID().uuidString.prefix(6)) ünï cödé+&=")
        try await conn.run { b, _ in try b.mkdir(dir) }
        let made = try await conn.run { b, _ in try b.stat(dir) }
        XCTAssertEqual(made.kind, .directory)
        let file = RemotePath.join(dir, "file with spaces € (1).bin")
        let data = TestEnv.randomData(size)
        try await conn.run { b, c in
            var off = 0
            try b.write(file, offset: 0, size: Int64(data.count), mtime: nil, cancel: c) { buf in
                let n = min(buf.count, data.count - off)
                data.copyBytes(to: buf.bindMemory(to: UInt8.self), from: off..<(off + n))
                off += n
                return n
            }
        }
        let list = try await conn.run { b, c in try b.list(dir, cancel: c) }
        let e = try XCTUnwrap(list.first { $0.name == "file with spaces € (1).bin" }, "\(list.map(\.name))")
        XCTAssertEqual(e.size, Int64(size))
        XCTAssertEqual(e.kind, .file)
        let back = try await conn.run { b, c -> Data in
            var out = Data()
            try b.read(file, offset: 0, cancel: c) { out.append(contentsOf: $0) }
            return out
        }
        XCTAssertEqual(SHA256.hash(data: back), SHA256.hash(data: data))
        let tail = try await conn.run { b, c -> Data in
            var out = Data()
            try b.read(file, offset: 100, cancel: c) { out.append(contentsOf: $0) }
            return out
        }
        XCTAssertEqual(tail, data.subdata(in: 100..<data.count))
        // Not empty: refused, nothing lost.
        do {
            try await conn.run { b, _ in try b.remove(dir, isDirectory: true) }
            XCTFail("removed a folder that still had a file in it")
        } catch FTPError.notEmpty {}
        let renamed = RemotePath.join(dir, "renamed.bin")
        try await conn.run { b, _ in try b.rename(file, renamed) }
        let st = try await conn.run { b, _ in try b.stat(renamed) }
        XCTAssertEqual(st.size, Int64(size))
        do {
            _ = try await conn.run { b, _ in try b.stat(file) }
            XCTFail("old name still there")
        } catch FTPError.notFound {}
        try await conn.run { b, _ in try b.remove(renamed, isDirectory: false) }
        try await conn.run { b, _ in try b.remove(dir, isDirectory: true) }
        do {
            _ = try await conn.run { b, _ in try b.stat(dir) }
            XCTFail("folder still there")
        } catch FTPError.notFound {}
    }

    func testS3() async throws {
        let conn = try await connect(TestEnv.s3(), s3Secret)
        defer { conn.close() }
        let buckets = try await conn.run { b, c in try b.list("/", cancel: c) }
        XCTAssertTrue(buckets.contains { $0.name == "testbucket" && $0.isDirectory }, "\(buckets)")
        try await exercise(conn, base: "/testbucket", size: 1_000_000)
    }

    /// Over the part size, so the upload goes in parts and is joined.
    func testS3Multipart() async throws {
        let conn = try await connect(TestEnv.s3(), s3Secret)
        defer { conn.close() }
        try await exercise(conn, base: "/testbucket", size: S3Backend.partSize + 1_234_567)
    }

    func testS3WrongSecretIsASignInFailure() async throws {
        do {
            _ = try await connect(TestEnv.s3(), "wrong-secret")
            XCTFail("signed in with a wrong secret")
        } catch FTPError.authenticationFailed {}
    }

    func testWebDAV() async throws {
        let conn = try await connect(TestEnv.webdav(), davPassword)
        defer { conn.close() }
        try await exercise(conn, base: "/upload", size: 2_000_000)
    }

    func testWebDAVWrongPassword() async throws {
        do {
            _ = try await connect(TestEnv.webdav(), "nope")
            XCTFail("signed in with a wrong password")
        } catch FTPError.authenticationFailed {}
    }

    /// The transfer engine end to end: WebDAV uses a temporary name then MOVE; S3 writes in place.
    func testEngineUploadsToBoth() async throws {
        let src = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-\(UUID().uuidString).bin")
        try TestEnv.randomData(300_000).write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }
        for (t, pw, base) in [(TestEnv.webdav(), davPassword, "/upload"), (TestEnv.s3(), s3Secret, "/testbucket")] {
            let conn = try await connect(t, pw)
            defer { conn.close() }
            let remote = RemotePath.join(base, "engine \(UUID().uuidString.prefix(6)).bin")
            let job = TransferJob(id: UUID(), batchID: UUID(), direction: .upload, kind: .file, localPath: src.path, remotePath: remote,
                                  profile: HostProfile(label: "t", host: "h", username: "u"), dependsOn: nil, state: .pending, bytesDone: 0,
                                  totalBytes: nil, bytesPerSecond: 0, created: Date(), attempts: 0, sourceSize: nil, sourceModified: nil,
                                  replaceApproved: false)
            let r = try await conn.run { b, c in try TransferEngine.upload(job, backend: b, cancel: c, verifyHash: true, progress: { _ in }, phase: { _ in }) }
            XCTAssertTrue(r.verification.hasPrefix("Size matched"), r.verification)
            let names = try await conn.run { b, c in try b.list(base, cancel: c) }.map(\.name)
            XCTAssertTrue(names.contains(RemotePath.name(remote)))
            XCTAssertFalse(names.contains { $0.hasSuffix(".part") }, "temporary file left behind: \(names)")
            try await conn.run { b, _ in try b.remove(remote, isDirectory: false) }
        }
    }

    func testS3Addressing() {
        var t = TestEnv.s3()
        t.host = "s3.eu-west-1.amazonaws.com"
        t.port = 443
        let b = S3Backend(target: t)
        XCTAssertEqual(b.url(bucket: "photos", key: "a b/ü.jpg"), "https://photos.s3.eu-west-1.amazonaws.com/a%20b/%C3%BC.jpg")
        XCTAssertEqual(b.url(bucket: "my.dotted", key: "k"), "https://s3.eu-west-1.amazonaws.com/my.dotted/k")
        XCTAssertEqual(S3Backend.defaultRegion(for: "s3.eu-west-1.amazonaws.com"), "eu-west-1")
        XCTAssertEqual(S3Backend.defaultRegion(for: "s3.us-west-004.backblazeb2.com"), "us-west-004")
        XCTAssertEqual(S3Backend.defaultRegion(for: "abc.r2.cloudflarestorage.com"), "auto")
        XCTAssertEqual(S3Backend.defaultRegion(for: "minio.local"), "us-east-1")
        XCTAssertEqual(S3Backend.split("/b/dir/file").bucket, "b")
        XCTAssertEqual(S3Backend.split("/b/dir/").key, "dir")
        XCTAssertNil(S3Backend.split("/").bucket)
    }

    func testWebDAVResponseParsing() throws {
        let xml = """
        <?xml version="1.0"?><d:multistatus xmlns:d="DAV:"><d:response><d:href>https://cloud.example/remote.php/dav/files/me/My%20Docs/</d:href>
        <d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getlastmodified>Wed, 09 Dec 2026 19:36:23 GMT</d:getlastmodified></d:prop>
        <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response><d:response><d:href>/remote.php/dav/files/me/a%2Bb.txt</d:href>
        <d:propstat><d:prop><d:resourcetype/><d:getcontentlength>42</d:getcontentlength></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
        <d:propstat><d:prop><d:getetag/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response></d:multistatus>
        """
        let doc = try XCTUnwrap(XMLNode.parse(Data(xml.utf8)))
        let entries = doc.all("response").compactMap(WebDAVBackend.entry)
        XCTAssertEqual(entries.map(\.path), ["/remote.php/dav/files/me/My Docs", "/remote.php/dav/files/me/a+b.txt"])
        XCTAssertEqual(entries[0].kind, .directory)
        XCTAssertNotNil(entries[0].modified)
        XCTAssertEqual(entries[1].size, 42)
    }
}

final class CloudHardeningTests: XCTestCase {
    func testWebDAVEncodedSlashIsNotAPath() throws {
        let xml = """
        <?xml version="1.0"?><d:multistatus xmlns:d="DAV:"><d:response><d:href>/dir/a%2Fb</d:href>
        <d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
        <d:response><d:href>/dir/%2E%2E</d:href><d:propstat><d:prop><d:resourcetype/></d:prop></d:propstat></d:response></d:multistatus>
        """
        let doc = try XCTUnwrap(XMLNode.parse(Data(xml.utf8)))
        let entries = doc.all("response").compactMap(WebDAVBackend.entry)
        XCTAssertFalse(entries.contains { $0.name == "b" }, "a%2Fb must not become b")
        XCTAssertFalse(entries.contains { RemotePath.isSafeName($0.name) }, "\(entries.map(\.name))")
    }

    func testS3RefusesHostileBucketNames() {
        XCTAssertFalse(S3Backend.isBucketName("x@evil.com#"))
        XCTAssertFalse(S3Backend.isBucketName("a/b"))
        XCTAssertTrue(S3Backend.isBucketName("my-bucket.logs"))
    }

    func testProxyJumpLastHopPort() {
        XCTAssertEqual(SSHConfig.proxyCommand(forJump: "gw1:2200,ops@gw2:2222"), "ssh -o BatchMode=yes -J gw1:2200 -p 2222 -W %h:%p ops@gw2")
        XCTAssertNil(SSHConfig.proxyCommand(forJump: "gw:99999"))
    }

    func testRegionRedirectIsNotRetried() {
        let r = HTTPReply(status: 301, headers: ["x-amz-bucket-region": "eu-west-1"], body: Data())
        let e = CurlHTTP.error(r, action: "list")
        XCTAssertFalse(e.isTransient)
        XCTAssertTrue(e.localizedDescription.contains("eu-west-1") || "\(e)".contains("eu-west-1"))
    }
}
