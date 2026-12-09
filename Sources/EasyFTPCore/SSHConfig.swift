import Foundation

/// Reads the parts of ~/.ssh/config Easy FTP uses for a "trusted alias": HostName, Port, User,
/// IdentityFile, ProxyCommand. Follows OpenSSH's rule that the first value seen for a key wins,
/// across every Host block that matches. Host-key options (StrictHostKeyChecking,
/// UserKnownHostsFile) are deliberately ignored: Easy FTP always verifies keys itself.
public struct SSHConfig: Sendable {
    public struct Resolved: Sendable, Equatable {
        public var alias: String
        public var hostName: String
        public var port: Int?
        public var user: String?
        public var identityFiles: [String]
        public var proxyCommand: String?
        public var proxyJump: String?
    }

    struct Block {
        var patterns: [String]
        var options: [(String, String)]
    }

    var blocks: [Block]

    public static var defaultPath: String { NSHomeDirectory() + "/.ssh/config" }

    public init(path: String = SSHConfig.defaultPath) {
        var b: [Block] = []
        Self.parse(file: path, into: &b, depth: 0)
        blocks = b
    }

    init(text: String) {
        var b: [Block] = []
        Self.parse(text: text, base: NSHomeDirectory() + "/.ssh", into: &b, depth: 0)
        blocks = b
    }

    /// Concrete aliases (no wildcards), for the profile editor's picker.
    public var aliases: [String] {
        var seen = Set<String>()
        return blocks.flatMap { $0.patterns }.filter { p in
            !p.contains("*") && !p.contains("?") && !p.hasPrefix("!") && seen.insert(p).inserted
        }
    }

    public func resolve(_ alias: String) -> Resolved? {
        var opts: [String: String] = [:]
        var ids: [String] = []
        var matched = false
        for b in blocks where Self.matches(alias, b.patterns) {
            matched = true
            for (k, v) in b.options {
                let key = k.lowercased()
                if key == "identityfile" { ids.append(v); continue }
                if opts[key] == nil { opts[key] = v }
            }
        }
        guard matched else { return nil }
        let host = opts["hostname"].map { $0.replacingOccurrences(of: "%h", with: alias) } ?? alias
        let user = opts["user"]
        let port = opts["port"].flatMap(Int.init)
        func expand(_ s: String) -> String {
            var out = s
            if out.hasPrefix("~/") { out = NSHomeDirectory() + out.dropFirst(1) }
            out = out.replacingOccurrences(of: "%d", with: NSHomeDirectory())
            out = out.replacingOccurrences(of: "%h", with: host)
            out = out.replacingOccurrences(of: "%r", with: user ?? NSUserName())
            out = out.replacingOccurrences(of: "%p", with: String(port ?? 22))
            return out
        }
        var proxy = opts["proxycommand"]
        if proxy?.lowercased() == "none" { proxy = nil }
        var jump = opts["proxyjump"]
        if jump?.lowercased() == "none" { jump = nil }
        return Resolved(alias: alias, hostName: host, port: port, user: user,
                        identityFiles: ids.map(expand), proxyCommand: proxy, proxyJump: jump)
    }

    /// True when a value is safe to splice into a ProxyCommand that runs under /bin/sh.
    /// The same rule OpenSSH 9.6 adopted after CVE-2023-51385: a host or user name holding
    /// shell metacharacters is refused rather than quoted.
    public static func isSafeToken(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 255, !s.hasPrefix("-") else { return false }
        return s.unicodeScalars.allSatisfy { c in
            (c.value < 128 && (CharacterSet.alphanumerics.contains(c))) || "._:@[]-".unicodeScalars.contains(c)
        }
    }

