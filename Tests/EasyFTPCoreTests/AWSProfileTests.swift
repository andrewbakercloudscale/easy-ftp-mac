import XCTest
@testable import EasyFTPCore

/// Answers AWS's sign-in endpoints in place of the network.
final class FakeAWS: URLProtocol, @unchecked Sendable {
    struct Call { var path: String; var body: [String: Any]; var bearer: String? }
    nonisolated(unsafe) static var handler: ((Call) -> (Int, Any))?
    nonisolated(unsafe) static var calls: [Call] = []
    static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = Data()
        if let d = request.httpBody { body = d } else if let s = request.httpBodyStream {
            s.open(); defer { s.close() }
            var buf = [UInt8](repeating: 0, count: 4096)
            while s.hasBytesAvailable { let n = s.read(&buf, maxLength: buf.count); if n <= 0 { break }; body.append(buf, count: n) }
        }
        let call = Call(path: request.url!.host! + request.url!.path + (request.url!.query.map { "?" + $0 } ?? ""),
                        body: (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:],
                        bearer: request.value(forHTTPHeaderField: "x-amz-sso_bearer_token"))
        Self.lock.lock(); Self.calls.append(call); let h = Self.handler; Self.lock.unlock()
        let (status, json) = h?(call) ?? (500, [:])
        let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: json))
        client?.urlProtocolDidFinishLoading(self)
    }

    static func paths() -> [String] { lock.lock(); defer { lock.unlock() }; return calls.map { $0.path } }
}

/// Records the sign-in sheet the app would show.
final class SignInWatcher: ConnectionPrompter, @unchecked Sendable {
    var shown: [AWSSignInRequest] = []
    var ended = 0
    func approveHostKey(_ key: HostKeyInfo, verdict: TrustStore.Verdict, label: String) async -> Bool { false }
    func askPassword(label: String, user: String, endpoint: String, retry: Bool) async -> SecretAnswer? { nil }
    func askPassphrase(keyPath: String, retry: Bool) async -> SecretAnswer? { nil }
    func showAWSSignIn(_ request: AWSSignInRequest) async { shown.append(request) }
    func endAWSSignIn(_ id: UUID) async { ended += 1 }
}

final class AWSProfileTests: XCTestCase {
    private var dir = ""

