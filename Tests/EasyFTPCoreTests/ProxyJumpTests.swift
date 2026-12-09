import XCTest
@testable import EasyFTPCore

/// ProxyJump: an alias that jumps through a bastion becomes the equivalent `ssh -W` command.
final class ProxyJumpTests: XCTestCase {
    func testOneHop() {
        XCTAssertEqual(SSHConfig.proxyCommand(forJump: "bastion"), "ssh -o BatchMode=yes -W %h:%p bastion")
    }

    func testSeveralHops() {
        XCTAssertEqual(SSHConfig.proxyCommand(forJump: "ops@gw1:2200, gw2"),
                       "ssh -o BatchMode=yes -J ops@gw1:2200 -W %h:%p gw2")
    }

    func testRefusesShellAndURIs() {
        XCTAssertNil(SSHConfig.proxyCommand(forJump: "gw;rm -rf ~"))
        XCTAssertNil(SSHConfig.proxyCommand(forJump: "$(whoami)"))
        XCTAssertNil(SSHConfig.proxyCommand(forJump: "-oProxyCommand=evil"))
        XCTAssertNil(SSHConfig.proxyCommand(forJump: "ssh://gw"))
        XCTAssertNil(SSHConfig.proxyCommand(forJump: ""))
    }

    func testConfigResolvesJumpAndNone() {
        let cfg = SSHConfig(text: """
        Host inner
          HostName 10.0.0.5
          ProxyJump bastion
        Host direct
          HostName 10.0.0.6
          ProxyJump none
        Host both
          ProxyCommand nc %h %p
          ProxyJump bastion
        """)
        XCTAssertEqual(cfg.resolve("inner")?.proxyJump, "bastion")
        XCTAssertNil(cfg.resolve("direct")?.proxyJump)
        var p = HostProfile(label: "x", host: "", port: 22, username: "me", protocolKind: .sftp)
        p.sshAlias = "inner"
        XCTAssertEqual(try ConnectionTarget.from(p, config: cfg).proxyCommand, "ssh -o BatchMode=yes -W 10.0.0.5:22 bastion")
        p.sshAlias = "both"
        XCTAssertEqual(try ConnectionTarget.from(p, config: cfg).proxyCommand, "nc both 22", "ProxyCommand wins, as in ssh")
        p.sshAlias = "direct"
        XCTAssertNil(try ConnectionTarget.from(p, config: cfg).proxyCommand)
    }

    /// End to end through the `jump` test container: Easy FTP's SFTP session to "sftp:22",
    /// carried by `ssh -J` through the bastion on 127.0.0.1:2224.
    func testSFTPThroughBastion() async throws {
        try TestEnv.requireServers()
        TestEnv.isolate()
        let cfg = FileManager.default.temporaryDirectory.appendingPathComponent("eft-jump-\(UUID().uuidString).conf")
        try """
        Host eft-bastion
          HostName 127.0.0.1
          Port 2224
          User tester
          IdentityFile \(TestEnv.key)
          IdentitiesOnly yes
          UserKnownHostsFile /dev/null
          StrictHostKeyChecking no
          LogLevel ERROR
        """.write(to: cfg, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: cfg) }
        let template = try XCTUnwrap(SSHConfig.proxyCommand(forJump: "eft-bastion"))
        // The test's own ssh config, in place of the user's ~/.ssh/config.
        let cmd = SSHConfig.expandProxy(template.replacingOccurrences(of: "ssh ", with: "ssh -F \(cfg.path) "),
                                        host: "sftp", port: 22, user: "tester")
        var t = TestEnv.sftp()
        t.host = "sftp"
        t.port = 22
        t.proxyCommand = cmd
        let conn = RemoteConnection(target: t)
        try await conn.connect(prompter: ScriptedPrompter())
        defer { conn.close() }
        let list = try await conn.run { b, c in try b.list("/home/tester", cancel: c) }
        XCTAssertTrue(list.contains { $0.name == "upload" })
    }
}