    /// The ProxyCommand that does what `ProxyJump hops` does: the system's own ssh connects
    /// through every hop but the last (`-J`), then opens a plain stream (`-W`) from the last hop
    /// to the target. The hops are read with your ssh config, so they can be aliases with their
    /// own keys and users; their host keys are checked by ssh against known_hosts, and BatchMode
    /// makes an unknown or changed hop key fail rather than wait for a prompt nobody sees.
    /// Easy FTP still verifies the target's own key itself. Nil when a hop holds anything that
    /// is not a plain host, user@host or host:port.
    public static func proxyCommand(forJump hops: String) -> String? {
        let list = hops.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard !list.isEmpty, list.count <= 8 else { return nil }
        for h in list {
            // ssh:// URIs are accepted by ssh but not here: keep the command to plain tokens.
            guard isSafeToken(h), !h.contains("//") else { return nil }
        }
        var last = list[list.count - 1]
        let via = list.dropLast().joined(separator: ",")
        var cmd = "ssh -o BatchMode=yes"
        if !via.isEmpty { cmd += " -J " + via }
        // ssh's destination takes no ":port" (only -J does), so the last hop's port goes in -p.
        if let i = last.lastIndex(of: ":"), !last.contains("["), last.filter({ $0 == ":" }).count == 1 {
            let port = last[last.index(after: i)...]
            guard let p = Int(port), (1...65535).contains(p) else { return nil }
            cmd += " -p \(p)"
            last = String(last[..<i])
        }
        return cmd + " -W %h:%p " + last
    }

    /// Expands a ProxyCommand's tokens the way ssh does: %h host, %p port, %r user, %% percent.
    public static func expandProxy(_ cmd: String, host: String, port: Int, user: String) -> String {
        var out = ""
        var it = cmd.makeIterator()
        while let c = it.next() {
            guard c == "%" else { out.append(c); continue }
            switch it.next() {
            case "h": out += host
            case "p": out += String(port)
            case "r": out += user
            case "n": out += host
            case "%": out += "%"
            case let x?: out += "%" + String(x)
            case nil: out += "%"
            }
        }
        return out
    }

    static func matches(_ host: String, _ patterns: [String]) -> Bool {
        var positive = false
        for p in patterns {
            if p.hasPrefix("!") {
                if fnmatch(String(p.dropFirst()), host, 0) == 0 { return false }
            } else if fnmatch(p, host, 0) == 0 {
                positive = true
            }
        }
        return positive
    }

    static func parse(file: String, into blocks: inout [Block], depth: Int) {
        guard depth < 8, let text = try? String(contentsOfFile: file, encoding: .utf8) else { return }
        parse(text: text, base: (file as NSString).deletingLastPathComponent, into: &blocks, depth: depth)
    }

    static func parse(text: String, base: String, into blocks: inout [Block], depth: Int) {
        // Options before the first Host line apply to every host.
        if blocks.isEmpty { blocks.append(Block(patterns: ["*"], options: [])) }
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let (key, value) = split(line)
            guard !key.isEmpty else { continue }
            switch key.lowercased() {
            case "host":
                blocks.append(Block(patterns: value.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init), options: []))
            case "match":
                // Match blocks need evaluation we do not do; skip their options safely.
                blocks.append(Block(patterns: ["!*"], options: []))
            case "include":
                for pat in value.split(separator: " ") {
                    var p = String(pat)
                    if p.hasPrefix("~/") { p = NSHomeDirectory() + p.dropFirst(1) }
                    if !p.hasPrefix("/") { p = NSHomeDirectory() + "/.ssh/" + p }
                    for f in glob(p) { parse(file: f, into: &blocks, depth: depth + 1) }
                }
            default:
                blocks[blocks.count - 1].options.append((key, unquote(value)))
            }
        }
    }

    static func split(_ line: String) -> (String, String) {
        // "Key value", "Key=value" or "Key = value".
        guard let r = line.rangeOfCharacter(from: CharacterSet(charactersIn: " \t=")) else { return (line, "") }
        let key = String(line[..<r.lowerBound])
        var rest = line[r.lowerBound...].drop { $0 == " " || $0 == "\t" }
        if rest.first == "=" { rest = rest.dropFirst().drop { $0 == " " || $0 == "\t" } }
        return (key, String(rest).trimmingCharacters(in: .whitespaces))
    }

    static func unquote(_ s: String) -> String {
        if s.count >= 2, s.hasPrefix("\""), s.hasSuffix("\"") { return String(s.dropFirst().dropLast()) }
        return s
    }

    static func glob(_ pattern: String) -> [String] {
        var g = glob_t()
        defer { globfree(&g) }
        guard Darwin.glob(pattern, 0, nil, &g) == 0 else { return [] }
        return (0..<Int(g.gl_pathc)).compactMap { g.gl_pathv[$0].flatMap { String(cString: $0) } }
    }
}
