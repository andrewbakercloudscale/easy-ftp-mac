import CryptoKit
import CSSH2
import Foundation

public enum SSHLibrary {
    private static let once: Void = {
        let rc = libssh2_init(0)
        Log.shared.info("ssh", "libssh2 initialised", ["version": .plain(version), "rc": .plain(String(rc))])
    }()
    public static func initialize() { _ = once }
    public static var version: String { String(cString: libssh2_version(0)) }
}

/// SFTP and SCP over libssh2 (statically linked with OpenSSL). One instance is one SSH session.
///
/// SCP profiles copy with the legacy SCP protocol (`scp -t` / `scp -f` channels), not OpenSSH's
/// modern scp-over-SFTP, so "SCP" means SCP. When the server also offers SFTP it is used for
/// browsing, metadata and the final rename; with `scpOnly` there is no listing at all.
final class SSHBackend: RemoteBackend {
    let target: ConnectionTarget
    private var socket: SocketConnection?
    private var session: OpaquePointer?
    private var sftp: OpaquePointer?
    private(set) var hostKey: HostKeyInfo?
    private var sftpAvailable = false
    /// Set once the host has shown it cannot hash (no shell, no sha256sum/shasum).
    private var hashUnavailable = false

    static let ioTimeoutMs: Int = 30_000
    static let chunk = 256 * 1024

    init(target: ConnectionTarget) {
        self.target = target
        SSHLibrary.initialize()
    }

    deinit { close() }

    var isSCP: Bool { target.protocolKind == .scp }

    var capabilities: Capabilities {
        if isSCP {
            if target.scpOnly || !sftpAvailable { return [.read, .write] }
            // Legacy SCP cannot resume; SFTP supplies listing, stat, rename and delete.
            return [.list, .stat, .read, .write, .mkdir, .rename, .remove, .safeCommit, .setTimes, .chmod, .verifyHash]
        }
        return Capabilities.all
    }

    var protocolDescription: String {
        if isSCP { return target.scpOnly || !sftpAvailable ? "SCP (legacy, no SFTP)" : "SCP (legacy) + SFTP browsing" }
        return "SFTP"
    }

    // MARK: connect

    func open(cancel: CancelToken) throws -> HostKeyInfo? {
        let started = Date()
        let sock: SocketConnection
        if let p = target.proxyCommand {
            sock = try SocketConnection.proxy(command: p, cancel: cancel)
        } else {
            sock = try SocketConnection.tcp(host: target.host, port: target.port, timeout: 15, cancel: cancel)
        }
        socket = sock
        cancel.onCancel { [weak sock] in sock?.interrupt() }

        guard let s = cssh2_session_init() else { throw FTPError.local("libssh2 could not create a session.") }
        session = s
        libssh2_session_set_blocking(s, 1)
        libssh2_session_set_timeout(s, Self.ioTimeoutMs)
        // Modern algorithms first; libssh2 refuses anything it does not implement.
        libssh2_session_flag(s, LIBSSH2_FLAG_COMPRESS, 0)
        // Host key type: the one already pinned for this server first (so a trusted server is
        // never mistaken for a changed one), then ed25519 as OpenSSH prefers, so a first-contact
        // fingerprint matches ~/.ssh/known_hosts. ssh-rsa (SHA-1) stays a last resort.
        _ = libssh2_session_method_pref(s, LIBSSH2_METHOD_HOSTKEY, Self.hostKeyPreference(pinned: TrustStore.shared.pinnedKeyType(target.endpoint)))
        let rc = cssh2_session_handshake(s, sock.fd)
        if rc != 0 {
            try cancel.check()
            let detail = lastError()
            let proxyNote = sock.isProxy && !sock.proxyErrors.isEmpty ? " Proxy said: \(sock.proxyErrors.suffix(400))" : ""
            throw FTPError.connectionFailed("SSH handshake failed: \(detail).\(proxyNote)")
        }
        var len = 0
        var type: Int32 = 0
        guard let raw = libssh2_session_hostkey(s, &len, &type), len > 0 else {
            throw FTPError.connectionFailed("The server did not send a host key.")
        }
        let key = Data(bytes: raw, count: len)
        let digest = SHA256.hash(data: key)
        let b64 = Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
        let info = HostKeyInfo(endpoint: target.endpoint, keyType: Self.keyTypeName(type), fingerprint: "SHA256:" + b64)
        hostKey = info
        Log.shared.info("ssh", "Handshake complete", [
            "endpoint": .sensitive(target.endpoint), "via": .plain(sock.isProxy ? "proxy" : "tcp"),
            "keyType": .plain(info.keyType), "fingerprint": .plain(info.fingerprint),
            "ms": .plain(String(Int(Date().timeIntervalSince(started) * 1000))),
            "kex": .plain(method(LIBSSH2_METHOD_KEX)), "cipher": .plain(method(LIBSSH2_METHOD_CRYPT_CS)),
        ])
        return info
    }

