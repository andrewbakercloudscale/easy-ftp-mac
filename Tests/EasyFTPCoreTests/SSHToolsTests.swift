@testable import EasyFTPCore
import Foundation
import XCTest

final class SSHToolsTests: XCTestCase {
    private func profile(host: String = "example.com", port: Int = 22, user: String = "deploy", auth: AuthMethod = .agent,
                         key: String? = nil, alias: String? = nil) -> HostProfile {
        var p = HostProfile(label: "Test", host: host, port: port, username: user, protocolKind: .sftp, auth: auth, keyPath: key)
        p.sshAlias = alias
        return p
    }

    private let emptyConfig = SSHConfig(text: "")

    // MARK: command lines

    func testDestinationPlainHost() throws {
        XCTAssertEqual(try SSHCommandLine.destination(profile(), config: emptyConfig), ["-l", "deploy", "example.com"])
        XCTAssertEqual(try SSHCommandLine.destination(profile(port: 2222, auth: .publicKey, key: "/k/id"), config: emptyConfig),
                       ["-l", "deploy", "-i", "/k/id", "-p", "2222", "example.com"])
        XCTAssertEqual(try SSHCommandLine.destination(profile(user: ""), config: emptyConfig), ["example.com"])
    }

    func testDestinationAliasKeepsItsOwnPort() throws {
        let cfg = SSHConfig(text: "Host web\n  HostName 10.0.0.5\n  Port 2200\nHost db\n  HostName 10.0.0.6\n")
        XCTAssertEqual(try SSHCommandLine.destination(profile(port: 2222, user: "", alias: "web"), config: cfg), ["web"])
        XCTAssertEqual(try SSHCommandLine.destination(profile(port: 2222, user: "", alias: "db"), config: cfg), ["-p", "2222", "db"])
    }

    func testDestinationRefusesWhatSSHWouldMisread() {
        for bad in ["-oProxyCommand=x", "a b", "h;rm", "user@host", "$(id)"] {
            XCTAssertThrowsError(try SSHCommandLine.destination(profile(host: bad), config: emptyConfig), bad)
        }
        XCTAssertThrowsError(try SSHCommandLine.destination(profile(user: "-oX"), config: emptyConfig))
        XCTAssertThrowsError(try SSHCommandLine.destination(profile(alias: "x;y"), config: emptyConfig))
        var ftp = profile()
        ftp.protocolKind = .ftpsExplicit
        XCTAssertThrowsError(try SSHCommandLine.destination(ftp, config: emptyConfig))
    }