    override func setUp() {
        dir = NSTemporaryDirectory() + "easyftp-aws-\(UUID().uuidString.prefix(8))"
        try? FileManager.default.createDirectory(atPath: dir + "/sso/cache", withIntermediateDirectories: true)
        AWSConfig.overrideDirectory = dir
        SSOTokenStore.memory = [:]
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [FakeAWS.self]
        AWSAuth.shared.session = URLSession(configuration: cfg)
        FakeAWS.calls = []
        FakeAWS.handler = nil
        for n in ["work", "old", "proc", "bad", "keys", "token", "default"] { AWSAuth.shared.forgetKeys(profile: n) }
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: dir)
        AWSConfig.overrideDirectory = nil
    }

    private func write(_ config: String, credentials: String = "") {
        try! config.write(toFile: dir + "/config", atomically: true, encoding: .utf8)
        try! credentials.write(toFile: dir + "/credentials", atomically: true, encoding: .utf8)
    }

    private let ssoConfig = """
    # comment
    [default]
    region = eu-west-1

    [profile work]
    sso_session = corp
    sso_account_id = 123456789012
    sso_role_name = S3Reader
    region = af-south-1
    s3 =
      max_concurrent_requests = 20

    [sso-session corp]
    sso_start_url = https://corp.awsapps.com/start
    sso_region = eu-west-1
    sso_registration_scopes = sso:account:access

    [profile old]
    sso_start_url = https://old.awsapps.com/start
    sso_region = us-east-1
    sso_account_id = 210987654321
    sso_role_name = Admin

    [profile proc]
    credential_process = /bin/echo nothing

    [profile chained]
    role_arn = arn:aws:iam::123456789012:role/x
    source_profile = default
    """

    func testReadsProfilesFromTheAWSFiles() {
        write(ssoConfig, credentials: "[default]\naws_access_key_id = AKIADEFAULT\naws_secret_access_key = s3cret\n[keys]\naws_access_key_id=AKIAK\naws_secret_access_key=x # note\naws_session_token=tok\n")
        let c = AWSConfig()
        XCTAssertEqual(c.profileNames, ["default", "chained", "keys", "old", "proc", "work"])
        guard case .sso(let s)? = c.profile("work")?.source else { return XCTFail("work is SSO") }
        XCTAssertEqual(s, AWSConfig.SSO(sessionName: "corp", startURL: "https://corp.awsapps.com/start", region: "eu-west-1", accountID: "123456789012", roleName: "S3Reader"))
        XCTAssertEqual(c.profile("work")?.region, "af-south-1")
        guard case .sso(let o)? = c.profile("old")?.source else { return XCTFail("old is SSO") }
        XCTAssertNil(o.sessionName)
        XCTAssertEqual(o.cacheKey, "https://old.awsapps.com/start")
        XCTAssertEqual(c.profile("proc")?.source, .process("/bin/echo nothing"))
        XCTAssertEqual(c.profile("default")?.source, .keys(AWSCredentials(accessKeyID: "AKIADEFAULT", secretAccessKey: "s3cret")))
        XCTAssertEqual(c.profile("default")?.region, "eu-west-1")
        XCTAssertEqual(c.profile("keys")?.source, .keys(AWSCredentials(accessKeyID: "AKIAK", secretAccessKey: "x", sessionToken: "tok")))
        XCTAssertEqual(c.profile("chained")?.isUsable, false)
        XCTAssertNil(c.profile("missing"))
    }

    func testRefusesSSOSettingsThatCouldPointAnywhereElse() {
        write("[profile a]\nsso_start_url = http://x.awsapps.com/start\nsso_region = eu-west-1\nsso_account_id = 123456789012\nsso_role_name = R\n"
              + "[profile b]\nsso_start_url = https://x.awsapps.com/start\nsso_region = evil.com/x\nsso_account_id = 123456789012\nsso_role_name = R\n")
        XCTAssertEqual(AWSConfig().profile("a")?.isUsable, false)
        XCTAssertEqual(AWSConfig().profile("b")?.isUsable, false)
        XCTAssertTrue(AWSConfig.isRegion("us-gov-west-1"))
        XCTAssertFalse(AWSConfig.isRegion("eu-west-1.evil.com"))
    }

    private func ssoServer(pendingPolls: Int = 1, refreshed: @escaping () -> Void = {}) {
        nonisolated(unsafe) var polls = 0
        nonisolated(unsafe) var keyRound = 0
        FakeAWS.handler = { c in
            switch c.path {
            case "oidc.eu-west-1.amazonaws.com/client/register":
                return (200, ["clientId": "cid", "clientSecret": "csecret", "clientSecretExpiresAt": Date().timeIntervalSince1970 + 86400 * 90])
            case "oidc.eu-west-1.amazonaws.com/device_authorization":
                XCTAssertEqual(c.body["startUrl"] as? String, "https://corp.awsapps.com/start")
                return (200, ["deviceCode": "dev", "userCode": "ABCD-EFGH", "verificationUriComplete": "https://device.sso.eu-west-1.amazonaws.com/?user_code=ABCD-EFGH",
                              "interval": 1, "expiresIn": 600])
            case "oidc.eu-west-1.amazonaws.com/token":
                if c.body["grantType"] as? String == "refresh_token" {
                    XCTAssertEqual(c.body["refreshToken"] as? String, "refresh-1")
                    refreshed()
                    return (200, ["accessToken": "access-2", "expiresIn": 3600, "refreshToken": "refresh-2"])
                }
                polls += 1
                if polls <= pendingPolls { return (400, ["error": "authorization_pending"]) }
                return (200, ["accessToken": "access-1", "expiresIn": 3600, "refreshToken": "refresh-1"])
            case "portal.sso.eu-west-1.amazonaws.com/federation/credentials?role_name=S3Reader&account_id=123456789012":
                keyRound += 1
                return (200, ["roleCredentials": ["accessKeyId": "ASIA\(keyRound)", "secretAccessKey": "secret-\(c.bearer ?? "")",
                                                  "sessionToken": "session-\(keyRound)", "expiration": (Date().timeIntervalSince1970 + 3600) * 1000]])
            default:
                return (404, ["error": "unexpected \(c.path)"])
            }
        }
    }

    func testSSOSignInInTheBrowserThenKeysThenRenewal() async throws {
        write(ssoConfig)
        ssoServer()
        let watcher = SignInWatcher()
        try await AWSAuth.shared.signIn(profile: "work", label: "Work bucket", prompter: watcher, cancel: CancelToken())
        XCTAssertEqual(watcher.shown.map(\.userCode), ["ABCD-EFGH"])
        XCTAssertEqual(watcher.shown.first?.url.host, "device.sso.eu-west-1.amazonaws.com")
        let k = try AWSAuth.shared.credentials(profile: "work")
        XCTAssertEqual(k.accessKeyID, "ASIA1")
        XCTAssertEqual(k.secretAccessKey, "secret-access-1")
        XCTAssertEqual(k.sessionToken, "session-1")
        // Held until close to expiry: no second request.
        _ = try AWSAuth.shared.credentials(profile: "work")
        XCTAssertEqual(FakeAWS.paths().filter { $0.contains("federation") }.count, 1)
        XCTAssertTrue(AWSAuth.shared.hasOwnSignIn(profile: "work"))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(watcher.ended, 1)

        // The sign-in runs out: it is renewed with the refresh token, without asking anyone.
        var t = SSOTokenStore.load("corp")!
        t.expiresAt = Date().addingTimeInterval(-10)
        SSOTokenStore.save(t, "corp")
        AWSAuth.shared.forgetKeys(profile: "work")
        nonisolated(unsafe) var renewed = false
        ssoServer(refreshed: { renewed = true })
        let k2 = try AWSAuth.shared.credentials(profile: "work")
        XCTAssertTrue(renewed)
        XCTAssertEqual(k2.secretAccessKey, "secret-access-2")
        XCTAssertEqual(SSOTokenStore.load("corp")?.refreshToken, "refresh-2")

        AWSAuth.shared.signOut(profile: "work")
        XCTAssertFalse(AWSAuth.shared.hasOwnSignIn(profile: "work"))
        XCTAssertThrowsError(try AWSAuth.shared.credentials(profile: "work")) { e in
            guard case FTPError.authenticationFailed(let m) = e else { return XCTFail("\(e)") }
            XCTAssertTrue(m.contains("Connect again"), m)
        }
    }

    func testUsesTheAWSCLISignInWithoutChangingIt() throws {
        write(ssoConfig)
        let cache = dir + "/sso/cache/" + AWSAuth.sha1("corp") + ".json"
        let json = #"{"startUrl": "https://corp.awsapps.com/start", "region": "eu-west-1", "accessToken": "cli-token", "expiresAt": "\#(ISO8601DateFormatter().string(from: Date().addingTimeInterval(3000)))"}"#
        try json.write(toFile: cache, atomically: true, encoding: .utf8)
        ssoServer()
        let k = try AWSAuth.shared.credentials(profile: "work")
        XCTAssertEqual(k.secretAccessKey, "secret-cli-token")
        XCTAssertFalse(AWSAuth.shared.hasOwnSignIn(profile: "work"))
        XCTAssertEqual(try String(contentsOfFile: cache, encoding: .utf8), json)
        XCTAssertFalse(FakeAWS.paths().contains { $0.contains("oidc") })
    }

    func testNoPrompterMeansNoSignInAndADeclineIsReported() async throws {
        write(ssoConfig)
        ssoServer()
        do {
            try await AWSAuth.shared.signIn(profile: "work", label: "w", prompter: nil, cancel: CancelToken())
            XCTFail("signed in without asking")
        } catch FTPError.authenticationFailed {}
        FakeAWS.handler = { c in
            if c.path.hasSuffix("/token") { return (400, ["error": "access_denied"]) }
            if c.path.hasSuffix("/client/register") { return (200, ["clientId": "c", "clientSecret": "s"]) }
            return (200, ["deviceCode": "d", "userCode": "U", "verificationUri": "https://device.sso.eu-west-1.amazonaws.com/", "interval": 1])
        }
        do {
            try await AWSAuth.shared.signIn(profile: "work", label: "w", prompter: SignInWatcher(), cancel: CancelToken())
            XCTFail("declined sign-in accepted")
        } catch FTPError.authenticationFailed(let m) { XCTAssertTrue(m.contains("declined"), m) }
    }

    func testCancellingTheSignInStopsTheWait() async throws {
        write(ssoConfig)
        ssoServer(pendingPolls: 1000)
        let cancel = CancelToken()
        let watcher = SignInWatcher()
        let started = Date()
        Task { try? await Task.sleep(nanoseconds: 1_500_000_000); cancel.cancel() }
        do {
            try await AWSAuth.shared.signIn(profile: "work", label: "w", prompter: watcher, cancel: cancel)
            XCTFail("not cancelled")
        } catch FTPError.cancelled {}
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testCredentialProcess() throws {
        let exp = ISO8601DateFormatter().string(from: Date().addingTimeInterval(1800))
        write("""
        [profile proc]
        credential_process = printf '%s' '{"Version": 1, "AccessKeyId": "AKP", "SecretAccessKey": "sp", "SessionToken": "tp", "Expiration": "\(exp)"}'
        [profile bad]
        credential_process = sh -c 'echo no keys for you >&2; exit 3'
        """)
        let k = try AWSAuth.shared.credentials(profile: "proc")
        XCTAssertEqual(k, AWSCredentials(accessKeyID: "AKP", secretAccessKey: "sp", sessionToken: "tp", expiration: ISO8601DateFormatter().date(from: exp)))
        XCTAssertThrowsError(try AWSAuth.shared.credentials(profile: "bad")) { e in
            guard case FTPError.authenticationFailed(let m) = e else { return XCTFail("\(e)") }
            XCTAssertTrue(m.contains("exit 3") && m.contains("no keys for you"), m)
        }
    }

    func testProfilesValidateAndResolve() throws {
        write(ssoConfig)
        var p = HostProfile(host: "", protocolKind: .s3)
        p.awsProfile = ""
        XCTAssertEqual(p.validationError(), "Enter a host name.")
        p.host = "s3.amazonaws.com"
        XCTAssertEqual(p.validationError(), "Choose an AWS profile.")
        p.awsProfile = "work"
        XCTAssertNil(p.validationError())
        let t = try ConnectionTarget.from(p)
        XCTAssertEqual(t.awsProfile, "work")
        XCTAssertEqual(t.region, "af-south-1")
        p.host = "s3.eu-west-1.amazonaws.com"
        XCTAssertNil(try ConnectionTarget.from(p).region)
        p.awsProfile = nil
        XCTAssertEqual(p.validationError(), "Enter the access key ID.")

        // An imported host keeps only an AWS profile this Mac has.
        p.awsProfile = "someone-elses"
        let data = try ProfileStore.export([p])
        XCTAssertEqual(try ProfileStore.importProfiles(data).first?.awsProfile, "")
        p.awsProfile = "work"
        XCTAssertEqual(try ProfileStore.importProfiles(try ProfileStore.export([p])).first?.awsProfile, "work")
    }
}

