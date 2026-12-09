import Foundation

/// A port forward kept with a saved SSH host and run by the system's own `ssh`.
public struct SSHTunnel: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable, CaseIterable, Identifiable {
        /// A port on this Mac reaches a host and port as seen from the server (`ssh -L`).
        case local
        /// A port on the server reaches a host and port as seen from this Mac (`ssh -R`).
        case remote
        /// A SOCKS proxy on this Mac whose traffic leaves from the server (`ssh -D`).
        case socks

        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .local: "Mac port → through host"
            case .remote: "Host port → to this Mac"
            case .socks: "SOCKS proxy through host"
            }
        }
    }

    public var id: UUID
    public var name: String
    public var kind: Kind
    /// The port that listens: on this Mac (local, SOCKS) or on the server (remote).
    public var listenPort: Int
    /// Where connections go. Unused for SOCKS.
    public var targetHost: String
    public var targetPort: Int
    /// Start it whenever a tab connects to this host.
    public var startOnConnect: Bool

    public init(id: UUID = UUID(), name: String = "", kind: Kind = .local, listenPort: Int = 8080,
                targetHost: String = "localhost", targetPort: Int = 80, startOnConnect: Bool = false) {
        self.id = id
        self.name = name
        self.kind = kind
        self.listenPort = listenPort
        self.targetHost = targetHost
        self.targetPort = targetPort
        self.startOnConnect = startOnConnect
    }

    public var displayName: String { name.trimmingCharacters(in: .whitespaces).isEmpty ? summary : name }

    /// "localhost:8080 → db:5432", in the direction the traffic goes.
    public var summary: String {
        switch kind {
        case .local: "Mac localhost:\(listenPort) → \(targetHost):\(targetPort)"
        case .remote: "Host localhost:\(listenPort) → \(targetHost):\(targetPort) from this Mac"
        case .socks: "SOCKS on Mac localhost:\(listenPort)"
        }
    }

    /// A host name, IPv4 address, or bracketed IPv6 address; nothing a forward spec could misread.
    public static func isValidHost(_ h: String) -> Bool {
        guard !h.isEmpty, h.count <= 253, !h.hasPrefix("-") else { return false }
        if h.hasPrefix("[") {
            return h.range(of: "^\\[[0-9A-Fa-f:.]+\\]$", options: .regularExpression) != nil
        }
        return h.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil
    }

    public func validationError() -> String? {
        if name.count > 60 { return "Keep the name to 60 characters." }
        if !(1...65535).contains(listenPort) { return "The listening port must be between 1 and 65535." }
        if kind != .socks {
            if !Self.isValidHost(targetHost) { return "Enter a host name or IP address to forward to (IPv6 in [brackets])." }
            if !(1...65535).contains(targetPort) { return "The destination port must be between 1 and 65535." }
        }
        return nil
    }

    /// The forward options for `ssh`. Ports on this Mac listen on 127.0.0.1 only, never the network.
    public var forwardArguments: [String] {
        switch kind {
        case .local: ["-L", "127.0.0.1:\(listenPort):\(targetHost):\(targetPort)"]
        case .remote: ["-R", "\(listenPort):\(targetHost):\(targetPort)"]
        case .socks: ["-D", "127.0.0.1:\(listenPort)"]
        }
    }
}

/// A shell command kept with a saved SSH host, such as restarting a service or tailing a log.
public struct SavedCommand: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var name: String
    public var command: String
    /// Change to the folder open on the host first.
    public var runInFolder: Bool

    public init(id: UUID = UUID(), name: String = "", command: String = "", runInFolder: Bool = false) {
        self.id = id
        self.name = name
        self.command = command
        self.runInFolder = runInFolder
    }

    public var displayName: String {
        let n = name.trimmingCharacters(in: .whitespaces)
        if !n.isEmpty { return n }
        return command.split(separator: "\n").first.map(String.init) ?? "Command"
    }

    public static let maxLength = 8_000

    public func validationError() -> String? {
        if command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a command." }
        if command.utf8.count > Self.maxLength { return "Keep the command under 8,000 characters." }
        if command.contains("\0") { return "The command holds a NUL character." }
        if name.count > 60 { return "Keep the name to 60 characters." }
        return nil
    }

    /// What is sent to the host's shell. A folder that cannot be entered stops the command
    /// before it runs anywhere else.
    public func script(folder: String?) -> String {
        guard runInFolder, let f = folder, !f.isEmpty else { return command }
        return "cd \(SSHCommandLine.quote(f)) || exit 1\n" + command
    }
}

