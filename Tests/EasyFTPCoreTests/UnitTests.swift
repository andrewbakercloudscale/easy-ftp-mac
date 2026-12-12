import XCTest
@testable import EasyFTPCore

final class UnitTests: XCTestCase {
    func testRemotePaths() {
        XCTAssertEqual(RemotePath.join("/a", "b"), "/a/b")
        XCTAssertEqual(RemotePath.join("/", "b"), "/b")
        XCTAssertEqual(RemotePath.parent("/a/b/"), "/a")
        XCTAssertEqual(RemotePath.parent("/a"), "/")
        XCTAssertEqual(RemotePath.normalize("/a/./b/../../../c"), "/c")
        XCTAssertFalse(RemotePath.isSafeName(".."))
        XCTAssertFalse(RemotePath.isSafeName("a/b"))
        XCTAssertFalse(RemotePath.isSafeName("evil\r\nDELE x"))
        XCTAssertTrue(RemotePath.isSafeName("ok name ü.txt"))
        XCTAssertFalse(RemotePath.isSafePath("relative"))
        XCTAssertFalse(RemotePath.isSafePath("/a\r\nDELE /b"))
        XCTAssertEqual(RemotePath.serverName("u\u{0308}"), "\u{00FC}")
    }

    func testLocalEscape() {
        let root = URL(fileURLWithPath: "/tmp/root")
        XCTAssertTrue(LocalPath.isInside(URL(fileURLWithPath: "/tmp/root/a"), root: root))
        XCTAssertFalse(LocalPath.isInside(URL(fileURLWithPath: "/tmp/root/../x"), root: root))
        XCTAssertFalse(LocalPath.isInside(URL(fileURLWithPath: "/tmp/rootx"), root: root))
    }