    private func method(_ m: Int32) -> String {
        guard let s = session, let p = libssh2_session_methods(s, m) else { return "?" }
        return String(cString: p)
    }

    static func hostKeyPreference(pinned: String?) -> String {
        var order = ["ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "rsa-sha2-512", "rsa-sha2-256", "ssh-rsa"]
        if let p = pinned, let i = order.firstIndex(of: p) { order.remove(at: i); order.insert(p, at: 0) }
        return order.joined(separator: ",")
    }

    static func keyTypeName(_ t: Int32) -> String {
        switch t {
        case LIBSSH2_HOSTKEY_TYPE_RSA: return "ssh-rsa"
        case LIBSSH2_HOSTKEY_TYPE_DSS: return "ssh-dss"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_256: return "ecdsa-sha2-nistp256"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_384: return "ecdsa-sha2-nistp384"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_521: return "ecdsa-sha2-nistp521"
        case LIBSSH2_HOSTKEY_TYPE_ED25519: return "ssh-ed25519"
        default: return "unknown(\(t))"
        }
    }

    func authenticate(_ c: Credentials, cancel: CancelToken) throws {
        guard let s = session else { throw FTPError.connectionFailed("Not connected.") }
        let user = target.username
        let listPtr = libssh2_userauth_list(s, user, UInt32(user.utf8.count))
        if libssh2_userauth_authenticated(s) == 1 {
            Log.shared.notice("ssh", "Server accepted 'none' authentication")
            try startSFTP()
            return
        }
        let offered = listPtr.map { String(cString: $0) } ?? ""
        let methods = Set(offered.split(separator: ",").map(String.init))
        Log.shared.info("ssh", "Authenticating", ["user": .sensitive(user), "method": .plain(target.auth.rawValue), "serverOffers": .plain(offered)])

        var failures: [String] = []
        switch target.auth {
        case .password, .keyboardInteractive:
            guard let pw = c.password else { throw FTPError.authenticationFailed("A password is needed.") }
            if target.auth == .password && methods.contains("password") {
                if cssh2_userauth_password(s, user, pw) == 0 { break }
                failures.append("password: \(lastError())")
            }
            if !authed && methods.contains("keyboard-interactive") {
                if cssh2_userauth_kbdint(s, user, pw) == 0 { break }
                failures.append("keyboard-interactive: \(lastError())")
            }
            if !authed && !methods.contains("password") && !methods.contains("keyboard-interactive") {
                throw FTPError.noAuthMethod("The server does not accept passwords. It offers: \(offered).")
            }
        case .publicKey:
            guard methods.contains("publickey") else { throw FTPError.noAuthMethod("The server does not accept keys. It offers: \(offered).") }
            if target.identityFiles.isEmpty { throw FTPError.authenticationFailed("No private key file was found to offer.") }
            for path in target.identityFiles {
                try cancel.check()
                guard FileManager.default.isReadableFile(atPath: path) else { failures.append("\((path as NSString).lastPathComponent): not readable"); continue }
                if SSHKeyFile.isEncrypted(path) && (c.passphrase ?? "").isEmpty {
                    throw FTPError.passphraseRequired(path)
                }
                let pub = FileManager.default.fileExists(atPath: path + ".pub") ? path + ".pub" : nil
                let rc = cssh2_userauth_publickey_fromfile(s, user, pub, path, c.passphrase ?? "")
                if rc == 0 { Log.shared.info("ssh", "Key accepted", ["key": .sensitive((path as NSString).lastPathComponent)]); break }
                failures.append("\((path as NSString).lastPathComponent): \(lastError())")
            }
        case .agent:
            guard methods.contains("publickey") else { throw FTPError.noAuthMethod("The server does not accept keys. It offers: \(offered).") }
            try agentAuth(s, user: user, failures: &failures)
        }
        guard authed else {
            Log.shared.warning("ssh", "Authentication failed", ["user": .sensitive(user), "attempts": .plain(failures.joined(separator: "; "))])
            throw FTPError.authenticationFailed(failures.isEmpty ? "The server refused the sign-in." : failures.joined(separator: "; "))
        }
        Log.shared.notice("ssh", "Signed in", ["user": .sensitive(user), "endpoint": .sensitive(target.endpoint)])
        try startSFTP()
    }

    private var authed: Bool { session.map { libssh2_userauth_authenticated($0) == 1 } ?? false }

    private func agentAuth(_ s: OpaquePointer, user: String, failures: inout [String]) throws {
        guard let agent = libssh2_agent_init(s) else { throw FTPError.authenticationFailed("Could not start the SSH agent client.") }
        defer { libssh2_agent_disconnect(agent); libssh2_agent_free(agent) }
        guard libssh2_agent_connect(agent) == 0 else {
            throw FTPError.authenticationFailed("No SSH agent is running (SSH_AUTH_SOCK). Add your key with ssh-add, or choose Key file.")
        }
        guard libssh2_agent_list_identities(agent) == 0 else { throw FTPError.authenticationFailed("The SSH agent did not list its keys.") }
        var prev: UnsafeMutablePointer<libssh2_agent_publickey>?
        var ident: UnsafeMutablePointer<libssh2_agent_publickey>?
        var count = 0
        while libssh2_agent_get_identity(agent, &ident, prev) == 0, let id = ident {
            count += 1
            if libssh2_agent_userauth(agent, user, id) == 0 { return }
            let comment = id.pointee.comment.map { String(cString: $0) } ?? "key \(count)"
            failures.append("agent \(comment): refused")
            prev = id
        }
        if count == 0 { failures.append("the SSH agent holds no keys") }
    }

    private func startSFTP() throws {
        guard let s = session else { return }
        if target.scpOnly { sftpAvailable = false; return }
        if let f = libssh2_sftp_init(s) {
            sftp = f
            sftpAvailable = true
            Log.shared.debug("ssh", "SFTP subsystem started")
        } else {
            sftpAvailable = false
            if !isSCP { throw FTPError.unsupported("The server has no SFTP subsystem (\(lastError())). Create an SCP profile with 'SCP only' instead.") }
            Log.shared.notice("ssh", "No SFTP on this server; SCP profile continues without browsing")
        }
    }

    // MARK: SFTP operations

    private func requireSFTP(_ what: String) throws -> OpaquePointer {
        guard let f = sftp else { throw FTPError.unsupported("\(what) needs SFTP, which this \(isSCP ? "SCP-only " : "")connection does not have.") }
        return f
    }

    func home() throws -> String {
        guard sftp != nil else { return "/" }
        return try realpath(".")
    }

    func realpath(_ p: String) throws -> String {
        let f = try requireSFTP("Resolving a path")
        var buf = [CChar](repeating: 0, count: 4096)
        let n = cssh2_sftp_realpath(f, p, &buf, UInt32(buf.count))
        guard n > 0 else { throw sftpError("resolve \(p)") }
        return String(cString: buf)
    }

    func list(_ path: String, cancel: CancelToken) throws -> [DirectoryEntry] {
        let f = try requireSFTP("Listing folders")
        guard RemotePath.isSafePath(path) else { throw FTPError.invalidPath(path) }
        guard let h = cssh2_sftp_open(f, path, 0, 0, LIBSSH2_SFTP_OPENDIR) else { throw sftpError("open folder \(path)") }
        defer { _ = cssh2_sftp_close(h) }
        var out: [DirectoryEntry] = []
        var name = [CChar](repeating: 0, count: 2048)
        var long = [CChar](repeating: 0, count: 4096)
        var skipped = 0
        while true {
            try cancel.check()
            var a = LIBSSH2_SFTP_ATTRIBUTES()
            let n = libssh2_sftp_readdir_ex(h, &name, name.count, &long, long.count, &a)
            if n == 0 { break }
            if n < 0 { throw sftpError("read folder \(path)") }
            let nm = String(decoding: name.prefix(Int(n)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if nm == "." || nm == ".." { continue }
            guard RemotePath.isSafeName(nm) else { skipped += 1; continue }
            var e = entry(nm, RemotePath.join(path, nm), a)
            if e.kind == .symlink {
                var t = LIBSSH2_SFTP_ATTRIBUTES()
                if cssh2_sftp_stat(f, e.path, &t) == 0 { e.targetIsDirectory = cssh2_attr_is_dir(t.permissions) != 0 }
            }
            out.append(e)
            if out.count > 200_000 { throw FTPError.unsupported("The folder has more than 200,000 entries.") }
        }
        if skipped > 0 { Log.shared.warning("sftp", "Skipped entries with unsafe names", ["count": .plain(String(skipped)), "folder": .sensitive(path)]) }
        return out
    }

    private func entry(_ name: String, _ path: String, _ a: LIBSSH2_SFTP_ATTRIBUTES) -> DirectoryEntry {
        let hasPerm = a.flags & UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS) != 0
        let kind: EntryKind = !hasPerm ? .file : cssh2_attr_is_dir(a.permissions) != 0 ? .directory
            : cssh2_attr_is_link(a.permissions) != 0 ? .symlink : cssh2_attr_is_reg(a.permissions) != 0 ? .file : .other
        let size: Int64? = a.flags & UInt(LIBSSH2_SFTP_ATTR_SIZE) != 0 ? Int64(exactly: a.filesize) : nil
        let mtime: Date? = a.flags & UInt(LIBSSH2_SFTP_ATTR_ACMODTIME) != 0 ? Date(timeIntervalSince1970: TimeInterval(a.mtime)) : nil
        let perms = hasPerm ? permissionString(UInt32(a.permissions & 0o777), kind: kind) : nil
        return DirectoryEntry(name: name, path: path, kind: kind, size: kind == .directory ? nil : size, modified: mtime, permissions: perms)
    }

    func stat(_ path: String) throws -> DirectoryEntry {
        guard RemotePath.isSafePath(path) else { throw FTPError.invalidPath(path) }
        let f = try requireSFTP("Checking files")
        var a = LIBSSH2_SFTP_ATTRIBUTES()
        guard cssh2_sftp_lstat(f, path, &a) == 0 else { throw sftpError("check \(path)") }
        var e = entry(RemotePath.name(path), path, a)
        if e.kind == .symlink {
            var t = LIBSSH2_SFTP_ATTRIBUTES()
            if cssh2_sftp_stat(f, path, &t) == 0 { e.targetIsDirectory = cssh2_attr_is_dir(t.permissions) != 0 }
        }
        return e
    }

    func read(_ path: String, offset: Int64, cancel: CancelToken, sink: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard RemotePath.isSafePath(path) else { throw FTPError.invalidPath(path) }
        if isSCP { return try scpRead(path, cancel: cancel, sink: sink) }
        let f = try requireSFTP("Downloading")
        guard let h = cssh2_sftp_open(f, path, UInt(LIBSSH2_FXF_READ), 0, LIBSSH2_SFTP_OPENFILE) else { throw sftpError("open \(path)") }
        defer { _ = cssh2_sftp_close(h) }
        if offset > 0 { libssh2_sftp_seek64(h, UInt64(offset)) }
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.chunk, alignment: 16)
        defer { buf.deallocate() }
        while true {
            try cancel.check()
            let n = libssh2_sftp_read(h, buf.baseAddress!.assumingMemoryBound(to: CChar.self), Self.chunk)
            if n == 0 { break }
            if n < 0 { try cancel.check(); throw sftpError("read \(path)", transientIfSocket: true) }
            try sink(UnsafeRawBufferPointer(rebasing: buf[0..<n]))
        }
    }

    func write(_ path: String, offset: Int64, size: Int64?, mtime: Date?, cancel: CancelToken,
               source: (UnsafeMutableRawBufferPointer) throws -> Int) throws {
        guard RemotePath.isSafePath(path) else { throw FTPError.invalidPath(path) }
        if isSCP {
            guard offset == 0 else { throw FTPError.unsupported("Legacy SCP cannot resume.") }
            guard let size else { throw FTPError.unsupported("SCP needs the file size up front.") }
            return try scpWrite(path, size: size, mtime: mtime, cancel: cancel, source: source)
        }
        let f = try requireSFTP("Uploading")
        let flags = UInt(LIBSSH2_FXF_WRITE | LIBSSH2_FXF_CREAT) | (offset == 0 ? UInt(LIBSSH2_FXF_TRUNC) : 0)
        guard let h = cssh2_sftp_open(f, path, flags, 0o644, LIBSSH2_SFTP_OPENFILE) else { throw sftpError("create \(path)") }
        var closed = false
        defer { if !closed { _ = cssh2_sftp_close(h) } }
        if offset > 0 { libssh2_sftp_seek64(h, UInt64(offset)) }
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.chunk, alignment: 16)
        defer { buf.deallocate() }
        while true {
            try cancel.check()
            let n = try source(buf)
            if n == 0 { break }
            var done = 0
            while done < n {
                try cancel.check()
                let w = libssh2_sftp_write(h, buf.baseAddress!.advanced(by: done).assumingMemoryBound(to: CChar.self), n - done)
                if w < 0 { try cancel.check(); throw sftpError("write \(path)", transientIfSocket: true) }
                done += w
            }
        }
        closed = true
        // Closing flushes; an error here means the server did not keep the data.
        if cssh2_sftp_close(h) != 0 { throw sftpError("finish writing \(path)", transientIfSocket: true) }
    }

