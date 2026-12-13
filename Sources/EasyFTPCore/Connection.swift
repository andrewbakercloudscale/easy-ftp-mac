import Foundation

/// What the connection flow asks the person. Implemented by the UI; tests use a scripted one.
public protocol ConnectionPrompter: AnyObject, Sendable {
    /// First contact, or a changed key. Return true only on an explicit decision to trust.
    /// For a changed key the UI must show both fingerprints and make replacement deliberate.
    func approveHostKey(_ key: HostKeyInfo, verdict: TrustStore.Verdict, label: String) async -> Bool
    /// A password the Keychain does not have (or that the server just refused).
    func askPassword(label: String, user: String, endpoint: String, retry: Bool) async -> SecretAnswer?
    func askPassphrase(keyPath: String, retry: Bool) async -> SecretAnswer?
    /// Called before anything is sent to a server. The app asks for Touch ID here when the user
    /// has turned on "Require Touch ID to connect". Return false to stop the connection.
    func approveLogin(label: String, endpoint: String) async -> Bool
    /// An AWS IAM Identity Center sign-in is waiting: show the code and open the page. Returns at
    /// once; `endAWSSignIn` follows when it is approved, refused or cancelled.
    func showAWSSignIn(_ request: AWSSignInRequest) async
    func endAWSSignIn(_ id: UUID) async
}

public extension ConnectionPrompter {
    func approveLogin(label: String, endpoint: String) async -> Bool { true }
    func showAWSSignIn(_ request: AWSSignInRequest) async {}
    func endAWSSignIn(_ id: UUID) async {}
}

public struct SecretAnswer: Sendable {
    public var secret: String
    /// Save in the Keychain for next time.
    public var remember: Bool
    public init(secret: String, remember: Bool) {
        self.secret = secret
        self.remember = remember
    }
}

/// Secrets typed during this run of the app, so the transfer connections a browse session
/// opens do not ask again. Memory only; cleared when the app quits or the profile is removed.
public final class SessionSecrets: @unchecked Sendable {
    public static let shared = SessionSecrets()
    private let lock = NSLock()
    private var values: [String: String] = [:]

    func get(_ id: UUID?, _ kind: Keychain.Kind) -> String? {
        guard let id else { return nil }
        lock.lock(); defer { lock.unlock() }
        return values["\(id):\(kind.rawValue)"]
    }

    func set(_ v: String?, _ id: UUID?, _ kind: Keychain.Kind) {
        guard let id else { return }
        lock.lock(); defer { lock.unlock() }
        values["\(id):\(kind.rawValue)"] = v
    }

    /// A password or passphrase for a profile: typed this run, else from the Keychain.
    public func secret(_ id: UUID, _ kind: Keychain.Kind) -> String? {
        get(id, kind) ?? Keychain.get(id, kind: kind)
    }

    /// Keeps a secret typed for something other than a connection (a tunnel's sign-in).
    public func remember(_ v: String, _ id: UUID, _ kind: Keychain.Kind) { set(v, id, kind) }

    public func forget(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        values = values.filter { !$0.key.hasPrefix(id.uuidString) }
    }
}

/// One live connection: a backend plus the thread it runs on. Every backend call is
/// serialised here, so a libssh2 session or curl handle is never used from two threads.
public final class RemoteConnection: @unchecked Sendable {
    public let target: ConnectionTarget
    private let backend: RemoteBackend
    private let queue: DispatchQueue
    private let cancelToken = CancelToken()
    public private(set) var isOpen = false
    public private(set) var capabilities: Capabilities = []
    public private(set) var protocolDescription = ""
    public private(set) var homePath = "/"
    public private(set) var hostKey: HostKeyInfo?
    public let id = UUID()

    public init(target: ConnectionTarget) {
        self.target = target
        self.backend = BackendFactory.make(target)
        self.queue = DispatchQueue(label: "easyftp.conn.\(target.label)", qos: .userInitiated)
    }

