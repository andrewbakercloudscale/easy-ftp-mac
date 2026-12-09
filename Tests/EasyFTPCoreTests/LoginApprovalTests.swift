import XCTest
@testable import EasyFTPCore

/// "Require Touch ID to connect": a refused approval must stop the connection before any
/// network traffic, whatever the protocol.
final class LoginApprovalTests: XCTestCase {
    final class Refusing: ConnectionPrompter, @unchecked Sendable {
        var asked = 0
        func approveHostKey(_ key: HostKeyInfo, verdict: TrustStore.Verdict, label: String) async -> Bool { XCTFail("reached the server"); return false }
        func askPassword(label: String, user: String, endpoint: String, retry: Bool) async -> SecretAnswer? { XCTFail("asked for a password"); return nil }
        func askPassphrase(keyPath: String, retry: Bool) async -> SecretAnswer? { nil }
        func approveLogin(label: String, endpoint: String) async -> Bool { asked += 1; return false }
    }

    func testRefusalSendsNothing() async throws {
        TestEnv.isolate()
        // Port 9 (discard) on a TEST-NET address: if a socket were opened this would be a
        // connection error or a timeout, not loginNotApproved.
        var p = HostProfile(label: "x", host: "192.0.2.1", port: 9, username: "u", protocolKind: .sftp, auth: .password)
        p.id = UUID()
        let conn = RemoteConnection(target: try ConnectionTarget.from(p))
        let r = Refusing()
        do {
            try await conn.connect(prompter: r)
            XCTFail("connected without approval")
        } catch FTPError.loginNotApproved {
            XCTAssertEqual(r.asked, 1)
        }
    }

    func testDefaultApprovesSoExistingPromptersAreUnchanged() async {
        let ok = await ScriptedPrompter().approveLogin(label: "x", endpoint: "y")
        XCTAssertTrue(ok)
    }
}
