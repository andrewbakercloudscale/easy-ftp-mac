import CryptoKit
import Foundation
import Security

/// An AWS IAM Identity Center sign-in waiting for the person: the app shows `userCode` and opens
/// `url`, where they approve it. Cancelling `cancel` stops the wait.
public struct AWSSignInRequest: Sendable, Identifiable {
    public let id = UUID()
    public let profile: String
    public let label: String
    public let userCode: String
    public let url: URL
    public let cancel: CancelToken
}

enum AWSAuthError: Error {
    /// The profile uses SSO and there is no sign-in to use or renew: the person must approve one.
    case signInRequired(AWSConfig.SSO)
}

/// Credentials for S3 hosts that sign in with an AWS profile.
///
/// - SSO (IAM Identity Center): the device sign-in the AWS CLI uses. The sign-in (an access token,
///   renewed with its refresh token) is kept in the Keychain; role keys, which last an hour or so,
///   only in memory, and are fetched again before they run out. A sign-in the AWS CLI already made
///   (`aws sso login`) is used while it is valid, and never renewed or changed here.
/// - credential_process: the command from the profile, run as the AWS CLI runs it.
/// - Keys in ~/.aws/credentials or ~/.aws/config.
public final class AWSAuth: @unchecked Sendable {
    public static let shared = AWSAuth()

    /// Tests swap in a session whose protocol answers for AWS.
    var session: URLSession = URLSession(configuration: .ephemeral)
    /// The AWS CLI's token cache; tests point it elsewhere.
    var cliCacheDirectory: String { AWSConfig.directory + "/sso/cache" }

    private let lock = NSLock()
    private var keys: [String: AWSCredentials] = [:]
    /// One credential lookup at a time per profile, so twenty transfers starting together make one
    /// request, not twenty.
    private var profileLocks: [String: NSLock] = [:]
    private let gate = SignInGate()

    // MARK: credentials without asking anyone

    /// Credentials for `profile`, renewed when close to expiry. Asks nobody: an SSO profile with no
    /// usable sign-in fails, and `signIn` is how one is made.
    public func credentials(profile name: String, cancel: CancelToken? = nil) throws -> AWSCredentials {
        do { return try resolve(name, cancel: cancel) } catch AWSAuthError.signInRequired {
            throw FTPError.authenticationFailed("The AWS sign-in for profile \(name) has ended. Connect again to sign in.")
        }
    }

    func resolve(_ name: String, cancel: CancelToken?) throws -> AWSCredentials {
        let pl = profileLock(name)
        pl.lock(); defer { pl.unlock() }
        if let k = cached(name), k.isFresh() { return k }
        guard let p = AWSConfig().profile(name) else {
            throw FTPError.authenticationFailed("The AWS profile \(name) is not in ~/.aws/config or ~/.aws/credentials.")
        }
        let k: AWSCredentials
        switch p.source {
        case .unsupported(let why): throw FTPError.unsupported("The AWS profile \(name) cannot be used. \(why)")
        case .keys(let c): k = c
        case .process(let cmd): k = try runProcess(cmd, profile: name, cancel: cancel)
        case .sso(let sso): k = try roleCredentials(sso, profile: name, cancel: cancel)
        }
        lock.lock(); keys[name] = k; lock.unlock()
        return k
    }

    /// Forgets the role keys held for a profile (not its sign-in), so the next request fetches new ones.
    public func forgetKeys(profile name: String) {
        lock.lock(); keys[name] = nil; lock.unlock()
    }

    /// Ends Easy FTP's own SSO sign-in for a profile. The AWS CLI's sign-in is not touched.
    public func signOut(profile name: String) {
        forgetKeys(profile: name)
        if case .sso(let sso)? = AWSConfig().profile(name)?.source { SSOTokenStore.delete(sso.cacheKey) }
        Log.shared.notice("aws", "Signed out of AWS", ["profile": .sensitive(name)])
    }

    /// True when Easy FTP holds an SSO sign-in of its own for the profile.
    public func hasOwnSignIn(profile name: String) -> Bool {
        if case .sso(let sso)? = AWSConfig().profile(name)?.source { return SSOTokenStore.load(sso.cacheKey) != nil }
        return false
    }

