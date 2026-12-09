import Foundation
import XCTest
@testable import EasyFTPCore

/// Answers the connection flow from a script, and records what it was asked.
final class ScriptedPrompter: ConnectionPrompter, @unchecked Sendable {
    var trust = true
    var password: String?
    var passphrase: String?
    var asked: [String] = []
    private let lock = NSLock()

    init(trust: Bool = true, password: String? = nil, passphrase: String? = nil) {
        self.trust = trust
        self.password = password
        self.passphrase = passphrase
    }

    private func note(_ s: String) { lock.lock(); asked.append(s); lock.unlock() }

    func approveHostKey(_ key: HostKeyInfo, verdict: TrustStore.Verdict, label: String) async -> Bool {
        note("hostkey:\(verdict)")
        return trust
    }

    func askPassword(label: String, user: String, endpoint: String, retry: Bool) async -> SecretAnswer? {
        note("password:retry=\(retry)")
        return password.map { SecretAnswer(secret: $0, remember: false) }
    }

    func askPassphrase(keyPath: String, retry: Bool) async -> SecretAnswer? {
        note("passphrase")
        return passphrase.map { SecretAnswer(secret: $0, remember: false) }
    }
}

enum TestEnv {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let servers = root.appendingPathComponent("TestServers")
    static var key: String { servers.appendingPathComponent("keys/id_ed25519").path }
    static var encryptedKey: String { servers.appendingPathComponent("keys/id_ed25519_enc").path }
    static var ca: String { servers.appendingPathComponent("certs/ca.pem").path }

    /// Integration tests need the Docker servers (TestServers/docker-compose.yml).
    static func requireServers(port: UInt16 = 2222) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = in_port_t(port).bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
        if !ok { throw XCTSkip("Test servers are not running: docker compose -f TestServers/docker-compose.yml up -d") }
    }

    static func isolate() {
        let dir = "EasyFTP-Tests-\(ProcessInfo.processInfo.processIdentifier)"
        AppPaths.overrideFolder = dir
        TrustStore.shared.reload()
    }

    static func sftp(protocolKind: ProtocolKind = .sftp, port: Int = 2222, auth: AuthMethod = .publicKey, key: String? = TestEnv.key, scpOnly: Bool = false) -> ConnectionTarget {
        ConnectionTarget(host: "127.0.0.1", port: port, username: "tester", protocolKind: protocolKind, auth: auth,
                         identityFiles: key.map { [$0] } ?? [], scpOnly: scpOnly, profileID: UUID(), label: "test-\(protocolKind.rawValue)")
    }

    static func s3() -> ConnectionTarget {
        ConnectionTarget(host: "127.0.0.1", port: 2900, username: "easyftp-access", protocolKind: .s3, customCAPath: TestEnv.ca,
                         profileID: UUID(), label: "test-s3")
    }

    static func webdav() -> ConnectionTarget {
        ConnectionTarget(host: "localhost", port: 2880, username: "davuser", protocolKind: .webdav, customCAPath: TestEnv.ca,
                         profileID: UUID(), label: "test-webdav")
    }

    static func ftp(_ kind: ProtocolKind, port: Int, ca: String? = TestEnv.ca, host: String = "localhost") -> ConnectionTarget {
        ConnectionTarget(host: host, port: port, username: "ftpuser", protocolKind: kind, customCAPath: ca, profileID: UUID(), label: "test-\(kind.rawValue)")
    }

    static func randomData(_ n: Int) -> Data {
        var d = Data(count: n)
        d.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, n, $0.baseAddress!) }
        return d
    }
}