/// What a command run on a host ended with.
public struct CommandExit: Sendable, Equatable {
    /// The exit status, when the command ended normally.
    public var status: Int32?
    /// The signal name (TERM, KILL…), when it was killed.
    public var signal: String?
    public init(status: Int32?, signal: String? = nil) {
        self.status = status
        self.signal = signal
    }
    public var succeeded: Bool { status == 0 && signal == nil }
}

/// Command lines for the system's `ssh`: Open in Terminal and tunnels.
public enum SSHCommandLine {
    public static let ssh = "/usr/bin/ssh"

    /// Single-quotes for /bin/sh (and bash, zsh, fish): nothing inside is expanded.
    public static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The options that pick user, port and key, followed by the destination. An SSH alias is
    /// passed as itself so ssh applies everything in ~/.ssh/config (ProxyJump included).
    public static func destination(_ p: HostProfile, config: SSHConfig? = nil) throws -> [String] {
        guard p.protocolKind.isSSH else { throw FTPError.unsupported("\(p.protocolKind.short) hosts have no shell.") }
        var args: [String] = []
        let user = p.username.trimmingCharacters(in: .whitespaces)
        if !user.isEmpty {
            guard SSHConfig.isSafeToken(user) else { throw FTPError.invalidPath("The user name holds characters ssh would misread.") }
            args += ["-l", user]
        }
        if p.auth == .publicKey, let k = p.keyPath, !k.isEmpty {
            let path = (k as NSString).expandingTildeInPath
            guard !path.contains("\n") else { throw FTPError.invalidPath("The key path holds a line break.") }
            args += ["-i", path]
        }
        if let alias = p.sshAlias, !alias.isEmpty {
            guard SSHConfig.isSafeToken(alias) else { throw FTPError.invalidPath("The SSH alias holds characters that are not allowed in a host name.") }
            // The alias's own Port wins, as when Easy FTP connects; otherwise the profile's.
            let cfgPort = (config ?? SSHConfig()).resolve(alias)?.port
            if cfgPort == nil && p.port != 22 { args += ["-p", String(p.port)] }
            return args + [alias]
        }
        let host = p.host.trimmingCharacters(in: .whitespaces)
        guard SSHConfig.isSafeToken(host), !host.contains("@") else { throw FTPError.invalidPath("The host name holds characters ssh would misread.") }
        if p.port != 22 { args += ["-p", String(p.port)] }
        return args + [host]
    }

    /// The shell script Terminal runs: it removes itself, then signs in with ssh and opens a
    /// login shell in `folder`. Every value is quoted, so nothing in a path can run as code.
    public static func terminalScript(_ p: HostProfile, folder: String?, config: SSHConfig? = nil) throws -> String {
        var args = try destination(p, config: config)
        if let f = folder, !f.isEmpty {
            guard f.hasPrefix("/"), RemotePath.isSafePath(f), !RemotePath.hasControlBreak(f) else {
                throw FTPError.invalidPath("The host folder holds characters that cannot be passed to a shell.")
            }
            args.insert("-t", at: 0)
            // `exec $SHELL -l` replaces the cd's shell with the user's own login shell.
            args.append("cd \(quote(f)) && exec \"$SHELL\" -l")
        }
        let line = ([ssh] + args).map(quote).joined(separator: " ")
        return "#!/bin/sh\n# Opened by CloudScale Easy FTP. This file deletes itself.\nrm -f \"$0\"\nexec \(line)\n"
    }

