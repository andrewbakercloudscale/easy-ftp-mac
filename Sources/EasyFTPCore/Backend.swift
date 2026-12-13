import Foundation

/// A flag another thread can set to stop I/O promptly. Backends check it between chunks, and
/// `onCancel` lets them break a blocking socket call (by shutting the socket down).
public final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    private var handlers: [() -> Void] = []

    public init() {}

    public var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return flag
    }

    public func cancel() {
        lock.lock()
        guard !flag else { lock.unlock(); return }
        flag = true
        let h = handlers
        handlers = []
        lock.unlock()
        h.forEach { $0() }
    }

    public func onCancel(_ f: @escaping () -> Void) {
        lock.lock()
        if flag { lock.unlock(); f(); return }
        handlers.append(f)
        lock.unlock()
    }

    public func check() throws {
        if isCancelled { throw FTPError.cancelled }
    }
}

/// Where to connect, after profile and SSH alias are resolved.
public struct ConnectionTarget: Sendable {
    public var host: String
    public var port: Int
    public var username: String
    public var protocolKind: ProtocolKind
    public var auth: AuthMethod
    /// Private keys to offer, in order.
    public var identityFiles: [String]
    /// A trusted ProxyCommand from the user's SSH alias, already expanded.
    public var proxyCommand: String?
    public var scpOnly: Bool
    public var customCAPath: String?
    public var profileID: UUID?
    public var label: String
    /// S3: the signing region. WebDAV: unused.
    public var region: String?
    /// S3: the AWS profile that supplies the keys, instead of username and password.
    public var awsProfile: String?
    /// The profile's host folder, for HTTP services whose root is not "/" (Nextcloud's
    /// /remote.php/dav/files/<user>, for one).
    public var startPath: String?

    public var endpoint: String { "\(host):\(port)" }

    public init(host: String, port: Int, username: String, protocolKind: ProtocolKind, auth: AuthMethod = .password,
                identityFiles: [String] = [], proxyCommand: String? = nil, scpOnly: Bool = false,
                customCAPath: String? = nil, profileID: UUID? = nil, label: String = "") {
        self.host = host
        self.port = port
        self.username = username
        self.protocolKind = protocolKind
        self.auth = auth
        self.identityFiles = identityFiles
        self.proxyCommand = proxyCommand
        self.scpOnly = scpOnly
        self.customCAPath = customCAPath
        self.profileID = profileID
        self.label = label
    }

    /// Resolves a profile (and its SSH alias, if any) into a target.
    public static func from(_ p: HostProfile, config: SSHConfig? = nil) throws -> ConnectionTarget {
        var host = p.host, port = p.port, user = p.username
        var ids: [String] = p.keyPath.map { [$0] } ?? []
        var proxy: String?
        if let alias = p.sshAlias, !alias.isEmpty, p.protocolKind.isSSH {
            guard SSHConfig.isSafeToken(alias) else {
                throw FTPError.invalidPath("The SSH alias holds characters that are not allowed in a host name.")
            }
            let cfg = config ?? SSHConfig()
            guard let r = cfg.resolve(alias) else {
                throw FTPError.connectionFailed("The SSH alias '\(alias)' is not in ~/.ssh/config.")
            }
            // ssh uses whichever of ProxyCommand and ProxyJump it reads first; a ProxyCommand
            // here wins, and a ProxyJump becomes the equivalent `ssh -W` command.
            var proxyTemplate = r.proxyCommand
            if proxyTemplate == nil, let jump = r.proxyJump {
                guard let pc = SSHConfig.proxyCommand(forJump: jump) else {
                    throw FTPError.invalidPath("The alias '\(alias)' has a ProxyJump Easy FTP cannot use: each hop must be a plain host, user@host or host:port.")
                }
                proxyTemplate = pc
            }
            host = r.hostName
            if let rp = r.port { port = rp }
            if user.isEmpty { user = r.user ?? NSUserName() }
            if ids.isEmpty { ids = r.identityFiles }
            if let pc = proxyTemplate {
                // The command runs under /bin/sh: never splice in a name that could break out of it.
                guard SSHConfig.isSafeToken(host), SSHConfig.isSafeToken(user) else {
                    throw FTPError.invalidPath("The host or user name holds characters that are not allowed with a ProxyCommand.")
                }
                proxy = SSHConfig.expandProxy(pc, host: host, port: port, user: user)
            }
        }
        if user.isEmpty && p.protocolKind.isSSH { user = NSUserName() }
        if ids.isEmpty && p.protocolKind.isSSH && p.auth == .publicKey {
            ids = ["id_ed25519", "id_ecdsa", "id_rsa"].map { NSHomeDirectory() + "/.ssh/" + $0 }
                .filter { FileManager.default.fileExists(atPath: $0) }
        }
        var t = ConnectionTarget(host: host, port: port, username: user, protocolKind: p.protocolKind, auth: p.auth,
                                 identityFiles: ids, proxyCommand: proxy, scpOnly: p.scpOnly,
                                 customCAPath: p.customCAPath, profileID: p.id, label: p.displayName)
        t.region = p.region
        if p.protocolKind == .s3, let a = p.awsProfile, !a.isEmpty {
            t.awsProfile = a
            t.username = ""
            // No region typed and none in the host name: the AWS profile's own.
            if (p.region ?? "").isEmpty && S3Backend.regionInHost(host) == nil { t.region = AWSConfig().profile(a)?.region }
        }
        t.startPath = p.remoteStart
        return t
    }
}

