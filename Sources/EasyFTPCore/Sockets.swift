import Darwin
import Foundation

/// A connected stream socket for libssh2: either TCP, or one end of a socketpair whose other end
/// is a ProxyCommand's stdin/stdout.
final class SocketConnection: @unchecked Sendable {
    let fd: Int32
    private var proxyPID: pid_t = 0
    private var stderrFD: Int32 = -1
    private var stderrText = ""
    private let lock = NSLock()
    private var closed = false

    private init(fd: Int32) {
        self.fd = fd
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Resolves and connects with a timeout, trying every address (IPv6 and IPv4).
    static func tcp(host: String, port: Int, timeout: TimeInterval, cancel: CancelToken) throws -> SocketConnection {
        var hints = addrinfo(ai_flags: AI_ADDRCONFIG, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM,
                             ai_protocol: IPPROTO_TCP, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(host, String(port), &hints, &res)
        guard rc == 0, let first = res else {
            throw FTPError.connectionFailed("Could not find \(host): \(String(cString: gai_strerror(rc))).")
        }
        defer { freeaddrinfo(first) }
        var lastError = "no addresses"
        var ai: UnsafeMutablePointer<addrinfo>? = first
        while let a = ai {
            try cancel.check()
            let s = socket(a.pointee.ai_family, a.pointee.ai_socktype, a.pointee.ai_protocol)
            if s >= 0 {
                let flags = fcntl(s, F_GETFL, 0)
                _ = fcntl(s, F_SETFL, flags | O_NONBLOCK)
                var ok = Darwin.connect(s, a.pointee.ai_addr, a.pointee.ai_addrlen) == 0
                if !ok && errno == EINPROGRESS {
                    var p = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
                    let deadline = Date().addingTimeInterval(timeout)
                    while !ok {
                        if cancel.isCancelled { Darwin.close(s); throw FTPError.cancelled }
                        let left = deadline.timeIntervalSinceNow
                        if left <= 0 { lastError = "timed out after \(Int(timeout))s"; break }
                        let n = poll(&p, 1, Int32(min(left, 0.25) * 1000))
                        if n > 0 {
                            var err: Int32 = 0
                            var len = socklen_t(MemoryLayout<Int32>.size)
                            getsockopt(s, SOL_SOCKET, SO_ERROR, &err, &len)
                            if err == 0 { ok = true } else { lastError = String(cString: strerror(err)); break }
                        } else if n < 0 && errno != EINTR {
                            lastError = String(cString: strerror(errno)); break
                        }
                    }
                } else if !ok {
                    lastError = String(cString: strerror(errno))
                }
                if ok {
                    _ = fcntl(s, F_SETFL, flags)
                    var on: Int32 = 1
                    setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
                    setsockopt(s, SOL_SOCKET, SO_KEEPALIVE, &on, socklen_t(MemoryLayout<Int32>.size))
                    return SocketConnection(fd: s)
                }
                Darwin.close(s)
            }
            ai = a.pointee.ai_next
        }
        throw FTPError.connectionFailed("Could not connect to \(host) port \(port): \(lastError).")
    }

    /// Runs a trusted ProxyCommand with `/bin/sh -c`, exactly as ssh does, and talks to it over a
    /// socketpair. The command comes from the user's own ~/.ssh/config alias, never from a server.
    static func proxy(command: String, cancel: CancelToken) throws -> SocketConnection {
        var pair: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw FTPError.connectionFailed("Could not create a socket for the proxy: \(String(cString: strerror(errno))).")
        }
        var errPipe: [Int32] = [0, 0]
        guard pipe(&errPipe) == 0 else {
            Darwin.close(pair[0]); Darwin.close(pair[1])
            throw FTPError.connectionFailed("Could not create a pipe for the proxy.")
        }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, pair[1], 0)
        posix_spawn_file_actions_adddup2(&actions, pair[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)
        posix_spawn_file_actions_addclose(&actions, pair[0])
        posix_spawn_file_actions_addclose(&actions, errPipe[0])
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Its own process group, so cancelling can stop the whole proxy pipeline.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)
        var env = ProcessInfo.processInfo.environment
        // GUI apps get a minimal PATH; tunnels like cloudflared usually live in Homebrew.
        let extra = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let path = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        env["PATH"] = (path + extra.filter { !path.contains($0) }).joined(separator: ":")
        let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { envp.forEach { free($0) } }
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sh"), strdup("-c"), strdup(command), nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, "/bin/sh", &actions, &attr, argv, envp)
        Darwin.close(pair[1])
        Darwin.close(errPipe[1])
        guard rc == 0 else {
            Darwin.close(pair[0]); Darwin.close(errPipe[0])
            throw FTPError.connectionFailed("Could not start the alias's ProxyCommand: \(String(cString: strerror(rc))).")
        }
        let c = SocketConnection(fd: pair[0])
        c.proxyPID = pid
        c.stderrFD = errPipe[0]
        c.drainStderr()
        Log.shared.debug("ssh", "Started ProxyCommand", ["pid": .plain(String(pid)), "command": .sensitive(command)])
        return c
    }

    /// What the proxy printed on stderr, for error messages (cloudflared explains itself there).
    var proxyErrors: String {
        lock.lock(); defer { lock.unlock() }
        return stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isProxy: Bool { proxyPID != 0 }

    private func drainStderr() {
        let fd = stderrFD
        Thread.detachNewThread { [weak self] in
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n <= 0 { break }
                let s = String(decoding: buf[0..<n], as: UTF8.self)
                guard let self else { break }
                self.lock.lock()
                self.stderrText += s
                if self.stderrText.count > 8000 { self.stderrText = String(self.stderrText.suffix(8000)) }
                self.lock.unlock()
                for line in s.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                    Log.shared.debug("proxy", "stderr", ["line": .sensitive(String(line))])
                }
            }
            Darwin.close(fd)
        }
    }

    /// Breaks any blocking read or write on the socket, from any thread.
    func interrupt() {
        shutdown(fd, SHUT_RDWR)
    }

    func close() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        lock.unlock()
        shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
        if proxyPID != 0 {
            let pid = proxyPID
            kill(-pid, SIGTERM)
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                var status: Int32 = 0
                if waitpid(pid, &status, WNOHANG) == 0 { kill(-pid, SIGKILL); waitpid(pid, &status, 0) }
            }
        }
    }

    deinit { close() }
}