    /// The arguments for a tunnel. `askpass` says a secret will come from SSH_ASKPASS; without
    /// one ssh runs in batch mode, so it fails rather than waiting for a prompt nobody sees.
    /// Host keys are checked against ~/.ssh/known_hosts and an unknown key is refused.
    public static func tunnelArguments(_ p: HostProfile, _ t: SSHTunnel, askpass: Bool, config: SSHConfig? = nil) throws -> [String] {
        if let e = t.validationError() { throw FTPError.invalidPath(e) }
        var args = ["-N", "-T",
                    "-o", "ExitOnForwardFailure=yes",
                    "-o", "ServerAliveInterval=30",
                    "-o", "ServerAliveCountMax=3",
                    "-o", "ConnectTimeout=15",
                    "-o", "StrictHostKeyChecking=yes",
                    "-o", "NumberOfPasswordPrompts=1",
                    "-o", "BatchMode=\(askpass ? "no" : "yes")"]
        if p.auth == .password || p.auth == .keyboardInteractive {
            args += ["-o", "PreferredAuthentications=keyboard-interactive,password"]
        }
        args += t.forwardArguments
        return args + (try destination(p, config: config))
    }

    /// A plain-English reason from ssh's error output.
    public static func explainFailure(_ stderr: String, tunnel t: SSHTunnel) -> String {
        let s = stderr.lowercased()
        if s.contains("remote host identification has changed") {
            return "The host's key is not the one in ~/.ssh/known_hosts. Check with whoever runs the server before trusting the new key."
        }
        if s.contains("host key verification failed") || s.contains("no matching host key") {
            return "This host's key is not in ~/.ssh/known_hosts yet. Use SSH → Open in Terminal once and answer yes, then start the tunnel again."
        }
        if s.contains("permission denied") || s.contains("too many authentication failures") {
            return "The host refused the sign-in. Check the password or key in the host's settings."
        }
        if s.contains("could not resolve hostname") { return "This Mac could not find the host by name." }
        if s.contains("connection refused") { return "The host refused the connection on its SSH port." }
        if s.contains("timed out") { return "The host did not answer in time." }
        if s.contains("remote port forwarding failed") {
            return "The host would not open port \(t.listenPort): it is in use there, or forwarding is turned off in its sshd_config."
        }
        if s.contains("address already in use") || s.contains("cannot listen to port") || s.contains("could not request local forwarding") {
            return "Port \(t.listenPort) on this Mac is already in use."
        }
        if s.contains("administratively prohibited") || s.contains("forwarding disabled") {
            return "The host does not allow port forwarding (AllowTcpForwarding in its sshd_config)."
        }
        let last = stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty && !$0.lowercased().hasPrefix("warning: permanently added") }
        return last.map { String($0.prefix(300)) } ?? "ssh stopped without saying why."
    }
}

/// Hands one secret to the system's ssh without a terminal: a private folder holds the secret
/// and a script ssh runs as SSH_ASKPASS, which prints it once and deletes it. Nothing goes on a
/// command line, where other processes could read it.
public enum SSHAskpass {
    public static func prepare(_ secret: String) throws -> (dir: URL, environment: [String: String]) {
        var template = Array((NSTemporaryDirectory() + "easyftp-askpass.XXXXXX").utf8CString)
        guard let p = mkdtemp(&template) else { throw FTPError.local("Could not make a private folder for the sign-in.") }
        let dir = URL(fileURLWithPath: String(cString: p), isDirectory: true)
        let fm = FileManager.default
        let secretFile = dir.appendingPathComponent("secret"), script = dir.appendingPathComponent("askpass")
        guard fm.createFile(atPath: secretFile.path, contents: Data(secret.utf8), attributes: [.posixPermissions: 0o600]),
              fm.createFile(atPath: script.path,
                            contents: Data("#!/bin/sh\nf=\"$EASYFTP_SECRET_FILE\"\n[ -f \"$f\" ] || exit 1\ncat \"$f\"\nrm -f \"$f\"\n".utf8),
                            attributes: [.posixPermissions: 0o700]) else {
            try? fm.removeItem(at: dir)
            throw FTPError.local("Could not prepare the sign-in.")
        }
        return (dir, ["SSH_ASKPASS": script.path, "SSH_ASKPASS_REQUIRE": "force",
                      "EASYFTP_SECRET_FILE": secretFile.path, "DISPLAY": ProcessInfo.processInfo.environment["DISPLAY"] ?? ":0"])
    }
}