    /// The Terminal script, run by /bin/sh with ssh swapped for printf, hands ssh exactly the
    /// intended arguments: a hostile folder name stays one quoted argument.
    func testTerminalScriptQuotesEverything() throws {
        let folder = "/srv/it's $(touch /tmp/pwned) `id` \"x\""
        let script = try SSHCommandLine.terminalScript(profile(port: 2200), folder: folder, config: emptyConfig)
        XCTAssertTrue(script.hasPrefix("#!/bin/sh\n"))
        XCTAssertTrue(script.contains("rm -f \"$0\""))
        let probe = script.replacingOccurrences(of: "rm -f \"$0\"\n", with: "")
            .replacingOccurrences(of: "exec '/usr/bin/ssh'", with: "printf '%s\\n'")
        let out = try runShell(probe)
        let args = out.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).filter { !$0.isEmpty }
        XCTAssertEqual(Array(args.prefix(6)), ["-t", "-l", "deploy", "-p", "2200", "example.com"])
        XCTAssertEqual(args.last, "cd '/srv/it'\\''s $(touch /tmp/pwned) `id` \"x\"' && exec \"$SHELL\" -l")
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/tmp/pwned"))
        // What the host's shell receives also stays literal.
        let remote = try runShell("set -e; cd() { printf '%s' \"$1\"; exit 0; }; " + args.last!)
        XCTAssertEqual(remote, folder)
    }

    func testTerminalScriptWithoutFolderHasNoCommand() throws {
        let script = try SSHCommandLine.terminalScript(profile(), folder: nil, config: emptyConfig)
        XCTAssertTrue(script.hasSuffix("exec '/usr/bin/ssh' '-l' 'deploy' 'example.com'\n"))
        XCTAssertThrowsError(try SSHCommandLine.terminalScript(profile(), folder: "/a\nb", config: emptyConfig))
    }

    func testTunnelArguments() throws {
        let local = SSHTunnel(kind: .local, listenPort: 15432, targetHost: "db.internal", targetPort: 5432)
        let args = try SSHCommandLine.tunnelArguments(profile(), local, askpass: false, config: emptyConfig)
        XCTAssertEqual(args.first, "-N")
        XCTAssertTrue(args.contains("BatchMode=yes"))
        XCTAssertTrue(args.contains("StrictHostKeyChecking=yes"))
        XCTAssertTrue(args.contains("ExitOnForwardFailure=yes"))
        XCTAssertTrue(zip(args, args.dropFirst()).contains { $0 == "-L" && $1 == "127.0.0.1:15432:db.internal:5432" })
        XCTAssertEqual(args.last, "example.com")

        let pw = try SSHCommandLine.tunnelArguments(profile(auth: .password), SSHTunnel(kind: .socks, listenPort: 1080), askpass: true, config: emptyConfig)
        XCTAssertTrue(pw.contains("BatchMode=no"))
        XCTAssertTrue(zip(pw, pw.dropFirst()).contains { $0 == "-D" && $1 == "127.0.0.1:1080" })

        let r = SSHTunnel(kind: .remote, listenPort: 9000, targetHost: "[::1]", targetPort: 3000).forwardArguments
        XCTAssertEqual(r, ["-R", "9000:[::1]:3000"])
    }

    func testTunnelValidation() {
        XCTAssertNil(SSHTunnel(kind: .local, listenPort: 8080, targetHost: "10.0.0.1", targetPort: 80).validationError())
        XCTAssertNil(SSHTunnel(kind: .socks, listenPort: 1080, targetHost: "", targetPort: 0).validationError())
        for host in ["", "-oX", "a:b", "db;id", "a b", "[x]"] {
            XCTAssertNotNil(SSHTunnel(kind: .local, listenPort: 8080, targetHost: host, targetPort: 80).validationError(), host)
        }
        XCTAssertNotNil(SSHTunnel(kind: .local, listenPort: 0, targetHost: "h", targetPort: 80).validationError())
        XCTAssertNotNil(SSHTunnel(kind: .local, listenPort: 80, targetHost: "h", targetPort: 70000).validationError())
    }

    func testSavedCommandScript() {
        let c = SavedCommand(name: "ls", command: "ls -la", runInFolder: true)
        XCTAssertEqual(c.script(folder: "/var/it's"), "cd '/var/it'\\''s' || exit 1\nls -la")
        XCTAssertEqual(SavedCommand(command: "uptime").script(folder: "/x"), "uptime")
        XCTAssertNotNil(SavedCommand(command: "  \n").validationError())
        XCTAssertNotNil(SavedCommand(command: String(repeating: "a", count: 9000)).validationError())
        XCTAssertEqual(SavedCommand(command: "tail -f log\nmore").displayName, "tail -f log")
    }

    func testFailureExplanations() {
        let t = SSHTunnel(kind: .local, listenPort: 8080, targetHost: "h", targetPort: 1)
        XCTAssertTrue(SSHCommandLine.explainFailure("Host key verification failed.\r\n", tunnel: t).contains("known_hosts"))
        XCTAssertTrue(SSHCommandLine.explainFailure("tester@127.0.0.1: Permission denied (publickey,password).", tunnel: t).contains("refused the sign-in"))
        XCTAssertTrue(SSHCommandLine.explainFailure("bind [127.0.0.1]:8080: Address already in use", tunnel: t).contains("8080"))
        XCTAssertEqual(SSHCommandLine.explainFailure("something odd\n", tunnel: t), "something odd")
    }

    func testProfilesWithoutToolsStillLoad() throws {
        var p = profile()
        p.commands = [SavedCommand(name: "up", command: "uptime")]
        let data = try JSONEncoder().encode(p)
        XCTAssertEqual(try JSONDecoder().decode(HostProfile.self, from: data).commands?.first?.command, "uptime")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["commands"] = nil
        json["tunnels"] = nil
        let old = try JSONDecoder().decode(HostProfile.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.commands)
        XCTAssertNil(old.tunnels)
    }

    // MARK: against the test containers

    func testExecuteStreamsOutputAndStatus() async throws {
        try TestEnv.requireServers()
        TestEnv.isolate()
        let conn = RemoteConnection(target: TestEnv.sftp())
        try await conn.connect(prompter: ScriptedPrompter())
        defer { conn.close() }
        let sink = Collected()
        let exit = try await conn.run { b, c in
            try b.execute("echo out-line; echo err-line >&2; printf 'é\\n'; exit 3", cancel: c) { sink.add($0) }
        }
        XCTAssertEqual(exit, CommandExit(status: 3))
        XCTAssertTrue(sink.text.contains("out-line"))
        XCTAssertTrue(sink.text.contains("err-line"))
        XCTAssertTrue(sink.text.contains("é"))
        // The session is still usable afterwards.
        let ok = try await conn.run { b, c in try b.execute("true", cancel: c) { _ in } }
        XCTAssertTrue(ok.succeeded)
        let list = try await conn.run { b, c in try b.list("/home/tester", cancel: c) }
        XCTAssertTrue(list.contains { $0.name == "upload" })
    }

    func testExecuteStopsOnCancel() async throws {
        try TestEnv.requireServers()
        TestEnv.isolate()
        let conn = RemoteConnection(target: TestEnv.sftp())
        try await conn.connect(prompter: ScriptedPrompter())
        defer { conn.close() }
        let tok = CancelToken()
        let started = Date()
        Task { try? await Task.sleep(nanoseconds: 500_000_000); tok.cancel() }
        do {
            _ = try await conn.run(tok) { b, c in try b.execute("sleep 30", cancel: c) { _ in } }
            XCTFail("expected cancellation")
        } catch FTPError.cancelled {}
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testExecuteRefusedOnSCPOnlyAndFTP() async throws {
        try TestEnv.requireServers()
        TestEnv.isolate()
        let conn = RemoteConnection(target: TestEnv.sftp(protocolKind: .scp, port: 2223, scpOnly: true))
        try await conn.connect(prompter: ScriptedPrompter())
        defer { conn.close() }
        do {
            _ = try await conn.run { b, c in try b.execute("id", cancel: c) { _ in } }
            XCTFail("expected refusal")
        } catch FTPError.unsupported {}
    }

    /// A real tunnel through the `jump` container (which allows forwarding), signed in with the
    /// password handed over by SSH_ASKPASS: the Mac port then answers with sftp's SSH banner.
    func testPasswordTunnelThroughJumpHost() async throws {
        try TestEnv.requireServers()
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("eft-tunnel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let known = tmp.appendingPathComponent("known_hosts")
        let scan = try runProcess("/usr/bin/ssh-keyscan", ["-p", "2224", "-t", "ed25519", "127.0.0.1"])
        try scan.write(to: known, atomically: true, encoding: .utf8)
        let cfg = tmp.appendingPathComponent("config")
        try "Host *\n  UserKnownHostsFile \(known.path)\n  PubkeyAuthentication no\n  IdentityAgent none\n".write(to: cfg, atomically: true, encoding: .utf8)

        let port = 20000 + Int.random(in: 0..<20000)
        let p = HostProfile(label: "jump", host: "127.0.0.1", port: 2224, username: "tester", protocolKind: .sftp, auth: .password)
        let t = SSHTunnel(kind: .local, listenPort: port, targetHost: "sftp", targetPort: 22)
        let args = ["-F", cfg.path] + (try SSHCommandLine.tunnelArguments(p, t, askpass: true, config: emptyConfig))
        let pass = try SSHAskpass.prepare("easyftp-test-pw")
        defer { try? FileManager.default.removeItem(at: pass.dir) }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: SSHCommandLine.ssh)
        proc.arguments = args
        proc.environment = ProcessInfo.processInfo.environment.merging(pass.environment) { _, n in n }
        proc.standardInput = FileHandle.nullDevice
        let err = Pipe()
        proc.standardError = err
        try proc.run()
        defer { proc.terminate() }

        var banner = ""
        for _ in 0..<60 where banner.isEmpty {
            try await Task.sleep(nanoseconds: 250_000_000)
            XCTAssertTrue(proc.isRunning, String(decoding: err.fileHandleForReading.availableData, as: UTF8.self))
            if !proc.isRunning { return }
            banner = readBanner(port)
        }
        XCTAssertTrue(banner.hasPrefix("SSH-2.0"), banner)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pass.environment["EASYFTP_SECRET_FILE"]!), "the secret is read once, then deleted")
    }

    func testWrongPasswordTunnelFailsWithReason() async throws {
        try TestEnv.requireServers()
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("eft-tunnel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let cfg = tmp.appendingPathComponent("config")
        // No known_hosts entry: refused before any password is sent.
        try "Host *\n  UserKnownHostsFile \(tmp.appendingPathComponent("none").path)\n  PubkeyAuthentication no\n  IdentityAgent none\n".write(to: cfg, atomically: true, encoding: .utf8)
        let p = HostProfile(label: "jump", host: "127.0.0.1", port: 2224, username: "tester", protocolKind: .sftp, auth: .password)
        let t = SSHTunnel(kind: .local, listenPort: 20000 + Int.random(in: 0..<20000), targetHost: "sftp", targetPort: 22)
        let pass = try SSHAskpass.prepare("wrong")
        defer { try? FileManager.default.removeItem(at: pass.dir) }
        let stderr = try runProcess(SSHCommandLine.ssh, ["-F", cfg.path] + (try SSHCommandLine.tunnelArguments(p, t, askpass: true, config: emptyConfig)),
                                    env: pass.environment, stderr: true)
        XCTAssertTrue(SSHCommandLine.explainFailure(stderr, tunnel: t).contains("known_hosts"), stderr)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pass.environment["EASYFTP_SECRET_FILE"]!), "no password was asked for")
    }

    // MARK: helpers

    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func add(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
        var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
    }

    private func runShell(_ script: String) throws -> String {
        try runProcess("/bin/sh", ["-c", script])
    }

    private func runProcess(_ exe: String, _ args: [String], env: [String: String] = [:], stderr: Bool = false) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = ProcessInfo.processInfo.environment.merging(env) { _, n in n }
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        if stderr { p.standardError = out; p.standardOutput = FileHandle.nullDevice } else { p.standardOutput = out; p.standardError = FileHandle.nullDevice }
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func readBanner(_ port: Int) -> String {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return "" }
        defer { close(fd) }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = in_port_t(UInt16(port).bigEndian)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
        guard ok else { return "" }
        var buf = [UInt8](repeating: 0, count: 64)
        let n = recv(fd, &buf, buf.count, 0)
        return n > 0 ? String(decoding: buf.prefix(n), as: UTF8.self) : ""
    }
}