/// AWS profiles against the local S3 server (Versity, TLS with the test CA).
final class AWSProfileS3Tests: XCTestCase {
    private var dir = ""

    override func setUp() async throws {
        try TestEnv.requireServers(port: 2900)
        TestEnv.isolate()
        dir = NSTemporaryDirectory() + "easyftp-aws-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        AWSConfig.overrideDirectory = dir
        SSOTokenStore.memory = [:]
        for n in ["keys", "proc", "token"] { AWSAuth.shared.forgetKeys(profile: n) }
        try """
        [profile proc]
        credential_process = printf '{"Version": 1, "AccessKeyId": "easyftp-access", "SecretAccessKey": "easyftp-test-secret"}'
        """.write(toFile: dir + "/config", atomically: true, encoding: .utf8)
        try """
        [keys]
        aws_access_key_id = easyftp-access
        aws_secret_access_key = easyftp-test-secret
        [token]
        aws_access_key_id = easyftp-access
        aws_secret_access_key = easyftp-test-secret
        aws_session_token = not-a-real-session-token # test value, pragma:allow-secret
        """.write(toFile: dir + "/credentials", atomically: true, encoding: .utf8)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: dir)
        AWSConfig.overrideDirectory = nil
    }

    private func target(_ profile: String) -> ConnectionTarget {
        var t = TestEnv.s3()
        t.username = ""
        t.awsProfile = profile
        return t
    }

    func testS3SignsInWithAnAWSProfile() async throws {
        for name in ["keys", "proc"] {
            let prompter = ScriptedPrompter()
            let conn = RemoteConnection(target: target(name))
            try await conn.connect(prompter: prompter)
            defer { conn.close() }
            XCTAssertEqual(prompter.asked, [], "asked for a password with profile \(name)")
            _ = try await conn.run { b, c in try b.list("/", cancel: c) }
        }
    }

    func testTheSessionTokenIsSignedAndSent() async throws {
        // The test server checks session tokens, so a made-up one is refused as a token: proof it
        // was sent and signed (a header outside the signature fails as SignatureDoesNotMatch).
        let conn = RemoteConnection(target: target("token"))
        do {
            try await conn.connect(prompter: ScriptedPrompter())
            XCTFail("a made-up session token was accepted")
        } catch FTPError.authenticationFailed(let m) {
            XCTAssertTrue(m.lowercased().contains("token"), m)
        }
    }
}