    /// A root that exists under a symlinked folder (/tmp is /private/tmp) and a child that does
    /// not exist yet: the child is still inside, however either is spelled.
    func testLocalInsideWhenChildMissing() throws {
        let root = URL(fileURLWithPath: "/private/tmp/easyftp-inside-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let short = URL(fileURLWithPath: "/tmp/" + root.lastPathComponent)
        for r in [root, short] {
            for c in [root, short] {
                XCTAssertTrue(LocalPath.isInside(c.appendingPathComponent("missing/deeper.txt"), root: r))
                XCTAssertFalse(LocalPath.isInside(c.appendingPathComponent("../elsewhere"), root: r))
            }
        }
    }

    func testNaturalSort() {
        XCTAssertEqual(["file10", "File2", "file1"].sorted(by: NaturalSort.less), ["file1", "File2", "file10"])
    }

    func testMLSDParsing() {
        let text = "type=cdir;modify=20240101000000; .\r\ntype=dir;modify=20240102030405;UNIX.mode=0755; sub dir\r\ntype=file;size=42;modify=20240102030405;UNIX.mode=0644; a b.txt\r\ntype=file;size=1; bad\nname\r\n"
        let e = FTPListParser.mlsd(text, in: "/x")
        XCTAssertEqual(e.map(\.name), ["sub dir", "a b.txt", "bad"])
        XCTAssertEqual(e[0].kind, .directory)
        XCTAssertEqual(e[1].size, 42)
        XCTAssertEqual(e[1].permissions, "-rw-r--r--")
        XCTAssertEqual(e[1].path, "/x/a b.txt")
    }

    func testLISTParsing() {
        let text = """
        drwxr-xr-x    2 1000     1000         4096 Dec 09 07:13 upload
        -rw-r--r--    1 1000     1000      1234567 Jan  1  2020 old file.zip
        lrwxrwxrwx    1 0        0              4 Dec 09 07:13 link -> /etc
        01-15-24  10:30AM       <DIR>          WinDir
        01-15-24  10:30AM                 1234 win file.txt
        total 12
        """
        let e = FTPListParser.list(text, in: "/")
        XCTAssertEqual(e.map(\.name), ["upload", "old file.zip", "link", "WinDir", "win file.txt"])
        XCTAssertEqual(e[1].size, 1234567)
        XCTAssertEqual(e[2].kind, .symlink)
        XCTAssertEqual(e[2].linkTarget, "/etc")
        XCTAssertEqual(e[3].kind, .directory)
    }

    func testSSHConfigResolution() {
        let cfg = SSHConfig(text: """
        Host pi
            HostName ssh.example.com
            User pi
            Port 2222
            IdentityFile ~/.ssh/pi_key
            ProxyCommand sh -c 'nc %h %p'
            StrictHostKeyChecking no
        Host *.internal !bad.internal
            User admin
        Host *
            User fallback
            IdentityFile ~/.ssh/id_ed25519
        """)
        let r = cfg.resolve("pi")!
        XCTAssertEqual(r.hostName, "ssh.example.com")
        XCTAssertEqual(r.user, "pi")
        XCTAssertEqual(r.port, 2222)
        XCTAssertEqual(r.identityFiles.first, NSHomeDirectory() + "/.ssh/pi_key")
        XCTAssertEqual(SSHConfig.expandProxy(r.proxyCommand!, host: r.hostName, port: 2222, user: "pi"), "sh -c 'nc ssh.example.com 2222'")
        XCTAssertEqual(cfg.resolve("db.internal")?.user, "admin")
        XCTAssertEqual(cfg.resolve("bad.internal")?.user, "fallback")
        XCTAssertTrue(cfg.aliases.contains("pi"))
        XCTAssertFalse(cfg.aliases.contains("*"))
    }

    func testRedactionTokensAreStableAndHideValues() {
        let r = Redactor()
        let e = LogEntry(id: 1, date: Date(), level: .error, category: "connect", message: "Failed for andrew.example.com",
                         fields: ["host": .sensitive("andrew.example.com"), "code": .plain("7")])
        let first = e.exportLine(redactor: r)
        XCTAssertFalse(first.contains("andrew.example.com"), first)
        let tok = r.token("andrew.example.com", kind: "host")
        XCTAssertTrue(first.contains(tok))
        XCTAssertTrue(e.exportLine(redactor: Redactor(includeSensitive: true)).contains("andrew.example.com"))
    }

    func testRedactionScrubsLongestValueFirstInOnePass() {
        let r = Redactor()
        let short = r.token("/home/pi", kind: "path")
        let long = r.token("/home/pi/a+b (1)", kind: "path")
        let out = r.scrub("copied /home/pi/a+b (1) into /home/pi, then /home/pi again")
        XCTAssertEqual(out, "copied \(long) into \(short), then \(short) again")
        XCTAssertEqual(r.scrub("nothing sensitive"), "nothing sensitive")
        _ = r.token("added.later.example", kind: "host")
        XCTAssertFalse(r.scrub("now added.later.example").contains("added.later.example"))
    }

    func testProfileExportHasNoSecrets() throws {
        var p = HostProfile(label: "x", host: "h", username: "u", keyPath: "/Users/me/.ssh/id")
        p.customCAPath = "/x/ca.pem"
        let json = String(decoding: try ProfileStore.export([p]), as: UTF8.self)
        XCTAssertFalse(json.contains("/Users/me/.ssh/id"))
        XCTAssertFalse(json.contains("\"password\" :"), "a password field leaked into the export")
        XCTAssertFalse(json.contains("/x/ca.pem"))
        let back = try ProfileStore.importProfiles(Data(json.utf8))
        XCTAssertNotEqual(back.first?.id, p.id)
    }

    func testProfileValidation() {
        var p = HostProfile(label: "x", host: "h", username: "u", protocolKind: .ftp)
        XCTAssertNotNil(p.validationError(), "plain FTP needs acknowledgement")
        p.plainFTPAcknowledged = true
        XCTAssertNil(p.validationError())
        p.host = "bad host"
        XCTAssertNotNil(p.validationError())
    }

    func testEncryptedKeyDetection() {
        XCTAssertTrue(SSHKeyFile.isEncrypted(TestEnv.encryptedKey))
        XCTAssertFalse(SSHKeyFile.isEncrypted(TestEnv.key))
    }

    func testVersionCompare() {
        XCTAssertTrue(Updater.isNewer("2.0.10", than: "2.0.9"))
        XCTAssertFalse(Updater.isNewer("2.0.0", than: "2.0.0"))
        XCTAssertFalse(Updater.isNewer("1.9", than: "2.0.0"))
    }
}