    private func cached(_ name: String) -> AWSCredentials? {
        lock.lock(); defer { lock.unlock() }
        return keys[name]
    }

    private func profileLock(_ name: String) -> NSLock {
        lock.lock(); defer { lock.unlock() }
        if let l = profileLocks[name] { return l }
        let l = NSLock()
        profileLocks[name] = l
        return l
    }

    // MARK: sign-in, asking the person when needed

    /// Makes sure `profile` has credentials, running the browser sign-in when an SSO profile has
    /// none. Connections that need the same sign-in at once share one.
    public func signIn(profile name: String, label: String, prompter: ConnectionPrompter?, cancel: CancelToken) async throws {
        do {
            _ = try await Self.offMain { try self.resolve(name, cancel: cancel) }
            return
        } catch AWSAuthError.signInRequired(let sso) {
            guard let prompter else {
                throw FTPError.authenticationFailed("The AWS profile \(name) needs you to sign in. Connect from the app to sign in.")
            }
            try await gate.run(sso.cacheKey) {
                // Another connection may have finished the same sign-in while this one waited.
                if SSOTokenStore.load(sso.cacheKey).map({ $0.isUsable() }) == true { return }
                try await self.deviceSignIn(sso, profile: name, label: label, prompter: prompter, cancel: cancel)
            }
            _ = try await Self.offMain { try self.credentials(profile: name, cancel: cancel) }
        }
    }