    func mkdir(_ path: String) throws {
        guard RemotePath.isSafePath(path) else { throw FTPError.invalidPath(path) }
        let f = try requireSFTP("Creating folders")
        guard cssh2_sftp_mkdir(f, path, 0o755) == 0 else { throw sftpError("create folder \(path)") }
    }

    func rename(_ from: String, _ to: String) throws {
        guard RemotePath.isSafePath(from), RemotePath.isSafePath(to) else { throw FTPError.invalidPath(to) }
        let f = try requireSFTP("Renaming")
        let flags = Int(LIBSSH2_SFTP_RENAME_ATOMIC | LIBSSH2_SFTP_RENAME_NATIVE)
        guard cssh2_sftp_rename(f, from, to, flags) == 0 else { throw sftpError("rename \(from)") }
    }

    func remove(_ path: String, isDirectory: Bool) throws {
        guard RemotePath.isSafePath(path), path != "/" else { throw FTPError.invalidPath(path) }
        let f = try requireSFTP("Deleting")
        let rc = isDirectory ? cssh2_sftp_rmdir(f, path) : cssh2_sftp_unlink(f, path)
        guard rc == 0 else { throw sftpError("delete \(path)") }
    }

    func setModified(_ path: String, date: Date) throws {
        guard let f = sftp else { return }
        var a = LIBSSH2_SFTP_ATTRIBUTES()
        a.flags = UInt(LIBSSH2_SFTP_ATTR_ACMODTIME)
        a.mtime = UInt(max(0, date.timeIntervalSince1970))
        a.atime = a.mtime
        if cssh2_sftp_setstat(f, path, &a) != 0 { throw sftpError("set the date on \(path)") }
    }