    /// Runs `body` on this connection's thread. Cancelling the Swift task cancels `token`.
    public func run<T: Sendable>(_ token: CancelToken? = nil, _ body: @escaping @Sendable (RemoteBackend, CancelToken) throws -> T) async throws -> T {
        let t = token ?? CancelToken()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                queue.async { [backend] in
                    do {
                        try t.check()
                        cont.resume(returning: try body(backend, t))
                    } catch {
                        cont.resume(throwing: error.asFTPError)
                    }
                }
            }
        } onCancel: {
            t.cancel()
        }
    }

    /// Connects, verifies the host key, and signs in, asking `prompter` for anything missing.
    public func connect(prompter: ConnectionPrompter?) async throws {
        let t = target
        let started = Date()
        Log.shared.info("connect", "Connecting", ["profile": .sensitive(t.label), "endpoint": .sensitive(t.endpoint),
                                                   "protocol": .plain(t.protocolKind.rawValue), "proxy": .plain(t.proxyCommand == nil ? "no" : "yes")])
        if let prompter, !(await prompter.approveLogin(label: t.label, endpoint: t.endpoint)) {
            Log.shared.notice("connect", "Sign-in not approved with Touch ID; nothing was sent", ["profile": .sensitive(t.label)])
            throw FTPError.loginNotApproved
        }
        do {
            let key = try await run(cancelToken) { b, c in try b.open(cancel: c) }
            hostKey = key
            if let key { try await verify(key, prompter: prompter) }
            try await signIn(prompter: prompter)
            let (caps, desc, home) = try await run { b, _ in (b.capabilities, b.protocolDescription, (try? b.home()) ?? "/") }
            capabilities = caps
            protocolDescription = desc
            homePath = home
            isOpen = true
            Log.shared.notice("connect", "Connected", ["profile": .sensitive(t.label), "protocol": .plain(desc),
                                                       "capabilities": .plain(caps.names.joined(separator: ",")),
                                                       "ms": .plain(String(Int(Date().timeIntervalSince(started) * 1000)))])
        } catch {
            Log.shared.error("connect", "Connection failed", error: error, ["profile": .sensitive(t.label), "endpoint": .sensitive(t.endpoint)])
            close()
            throw error.asFTPError
        }
    }

    private func verify(_ key: HostKeyInfo, prompter: ConnectionPrompter?) async throws {
        let verdict = TrustStore.shared.check(key)
        switch verdict {
        case .trusted:
            Log.shared.debug("trust", "Host key matches pinned key", ["endpoint": .sensitive(key.endpoint)])
        case .unknown:
            guard let prompter, await prompter.approveHostKey(key, verdict: verdict, label: target.label) else {
                throw FTPError.hostKeyUnknown(key)
            }
            try TrustStore.shared.trust(key)
        case .changed(let expected):
            Log.shared.fault("trust", "HOST KEY CHANGED — connection blocked", ["endpoint": .sensitive(key.endpoint),
                                                                               "expected": .plain(expected), "offered": .plain("\(key.keyType) \(key.fingerprint)")])
            guard let prompter, await prompter.approveHostKey(key, verdict: verdict, label: target.label) else {
                throw FTPError.hostKeyChanged(expected: expected, actual: key)
            }
            try TrustStore.shared.trust(key, replacing: true)
        }
    }

    private func signIn(prompter: ConnectionPrompter?) async throws {
        let t = target
        let id = t.profileID
        let awsProfile = t.protocolKind == .s3 ? t.awsProfile : nil
        let needsPassword = awsProfile == nil && (!t.protocolKind.isSSH || t.auth == .password || t.auth == .keyboardInteractive)
        if let name = awsProfile {
            try await AWSAuth.shared.signIn(profile: name, label: t.label, prompter: prompter, cancel: cancelToken)
        }
        var creds = Credentials()
        var passwordFromStore = false
        if needsPassword {
            if let p = SessionSecrets.shared.get(id, .password) ?? id.flatMap({ Keychain.get($0, kind: .password) }) {
                creds.password = p
                passwordFromStore = true
            } else if t.username == "anonymous" && !t.protocolKind.isSSH {
                creds.password = "easyftp@"
            } else {
                guard let a = await prompter?.askPassword(label: t.label, user: t.username, endpoint: t.endpoint, retry: false) else { throw FTPError.cancelled }
                creds.password = a.secret
                remember(a, .password)
            }
        }
        if t.protocolKind.isSSH && t.auth == .publicKey {
            creds.passphrase = SessionSecrets.shared.get(id, .passphrase) ?? id.flatMap { Keychain.get($0, kind: .passphrase) }
        }
        var attempts = 0
        while true {
            attempts += 1
            let c = creds
            do {
                try await run(cancelToken) { b, tok in try b.authenticate(c, cancel: tok) }
                return
            } catch FTPError.passphraseRequired(let path) {
                guard attempts <= 3, let a = await prompter?.askPassphrase(keyPath: path, retry: creds.passphrase != nil) else { throw FTPError.passphraseRequired(path) }
                creds.passphrase = a.secret
                remember(a, .passphrase)
            } catch FTPError.authenticationFailed(let m) {
                // Role keys refused (ended early, or the role changed): fetch new ones once.
                if let name = awsProfile, attempts == 1 {
                    AWSAuth.shared.forgetKeys(profile: name)
                    try await AWSAuth.shared.signIn(profile: name, label: t.label, prompter: prompter, cancel: cancelToken)
                    continue
                }
                // A stored password the server refuses: ask once for a new one. A password the
                // person just typed is not retried automatically.
                if needsPassword && passwordFromStore && attempts == 1, let prompter,
                   let a = await prompter.askPassword(label: t.label, user: t.username, endpoint: t.endpoint, retry: true) {
                    creds.password = a.secret
                    passwordFromStore = false
                    remember(a, .password)
                    // SSH keeps the session after a refusal; libcurl reconnects for FTP.
                    continue
                }
                throw FTPError.authenticationFailed(m)
            }
        }
    }

    private func remember(_ a: SecretAnswer, _ kind: Keychain.Kind) {
        SessionSecrets.shared.set(a.secret, target.profileID, kind)
        if a.remember, let id = target.profileID {
            do { try Keychain.set(a.secret, for: id, kind: kind) } catch {
                Log.shared.error("keychain", "Could not save to the Keychain", error: error)
            }
        }
    }

    /// Stops whatever is running and closes the connection.
    public func close() {
        cancelToken.cancel()
        isOpen = false
        queue.async { [backend] in backend.close() }
    }

    /// Cancels a blocking operation without waiting for the connection's queue.
    public func interrupt() { cancelToken.cancel() }
}

/// Connections for transfers, a few per host, reused while idle. Each job checks one out for
/// its whole life, so no two jobs ever share a working directory or a handle.
public actor ConnectionPool {
    public static let shared = ConnectionPool()

    private var idle: [UUID: [RemoteConnection]] = [:]
    private var waiting: [UUID: Int] = [:]

    public func checkout(_ target: ConnectionTarget, prompter: ConnectionPrompter?) async throws -> RemoteConnection {
        let key = target.profileID ?? UUID()
        if var list = idle[key], let c = list.popLast() {
            idle[key] = list
            if c.isOpen { return c }
        }
        let c = RemoteConnection(target: target)
        try await c.connect(prompter: prompter)
        return c
    }

    public func checkin(_ c: RemoteConnection, healthy: Bool) {
        guard healthy, c.isOpen, let key = c.target.profileID else { c.close(); return }
        var list = idle[key] ?? []
        list.append(c)
        if list.count > 2 { list.removeFirst().close() }
        idle[key] = list
    }

    /// Closes every idle connection for a profile (after editing it, or on sleep).
    public func drain(_ profileID: UUID? = nil) {
        for (k, list) in idle where profileID == nil || k == profileID {
            list.forEach { $0.close() }
            idle[k] = nil
        }
    }
}