    private static func offMain<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do { cont.resume(returning: try body()) } catch { cont.resume(throwing: error) }
            }
        }
    }

    // MARK: IAM Identity Center

    private func oidc(_ region: String) -> String { "https://oidc.\(region).amazonaws.com" }
    private func portal(_ region: String) -> String { "https://portal.sso.\(region).amazonaws.com" }

    /// Role keys from the sign-in, renewing the sign-in first when it has run out.
    private func roleCredentials(_ sso: AWSConfig.SSO, profile: String, cancel: CancelToken?) throws -> AWSCredentials {
        guard let token = try usableToken(sso, cancel: cancel) else { throw AWSAuthError.signInRequired(sso) }
        var c = URLComponents(string: portal(sso.region) + "/federation/credentials")!
        c.queryItems = [URLQueryItem(name: "role_name", value: sso.roleName), URLQueryItem(name: "account_id", value: sso.accountID)]
        var req = URLRequest(url: c.url!)
        req.setValue(token.accessToken, forHTTPHeaderField: "x-amz-sso_bearer_token")
        let (status, data) = try send(req, cancel: cancel, action: "get AWS role keys")
        if status == 401 {
            // Revoked or ended early: Easy FTP's own sign-in goes; the CLI's is left for the CLI.
            if token.own { SSOTokenStore.delete(sso.cacheKey) }
            throw AWSAuthError.signInRequired(sso)
        }
        guard status == 200, let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rc = o["roleCredentials"] as? [String: Any],
              let key = rc["accessKeyId"] as? String, let secret = rc["secretAccessKey"] as? String else {
            if status == 403 {
                throw FTPError.permissionDenied("Your AWS sign-in cannot use the role \(sso.roleName) in account \(sso.accountID).")
            }
            throw FTPError.authenticationFailed("AWS did not give role keys for profile \(profile) (HTTP \(status)\(Self.reason(data).map { ": \($0)" } ?? "")).")
        }
        let expiry = (rc["expiration"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        Log.shared.info("aws", "Got AWS role keys", ["profile": .sensitive(profile), "role": .sensitive(sso.roleName),
                                                     "minutes": .plain(expiry.map { String(Int($0.timeIntervalSinceNow / 60)) } ?? "?")])
        return AWSCredentials(accessKeyID: key, secretAccessKey: secret, sessionToken: rc["sessionToken"] as? String, expiration: expiry)
    }

    struct Token { var accessToken: String; var own: Bool }

    /// Easy FTP's own sign-in (renewed when needed), else the AWS CLI's while it lasts.
    private func usableToken(_ sso: AWSConfig.SSO, cancel: CancelToken?) throws -> Token? {
        if var t = SSOTokenStore.load(sso.cacheKey), t.startURL == sso.startURL {
            if t.isUsable() { return Token(accessToken: t.accessToken, own: true) }
            if let refresh = t.refreshToken, let id = t.clientID, let secret = t.clientSecret,
               (t.registrationExpiresAt ?? .distantFuture) > Date() {
                let (status, o) = try postJSON(oidc(sso.region) + "/token", ["clientId": id, "clientSecret": secret,
                                                                             "grantType": "refresh_token", "refreshToken": refresh], cancel: cancel)
                if status == 200, let access = o["accessToken"] as? String {
                    t.accessToken = access
                    t.expiresAt = Date().addingTimeInterval((o["expiresIn"] as? NSNumber)?.doubleValue ?? 3600)
                    if let r = o["refreshToken"] as? String { t.refreshToken = r }
                    SSOTokenStore.save(t, sso.cacheKey)
                    Log.shared.info("aws", "Renewed the AWS sign-in", ["start": .sensitive(sso.startURL)])
                    return Token(accessToken: access, own: true)
                }
                Log.shared.info("aws", "The AWS sign-in could not be renewed", ["status": .plain(String(status)), "error": .plain((o["error"] as? String) ?? "")])
            }
            SSOTokenStore.delete(sso.cacheKey)
        }
        if let cli = cliToken(sso) { return Token(accessToken: cli, own: false) }
        return nil
    }

    /// The AWS CLI's cached sign-in for the same start URL, if it has not run out.
    private func cliToken(_ sso: AWSConfig.SSO) -> String? {
        let file = cliCacheDirectory + "/" + Self.sha1(sso.cacheKey) + ".json"
        guard let d = FileManager.default.contents(atPath: file),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              o["startUrl"] as? String == sso.startURL,
              let access = o["accessToken"] as? String,
              let expires = (o["expiresAt"] as? String).flatMap(Self.date), expires.timeIntervalSinceNow > 60 else { return nil }
        Log.shared.debug("aws", "Using the AWS CLI's sign-in", ["start": .sensitive(sso.startURL)])
        return access
    }

    /// The device sign-in: register, show the code, wait for the person to approve it in the browser.
    private func deviceSignIn(_ sso: AWSConfig.SSO, profile: String, label: String, prompter: ConnectionPrompter, cancel: CancelToken) async throws {
        Log.shared.notice("aws", "AWS sign-in started", ["profile": .sensitive(profile), "start": .sensitive(sso.startURL)])
        let base = oidc(sso.region)
        // A registration lasts about 90 days; reuse the last one while it does.
        var reg: (id: String, secret: String, expires: Date?)
        if let old = SSOTokenStore.load(sso.cacheKey), let id = old.clientID, let s = old.clientSecret,
           (old.registrationExpiresAt ?? .distantPast) > Date().addingTimeInterval(3600) {
            reg = (id, s, old.registrationExpiresAt)
        } else {
            let (st, o) = try await Self.offMain { try self.postJSON(base + "/client/register", ["clientName": "CloudScale Easy FTP", "clientType": "public",
                                                                                                "scopes": ["sso:account:access"]], cancel: cancel) }
            guard st == 200, let id = o["clientId"] as? String, let s = o["clientSecret"] as? String else {
                throw FTPError.authenticationFailed("AWS refused to start a sign-in (HTTP \(st)\((o["error"] as? String).map { ": \($0)" } ?? "")).")
            }
            reg = (id, s, (o["clientSecretExpiresAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) })
        }
        let r = reg
        let (st, start) = try await Self.offMain { try self.postJSON(base + "/device_authorization", ["clientId": r.id, "clientSecret": r.secret,
                                                                                                    "startUrl": sso.startURL], cancel: cancel) }
        guard st == 200, let deviceCode = start["deviceCode"] as? String, let userCode = start["userCode"] as? String,
              let link = (start["verificationUriComplete"] as? String) ?? (start["verificationUri"] as? String),
              let url = URL(string: link), url.scheme == "https" else {
            throw FTPError.authenticationFailed("AWS refused to start a sign-in for \(sso.startURL) (HTTP \(st)). Check sso_start_url and sso_region in ~/.aws/config.")
        }
        var interval = max(1, (start["interval"] as? NSNumber)?.doubleValue ?? 5)
        let deadline = Date().addingTimeInterval((start["expiresIn"] as? NSNumber)?.doubleValue ?? 600)
        let request = AWSSignInRequest(profile: profile, label: label, userCode: userCode, url: url, cancel: cancel)
        await prompter.showAWSSignIn(request)
        defer { Task { await prompter.endAWSSignIn(request.id) } }
        while true {
            try await Self.sleep(interval, cancel: cancel)
            guard Date() < deadline else { throw FTPError.authenticationFailed("The AWS sign-in code ran out before it was approved. Connect again for a new one.") }
            let (s, o) = try await Self.offMain { try self.postJSON(base + "/token", ["clientId": r.id, "clientSecret": r.secret, "deviceCode": deviceCode,
                                                                                     "grantType": "urn:ietf:params:oauth:grant-type:device_code"], cancel: cancel) }
            if s == 200, let access = o["accessToken"] as? String {
                let t = SSOToken(startURL: sso.startURL, region: sso.region, accessToken: access,
                                 expiresAt: Date().addingTimeInterval((o["expiresIn"] as? NSNumber)?.doubleValue ?? 3600),
                                 refreshToken: o["refreshToken"] as? String, clientID: r.id, clientSecret: r.secret, registrationExpiresAt: r.expires)
                SSOTokenStore.save(t, sso.cacheKey)
                Log.shared.notice("aws", "AWS sign-in approved", ["profile": .sensitive(profile)])
                return
            }
            switch o["error"] as? String {
            case "authorization_pending": continue
            case "slow_down": interval += 5
            case "access_denied": throw FTPError.authenticationFailed("The AWS sign-in was declined in the browser.")
            case "expired_token": throw FTPError.authenticationFailed("The AWS sign-in code ran out before it was approved. Connect again for a new one.")
            default: throw FTPError.authenticationFailed("The AWS sign-in failed (HTTP \(s)\((o["error"] as? String).map { ": \($0)" } ?? "")).")
            }
        }
    }

    private static func sleep(_ seconds: Double, cancel: CancelToken) async throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            try cancel.check()
            try await Task.sleep(nanoseconds: UInt64(min(0.2, max(0.01, end.timeIntervalSinceNow)) * 1e9))
        }
        try cancel.check()
    }

    // MARK: credential_process

    /// Runs the profile's command (it is the person's own, from their config, like a ProxyCommand)
    /// and reads the keys it prints.
    private func runProcess(_ command: String, profile: String, cancel: CancelToken?) throws -> AWSCredentials {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", command]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"].map { $0 + ":" } ?? "") + "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["AWS_PROFILE"] = profile
        p.environment = env
        p.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        try p.run()
        Log.shared.info("aws", "Running credential_process", ["profile": .sensitive(profile)])
        // Read while it runs, so a chatty command never blocks on a full pipe.
        let group = DispatchGroup()
        nonisolated(unsafe) var stdout = Data(), stderr = Data()
        group.enter(); DispatchQueue.global().async { stdout = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        group.enter(); DispatchQueue.global().async { stderr = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        cancel?.onCancel { if p.isRunning { p.terminate() } }
        // Some commands open a browser and wait for the person, so allow a few minutes.
        let deadline = Date().addingTimeInterval(300)
        while p.isRunning && Date() < deadline { usleep(50_000) }
        if p.isRunning { p.terminate(); throw FTPError.timeout("The credential_process of AWS profile \(profile) did not finish within 5 minutes.") }
        group.wait()
        try cancel?.check()
        guard p.terminationStatus == 0 else {
            let why = String(decoding: stderr.prefix(400), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw FTPError.authenticationFailed("The credential_process of AWS profile \(profile) failed (exit \(p.terminationStatus))\(why.isEmpty ? "" : ": \(why)").")
        }
        guard let o = try? JSONSerialization.jsonObject(with: stdout) as? [String: Any], (o["Version"] as? NSNumber)?.intValue == 1,
              let key = o["AccessKeyId"] as? String, let secret = o["SecretAccessKey"] as? String, !key.isEmpty, !secret.isEmpty else {
            throw FTPError.authenticationFailed("The credential_process of AWS profile \(profile) did not print keys as JSON with Version 1.")
        }
        return AWSCredentials(accessKeyID: key, secretAccessKey: secret, sessionToken: o["SessionToken"] as? String,
                              expiration: (o["Expiration"] as? String).flatMap(Self.date))
    }

    // MARK: HTTP

    private func postJSON(_ url: String, _ body: [String: Any], cancel: CancelToken?) throws -> (Int, [String: Any]) {
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (status, data) = try send(req, cancel: cancel, action: "sign in to AWS")
        return (status, (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:])
    }

    /// One request, waited for on this thread (never the main one). Only https to AWS.
    private func send(_ r: URLRequest, cancel: CancelToken?, action: String) throws -> (Int, Data) {
        guard r.url?.scheme == "https", r.url?.host?.hasSuffix(".amazonaws.com") == true else { throw FTPError.invalidPath("Only AWS sign-in addresses are allowed.") }
        var req = r
        req.timeoutInterval = 30
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: (Data?, URLResponse?, Error?)
        let task = session.dataTask(with: req) { d, resp, e in result = (d, resp, e); done.signal() }
        cancel?.onCancel { task.cancel() }
        task.resume()
        done.wait()
        try cancel?.check()
        if let e = result.2 { throw FTPError.connectionFailed("Could not \(action): \(e.localizedDescription)") }
        return ((result.1 as? HTTPURLResponse)?.statusCode ?? 0, result.0 ?? Data())
    }

    private static func reason(_ d: Data) -> String? {
        let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        return (o?["message"] as? String) ?? (o?["error"] as? String)
    }

    static func sha1(_ s: String) -> String {
        Insecure.SHA1.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// ISO 8601 with or without fractions, and the CLI's older "…UTC" form.
    static func date(_ s: String) -> Date? {
        let t = s.hasSuffix("UTC") ? String(s.dropLast(3)) + "Z" : s
        let f = ISO8601DateFormatter()
        if let d = f.date(from: t) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: t)
    }
}

/// Lets one SSO sign-in run at a time per start URL; the others wait for it.
private actor SignInGate {
    private var running: [String: Task<Void, Error>] = [:]

    func run(_ key: String, _ body: @escaping @Sendable () async throws -> Void) async throws {
        if let t = running[key] { return try await t.value }
        let t = Task { try await body() }
        running[key] = t
        defer { running[key] = nil }
        try await t.value
    }
}

/// An SSO sign-in kept in the Keychain, one per start URL or session.
struct SSOToken: Codable {
    var startURL: String
    var region: String
    var accessToken: String
    var expiresAt: Date
    var refreshToken: String?
    var clientID: String?
    var clientSecret: String?
    var registrationExpiresAt: Date?

    func isUsable(now: Date = Date()) -> Bool { expiresAt.timeIntervalSince(now) > 120 }
}

enum SSOTokenStore {
    /// Tests keep sign-ins here instead of the login Keychain.
    nonisolated(unsafe) static var memory: [String: Data]?
    private static let lock = NSLock()
    private static func account(_ key: String) -> String { "aws-sso:" + AWSAuth.sha1(key) }

    static func load(_ key: String) -> SSOToken? {
        let stored: Data?
        if memory != nil { lock.lock(); stored = memory?[account(key)]; lock.unlock() } else { stored = Keychain.item(account(key)) }
        guard let d = stored else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(SSOToken.self, from: d)
    }

    static func save(_ t: SSOToken, _ key: String) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        guard let d = try? enc.encode(t) else { return }
        if memory != nil { lock.lock(); memory?[account(key)] = d; lock.unlock(); return }
        do { try Keychain.setItem(d, account: account(key), label: "CloudScale Easy FTP (AWS sign-in)") } catch {
            Log.shared.error("keychain", "Could not keep the AWS sign-in", error: error)
        }
    }

    static func delete(_ key: String) {
        if memory != nil { lock.lock(); memory?[account(key)] = nil; lock.unlock(); return }
        Keychain.deleteItem(account(key))
    }
}