/// Secrets for one connection attempt. Held in memory only for as long as the attempt.
public struct Credentials: Sendable {
    public var password: String?
    public var passphrase: String?
    public init(password: String? = nil, passphrase: String? = nil) {
        self.password = password
        self.passphrase = passphrase
    }
}

/// The operations a protocol adapter offers. Blocking: every call runs on the owning
/// `RemoteConnection`'s own thread, never the main thread, and never two at once.
public protocol RemoteBackend: AnyObject {
    var capabilities: Capabilities { get }
    /// "SFTP", "SCP (legacy)", "FTPS (explicit TLS)"…, for the UI and logs.
    var protocolDescription: String { get }

    /// Network connection and handshake. SSH returns the server's host key for the caller to
    /// verify before any credentials are sent; FTP(S) returns nil (TLS is validated in here).
    func open(cancel: CancelToken) throws -> HostKeyInfo?
    func authenticate(_ c: Credentials, cancel: CancelToken) throws
    func home() throws -> String
    func list(_ path: String, cancel: CancelToken) throws -> [DirectoryEntry]
    /// Throws `.notFound` when nothing is there.
    func stat(_ path: String) throws -> DirectoryEntry
    /// Streams the file from `offset` into `sink`.
    func read(_ path: String, offset: Int64, cancel: CancelToken, sink: (UnsafeRawBufferPointer) throws -> Void) throws
    /// Streams from `source` (which returns 0 at end) into the file, starting at `offset`
    /// (0 creates or truncates). `size` is the total the source will provide, when known.
    func write(_ path: String, offset: Int64, size: Int64?, mtime: Date?, cancel: CancelToken,
               source: (UnsafeMutableRawBufferPointer) throws -> Int) throws
    func mkdir(_ path: String) throws
    /// Fails if `to` exists on servers that refuse to overwrite; the engine handles that.
    func rename(_ from: String, _ to: String) throws
    func remove(_ path: String, isDirectory: Bool) throws
    func setModified(_ path: String, date: Date) throws
    /// Sets the nine rwx bits of `path` (0o000...0o777). Special bits (setuid, setgid,
    /// sticky) are kept where the protocol can read them.
    func setPermissions(_ path: String, mode: UInt32) throws
    /// The server's own SHA-256 of `path` (lowercase hex), or nil when it cannot compute one.
    /// Only SSH can: it runs `sha256sum` (or `shasum -a 256`) on the host.
    func remoteSHA256(_ path: String, size: Int64?, cancel: CancelToken) -> String?
    /// Runs a shell command on the host without a terminal, passing each piece of output
    /// (stdout and stderr, in arrival order) to `output` as it comes. Only SSH can.
    func execute(_ command: String, cancel: CancelToken, output: (Data) -> Void) throws -> CommandExit
    func close()
}

public extension RemoteBackend {
    func remoteSHA256(_ path: String, size: Int64?, cancel: CancelToken) -> String? { nil }

    func execute(_ command: String, cancel: CancelToken, output: (Data) -> Void) throws -> CommandExit {
        throw FTPError.unsupported("Only SSH hosts can run commands.")
    }

    func setPermissions(_ path: String, mode: UInt32) throws {
        throw FTPError.unsupported("This server does not let Easy FTP change permissions.")
    }

    func exists(_ path: String) throws -> DirectoryEntry? {
        do { return try stat(path) } catch FTPError.notFound { return nil }
    }
}

public enum BackendFactory {
    public static func make(_ t: ConnectionTarget) -> RemoteBackend {
        switch t.protocolKind {
        case .sftp, .scp: return SSHBackend(target: t)
        case .ftp, .ftpsExplicit, .ftpsImplicit: return CurlFTPBackend(target: t)
        case .s3: return S3Backend(target: t)
        case .webdav: return WebDAVBackend(target: t)
        }
    }
}