    func setPermissions(_ path: String, mode: UInt32) throws {
        guard let f = sftp else { throw FTPError.unsupported("Changing permissions needs SFTP, and this server only offers SCP.") }
        guard mode <= 0o777 else { throw FTPError.invalidPath("Permissions must be between 000 and 777.") }
        var cur = LIBSSH2_SFTP_ATTRIBUTES()
        var special: UInt32 = 0
        if cssh2_sftp_stat(f, path, &cur) == 0, cur.flags & UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS) != 0 {
            special = UInt32(cur.permissions) & 0o7000
        }
        var a = LIBSSH2_SFTP_ATTRIBUTES()
        a.flags = UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS)
        a.permissions = UInt(special | mode)
        if cssh2_sftp_setstat(f, path, &a) != 0 { throw sftpError("change permissions on \(path)") }
        Log.shared.info("sftp", "Permissions changed", ["path": .sensitive(path), "mode": .plain(String(mode, radix: 8))])
    }

    // MARK: checksums

    /// Runs `sha256sum` (falling back to `shasum -a 256`) on the host in an exec channel.
    /// Any failure (restricted shell, no tool, odd output) gives nil, and the caller falls back
    /// to the size check; after the first such failure the host is not asked again.
    func remoteSHA256(_ path: String, size: Int64?, cancel: CancelToken) -> String? {
        guard !hashUnavailable, !target.scpOnly, let s = session else { return nil }
        let q = Self.shellQuote(path)
        let cmd = "sha256sum -- \(q) 2>/dev/null || shasum -a 256 -- \(q) 2>/dev/null"
        guard let ch = cssh2_channel_open_session(s) else { hashUnavailable = true; return nil }
        defer { libssh2_channel_free(ch) }
        guard cssh2_channel_exec(ch, cmd) == 0 else {
            hashUnavailable = true
            Log.shared.info("sftp", "Host refused a command; SHA-256 checks off for this session", [:])
            return nil
        }
        // No stdin: a ForceCommand such as internal-sftp would otherwise wait on it forever.
        libssh2_channel_send_eof(ch)
        // Hashing reads the whole file on the host: allow 30 s plus 1 s per 25 MB, and read
        // without blocking so Cancel stops the wait at once.
        let deadline = Date().addingTimeInterval(30 + Double((size ?? 0) / 25_000_000))
        var out = Data()
        var buf = [CChar](repeating: 0, count: 4096)
        var timedOut = false
        libssh2_session_set_blocking(s, 0)
        while out.count < 16_384 {
            if cancel.isCancelled { libssh2_session_set_blocking(s, 1); return nil }
            let n = cssh2_channel_read(ch, &buf, buf.count)
            if n == Int(LIBSSH2_ERROR_EAGAIN) {
                if Date() > deadline { timedOut = true; break }
                usleep(20_000)
                continue
            }
            if n <= 0 { break }
            buf.withUnsafeBytes { out.append(contentsOf: $0.prefix(n)) }
        }
        libssh2_session_set_blocking(s, 1)
        if timedOut {
            // Slow storage is not a missing tool: the next file is still hashed.
            Log.shared.warning("sftp", "Host took too long to hash; checked by size", ["bytes": .plain(String(size ?? 0))])
            return nil
        }
        libssh2_channel_wait_closed(ch)
        let status = libssh2_channel_get_exit_status(ch)
        guard status == 0, let text = String(data: out, encoding: .utf8), let hex = Self.parseDigest(text) else {
            // 127: no such command (with `||`, neither tool). Status 1 can just mean this file
            // was unreadable, so the host is asked again next time.
            if status == 127 { hashUnavailable = true }
            Log.shared.info("sftp", "No SHA-256 from the host", ["status": .plain(String(status))])
            return nil
        }
        return hex
    }

    // MARK: commands

    /// Runs `command` in an exec channel (no terminal, no stdin). Reads without blocking so
    /// Cancel stops the wait at once; the caller then closes the connection, which ends the
    /// channel on the host.
    func execute(_ command: String, cancel: CancelToken, output: (Data) -> Void) throws -> CommandExit {
        guard let s = session else { throw FTPError.connectionLost("Not connected.") }
        if target.scpOnly { throw FTPError.unsupported("This host allows file copies only, not commands.") }
        guard let ch = cssh2_channel_open_session(s) else {
            throw FTPError.unsupported("The host would not open a channel for a command.")
        }
        // A command left running (Stop, or a lost connection) is not waited for: freeing its
        // channel blocking would wait for the command to end. The caller closes the session.
        var finished = false
        defer {
            if !finished { libssh2_session_set_blocking(s, 0) }
            libssh2_channel_free(ch)
            libssh2_session_set_blocking(s, 1)
        }
        guard cssh2_channel_exec(ch, command) == 0 else {
            finished = true
            throw FTPError.unsupported("The host refused to run commands for this account (it may allow file transfer only).")
        }
        libssh2_channel_send_eof(ch)
        var buf = [CChar](repeating: 0, count: 32 * 1024)
        libssh2_session_set_blocking(s, 0)
        func drain(_ stderr: Bool) throws -> Int {
            let n = stderr ? cssh2_channel_read_stderr(ch, &buf, buf.count) : cssh2_channel_read(ch, &buf, buf.count)
            if n > 0 { buf.withUnsafeBytes { output(Data($0.prefix(n))) } }
            else if n < 0 && n != Int(LIBSSH2_ERROR_EAGAIN) { throw sftpError("read the command's output") }
            return n
        }
        while true {
            try cancel.check()
            let a = try drain(false)
            let b = try drain(true)
            if a <= 0 && b <= 0 {
                if libssh2_channel_eof(ch) != 0 { break }
                usleep(15_000)
            }
        }
        while try drain(false) > 0 {}
        while try drain(true) > 0 {}
        libssh2_session_set_blocking(s, 1)
        finished = true
        libssh2_channel_close(ch)
        libssh2_channel_wait_closed(ch)
        var sig: UnsafeMutablePointer<CChar>?
        var sigLen = 0
        libssh2_channel_get_exit_signal(ch, &sig, &sigLen, nil, nil, nil, nil)
        var signal: String?
        if let sig {
            signal = String(cString: sig)
            libssh2_free(s, sig)
        }
        if signal?.isEmpty == true { signal = nil }
        let status = libssh2_channel_get_exit_status(ch)
        return CommandExit(status: signal == nil ? status : nil, signal: signal)
    }

    /// The digest from `sha256sum`/`shasum` output. A leading backslash marks an escaped file name.
    static func parseDigest(_ text: String) -> String? {
        var t = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if t.hasPrefix("\\") { t = t.dropFirst() }
        let hex = t.prefix { !$0.isWhitespace }.lowercased()
        guard hex.count == 64, hex.allSatisfy({ $0.isHexDigit }) else { return nil }
        return hex
    }

    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: legacy SCP

    private func scpRead(_ path: String, cancel: CancelToken, sink: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard let s = session else { throw FTPError.connectionLost("Not connected.") }
        var st = libssh2_struct_stat()
        guard let ch = libssh2_scp_recv2(s, path, &st) else { throw scpError("download \(path)") }
        defer { libssh2_channel_free(ch) }
        let total = Int64(st.st_size)
        var got: Int64 = 0
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.chunk, alignment: 16)
        defer { buf.deallocate() }
        while got < total {
            try cancel.check()
            let want = Int(min(Int64(Self.chunk), total - got))
            let n = cssh2_channel_read(ch, buf.baseAddress!.assumingMemoryBound(to: CChar.self), want)
            if n < 0 { try cancel.check(); throw FTPError.connectionLost("SCP read failed: \(lastError()).") }
            if n == 0 { throw FTPError.connectionLost("SCP stream ended early at \(got) of \(total) bytes.") }
            try sink(UnsafeRawBufferPointer(rebasing: buf[0..<n]))
            got += Int64(n)
        }
    }

    private func scpWrite(_ path: String, size: Int64, mtime: Date?, cancel: CancelToken,
                          source: (UnsafeMutableRawBufferPointer) throws -> Int) throws {
        guard let s = session else { throw FTPError.connectionLost("Not connected.") }
        let t = Int(mtime?.timeIntervalSince1970 ?? 0)
        guard let ch = libssh2_scp_send64(s, path, 0o644, size, t, t) else { throw scpError("upload \(path)") }
        defer { libssh2_channel_free(ch) }
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.chunk, alignment: 16)
        defer { buf.deallocate() }
        var sent: Int64 = 0
        while true {
            try cancel.check()
            let n = try source(buf)
            if n == 0 { break }
            var done = 0
            while done < n {
                let w = cssh2_channel_write(ch, buf.baseAddress!.advanced(by: done).assumingMemoryBound(to: CChar.self), n - done)
                if w < 0 { try cancel.check(); throw FTPError.connectionLost("SCP write failed: \(lastError()).") }
                done += w
            }
            sent += Int64(n)
        }
        guard sent == size else { throw FTPError.verificationFailed("The source gave \(sent) bytes, expected \(size).") }
        // The SCP protocol ends each file with a zero byte from the sender; without it the
        // remote scp sees end-of-stream instead of "done" and exits with status 1.
        var zero: CChar = 0
        if cssh2_channel_write(ch, &zero, 1) != 1 { throw FTPError.connectionLost("SCP did not accept the end-of-file marker: \(lastError()).") }
        libssh2_channel_send_eof(ch)
        libssh2_channel_wait_eof(ch)
        libssh2_channel_wait_closed(ch)
        let status = libssh2_channel_get_exit_status(ch)
        if status != 0 { throw FTPError.protocolError(code: Int(status), message: "The remote scp reported an error.") }
    }

    private func scpError(_ action: String) -> FTPError {
        let msg = lastError()
        let low = msg.lowercased()
        if low.contains("no such file") { return .notFound("Could not \(action): \(msg)") }
        if low.contains("permission denied") { return .permissionDenied("Could not \(action): \(msg)") }
        if low.contains("not a regular file") { return .unsupported("Could not \(action): it is not a regular file (SCP-only servers cannot copy folders in this version).") }
        return .protocolError(code: Int(session.map { libssh2_session_last_errno($0) } ?? -1), message: "Could not \(action): \(msg)")
    }

    // MARK: errors

    private func lastError() -> String {
        guard let s = session else { return "no session" }
        var msg: UnsafeMutablePointer<CChar>?
        var len: Int32 = 0
        let code = libssh2_session_last_error(s, &msg, &len, 0)
        let text = msg.map { String(cString: $0) } ?? "unknown error"
        return "\(text) [\(code)]"
    }

    private func sftpError(_ action: String, transientIfSocket: Bool = false) -> FTPError {
        guard let s = session else { return .connectionLost("Could not \(action): not connected.") }
        let code = libssh2_session_last_errno(s)
        if code == LIBSSH2_ERROR_SFTP_PROTOCOL, let f = sftp {
            let fx = libssh2_sftp_last_error(f)
            let m = "Could not \(action)."
            switch fx {
            case LIBSSH2_FX_NO_SUCH_FILE, LIBSSH2_FX_NO_SUCH_PATH: return .notFound(m)
            case LIBSSH2_FX_PERMISSION_DENIED, LIBSSH2_FX_WRITE_PROTECT: return .permissionDenied(m)
            case LIBSSH2_FX_FILE_ALREADY_EXISTS: return .alreadyExists(m)
            case LIBSSH2_FX_NO_SPACE_ON_FILESYSTEM, LIBSSH2_FX_QUOTA_EXCEEDED: return .diskFull(m + " The server is out of space.")
            case LIBSSH2_FX_DIR_NOT_EMPTY: return .notEmpty(m)
            case LIBSSH2_FX_OP_UNSUPPORTED: return .unsupported(m)
            case LIBSSH2_FX_NOT_A_DIRECTORY: return .invalidPath(m + " It is not a folder.")
            case LIBSSH2_FX_FAILURE:
                // OpenSSH answers a rename onto an existing file, or rmdir of a non-empty folder, with plain FAILURE.
                return .protocolError(code: Int(fx), message: m + " The server refused (generic failure).")
            default: return .protocolError(code: Int(fx), message: m)
            }
        }
        if code == LIBSSH2_ERROR_TIMEOUT { return .timeout("Could not \(action): the server stopped answering.") }
        if code == LIBSSH2_ERROR_SOCKET_SEND || code == LIBSSH2_ERROR_SOCKET_RECV || code == LIBSSH2_ERROR_SOCKET_DISCONNECT || code == LIBSSH2_ERROR_SOCKET_TIMEOUT {
            return .connectionLost("Could not \(action): \(lastError()).")
        }
        return transientIfSocket && code == LIBSSH2_ERROR_CHANNEL_CLOSED ? .connectionLost("Could not \(action): channel closed.")
            : .protocolError(code: Int(code), message: "Could not \(action): \(lastError()).")
    }

    func close() {
        if let f = sftp { libssh2_sftp_shutdown(f); sftp = nil }
        if let s = session {
            _ = cssh2_session_disconnect(s, "Easy FTP closing")
            libssh2_session_free(s)
            session = nil
        }
        socket?.close()
        socket = nil
    }
}

/// Reads just enough of a private key file to know whether it needs a passphrase.
public enum SSHKeyFile {
    public static func isEncrypted(_ path: String) -> Bool {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
        if text.contains("ENCRYPTED") { return true } // PEM: Proc-Type 4,ENCRYPTED or BEGIN ENCRYPTED PRIVATE KEY
        guard text.contains("BEGIN OPENSSH PRIVATE KEY") else { return false }
        let body = text.components(separatedBy: .newlines).filter { !$0.hasPrefix("-----") }.joined()
        guard let d = Data(base64Encoded: body) else { return false }
        let magic = Array("openssh-key-v1\0".utf8)
        guard d.count > magic.count + 4, Array(d.prefix(magic.count)) == magic else { return false }
        let b = [UInt8](d)
        var i = magic.count
        let len = Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3])
        i += 4
        guard len > 0, i + len <= b.count else { return false }
        let cipher = String(decoding: b[i..<(i + len)], as: UTF8.self)
        return cipher != "none"
    }
}
