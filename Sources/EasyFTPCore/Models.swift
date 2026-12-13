import Foundation

public enum ProtocolKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case sftp, scp, ftpsExplicit, ftpsImplicit, ftp, s3, webdav

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .sftp: return "SFTP"
        case .scp: return "SCP"
        case .ftpsExplicit: return "FTPS (explicit)"
        case .ftpsImplicit: return "FTPS (implicit)"
        case .ftp: return "FTP (unencrypted)"
        case .s3: return "S3 (AWS, B2, R2, Wasabi, MinIO…)"
        case .webdav: return "WebDAV (HTTPS)"
        }
    }

    public var short: String {
        switch self {
        case .sftp: return "SFTP"
        case .scp: return "SCP"
        case .ftpsExplicit, .ftpsImplicit: return "FTPS"
        case .ftp: return "FTP"
        case .s3: return "S3"
        case .webdav: return "WebDAV"
        }
    }

    public var defaultPort: Int {
        switch self {
        case .sftp, .scp: return 22
        case .ftpsExplicit, .ftp: return 21
        case .ftpsImplicit: return 990
        case .s3, .webdav: return 443
        }
    }

    public var isSSH: Bool { self == .sftp || self == .scp }
    /// Object and web storage over HTTPS.
    public var isCloud: Bool { self == .s3 || self == .webdav }
    public var isFTP: Bool { self == .ftp || self == .ftpsExplicit || self == .ftpsImplicit }
    public var isEncrypted: Bool { self != .ftp }
}

public enum AuthMethod: String, Codable, Sendable, CaseIterable, Identifiable {
    case password, publicKey, agent, keyboardInteractive
    public var id: String { rawValue }
    public var name: String {
        switch self {
        case .password: return "Password"
        case .publicKey: return "Key file"
        case .agent: return "SSH agent"
        case .keyboardInteractive: return "Keyboard-interactive"
        }
    }
}

/// The colours a workspace can wear. Named rather than free RGB so tints stay readable in light
/// and dark mode and with increased contrast.
public enum WorkspaceColor: String, Codable, Sendable, CaseIterable, Identifiable {
    // Listed in hue order: this is the order the colour picker shows. New colours are added
    // by name, so profiles saved with the original ten still decode.
    case none
    case red, crimson, rose, coral, orange, amber, brown, gold, yellow
    case olive, lime, green, forest, mint, teal, aqua, cyan, sky
    case blue, navy, indigo, purple, lavender, plum, magenta, pink, graphite
    public var id: String { rawValue }
    public var name: String { rawValue == "none" ? "None" : rawValue.capitalized }
}

/// A saved host. Secrets are never stored here: passwords and passphrases live in the
/// Keychain, keyed by the profile's id, and key files are referenced by path only.
/// A folder bookmarked in one session (host profile), shown in that pane's favourites bar.
public struct FavoriteFolder: Codable, Sendable, Hashable, Identifiable {
    public enum Side: String, Codable, Sendable { case local, remote }
    public var id: UUID
    public var side: Side
    public var path: String
    public var name: String

    public init(id: UUID = UUID(), side: Side, path: String, name: String? = nil) {
        self.id = id
        self.side = side
        self.path = path
        self.name = name ?? FavoriteFolder.defaultName(for: path)
    }

    public static func defaultName(for path: String) -> String {
        let n = (path as NSString).lastPathComponent
        return n.isEmpty || n == "/" ? "/" : n
    }
}

extension HostProfile {
    /// The most favourites one session keeps, per side.
    public static let maxFavoritesPerSide = 50

    public func favorites(on side: FavoriteFolder.Side) -> [FavoriteFolder] {
        (favorites ?? []).filter { $0.side == side }
    }

    public func isFavorite(_ path: String, on side: FavoriteFolder.Side) -> Bool {
        (favorites ?? []).contains { $0.side == side && $0.path == path }
    }

    /// Adds the folder, or removes it when it is already a favourite. Returns true when it was added.
    /// Unsafe remote paths and anything past the per-side limit are refused (returns false, unchanged).
    @discardableResult
    public mutating func toggleFavorite(_ path: String, on side: FavoriteFolder.Side) -> Bool {
        var list = favorites ?? []
        if let i = list.firstIndex(where: { $0.side == side && $0.path == path }) {
            list.remove(at: i)
            favorites = list
            return false
        }
        guard !path.isEmpty, FavoriteFolder.isAcceptable(path, side: side),
              favorites(on: side).count < Self.maxFavoritesPerSide else { return false }
        list.append(FavoriteFolder(side: side, path: path))
        favorites = list
        return true
    }

    public mutating func renameFavorite(_ id: UUID, to name: String) {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !RemotePath.hasControlBreak(t), var list = favorites,
              let i = list.firstIndex(where: { $0.id == id }) else { return }
        list[i].name = String(t.prefix(60))
        favorites = list
    }

    public mutating func removeFavorite(_ id: UUID) {
        favorites?.removeAll { $0.id == id }
    }

    /// Moves a favourite one place left (-1) or right (+1) among those on its side.
    public mutating func moveFavorite(_ id: UUID, by offset: Int) {
        guard var list = favorites, let i = list.firstIndex(where: { $0.id == id }) else { return }
        let side = list[i].side
        let sameSide = list.indices.filter { list[$0].side == side }
        guard let pos = sameSide.firstIndex(of: i) else { return }
        let target = pos + offset
        guard sameSide.indices.contains(target) else { return }
        list.swapAt(i, sameSide[target])
        favorites = list
    }
}

extension FavoriteFolder {
    /// Absolute, no control characters; remote paths must also pass the usual path safety rules.
    public static func isAcceptable(_ path: String, side: Side) -> Bool {
        guard path.hasPrefix("/"), !RemotePath.hasControlBreak(path), path.utf8.count <= 4096 else { return false }
        return side == .local || RemotePath.isSafePath(path)
    }
}

public struct HostProfile: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var label: String
    public var host: String
    public var port: Int
    public var username: String
    public var protocolKind: ProtocolKind
    public var auth: AuthMethod
    public var keyPath: String?
    public var localStart: String?
    public var remoteStart: String?
    public var color: WorkspaceColor
    /// A short, high-contrast label such as PROD. Shown as text, so no meaning relies on colour.
    public var environmentLabel: String?
    /// A Host from ~/.ssh/config to take HostName, Port, User, IdentityFile and ProxyCommand from.
    /// Trusted because the user chose it; its ProxyCommand is run as written.
    public var sshAlias: String?
    /// SCP profiles only: the server has no SFTP, so browse by typed paths and copy with legacy SCP.
    public var scpOnly: Bool
    /// Plain FTP only: the user has acknowledged that credentials and files travel unencrypted.
    public var plainFTPAcknowledged: Bool
    /// FTPS only: an extra CA certificate (PEM) to trust, for servers signed by a private CA.
    /// Chain and hostname are still validated.
    public var customCAPath: String?
    /// Keep the local pane in step with the remote one relative to the start folders (Easy FTP 1's
    /// "directory synchronisation").
    public var linkedNavigation: Bool
    public var notes: String
    public var lastUsed: Date?
    public var created: Date
    /// Bookmarked folders for this session, on either side, in the order the user keeps them.
    /// Optional so profiles saved before favourites existed still load.
    public var favorites: [FavoriteFolder]?
    /// S3 only: the signing region, e.g. eu-west-1. Empty means us-east-1 (or "auto" for R2).
    public var region: String?
    /// S3 only: sign in with this profile from ~/.aws/config (IAM Identity Center, credential_process
    /// or keys in the AWS files) instead of a key ID and secret. Empty: chosen but no profile picked.
    public var awsProfile: String?
    /// SSH only: port forwards run with the system's ssh (Tunnels…).
    public var tunnels: [SSHTunnel]?
    /// SSH only: commands kept for this host (Run Command…).
    public var commands: [SavedCommand]?

    public init(id: UUID = UUID(), label: String = "", host: String = "", port: Int? = nil, username: String = "",
                protocolKind: ProtocolKind = .sftp, auth: AuthMethod = .password, keyPath: String? = nil,
                localStart: String? = nil, remoteStart: String? = nil, color: WorkspaceColor = .blue,
                environmentLabel: String? = nil, sshAlias: String? = nil, scpOnly: Bool = false,
                plainFTPAcknowledged: Bool = false, customCAPath: String? = nil, linkedNavigation: Bool = false,
                notes: String = "") {
        self.id = id
        self.label = label
        self.host = host
        self.port = port ?? protocolKind.defaultPort
        self.username = username
        self.protocolKind = protocolKind
        self.auth = auth
        self.keyPath = keyPath
        self.localStart = localStart
        self.remoteStart = remoteStart
        self.color = color
        self.environmentLabel = environmentLabel
        self.sshAlias = sshAlias
        self.scpOnly = scpOnly
        self.plainFTPAcknowledged = plainFTPAcknowledged
        self.customCAPath = customCAPath
        self.linkedNavigation = linkedNavigation
        self.notes = notes
        self.created = Date()
    }

    public var displayName: String { label.isEmpty ? (sshAlias ?? host) : label }

    /// What is wrong with this profile, or nil when it can be used.
    public func validationError() -> String? {
        if sshAlias?.isEmpty ?? true {
            if host.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter a host name." }
            if host.rangeOfCharacter(from: CharacterSet(charactersIn: " /\\@\n\r\t")) != nil { return "The host name contains characters a host name cannot have." }
        }
        if !(1...65535).contains(port) { return "The port must be between 1 and 65535." }
        let usesAWSProfile = protocolKind == .s3 && awsProfile != nil
        if usesAWSProfile && !AWSConfig.isProfileName(awsProfile ?? "") { return "Choose an AWS profile." }
        if protocolKind == .s3 && !usesAWSProfile && username.isEmpty { return "Enter the access key ID." }
        if protocolKind == .s3, let r = region, !r.isEmpty, r.range(of: "^[a-z0-9-]{1,32}$", options: .regularExpression) == nil {
            return "The region is a short name such as eu-west-1."
        }
        if !protocolKind.isSSH && !usesAWSProfile && username.isEmpty { return "Enter a user name (use 'anonymous' for anonymous FTP)." }
        if protocolKind == .ftp && !plainFTPAcknowledged { return "Plain FTP sends your password and files unencrypted. Tick the acknowledgement to use it." }
        if protocolKind.isSSH && auth == .publicKey && (keyPath?.isEmpty ?? true) && (sshAlias?.isEmpty ?? true) { return "Choose a private key file." }
        if !protocolKind.isSSH && auth != .password { return "\(protocolKind.short) signs in with a password." }
        if let e = environmentLabel, e.count > 12 { return "Keep the environment label to 12 characters." }
        return nil
    }
}

public enum EntryKind: String, Codable, Sendable {
    case file, directory, symlink, other
}

public struct DirectoryEntry: Codable, Sendable, Identifiable, Hashable {
    public var name: String
    public var path: String
    public var kind: EntryKind
    public var size: Int64?
    public var modified: Date?
    public var permissions: String?
    public var linkTarget: String?
    /// For a symlink: what it points at, when known.
    public var targetIsDirectory: Bool

    public var id: String { path }
    public var isDirectory: Bool { kind == .directory }
    public var isHidden: Bool { name.hasPrefix(".") }

    public init(name: String, path: String, kind: EntryKind, size: Int64? = nil, modified: Date? = nil,
                permissions: String? = nil, linkTarget: String? = nil, targetIsDirectory: Bool = false) {
        self.name = name
        self.path = path
        self.kind = kind
        self.size = size
        self.modified = modified
        self.permissions = permissions
        self.linkTarget = linkTarget
        self.targetIsDirectory = targetIsDirectory
    }

    public var kindDescription: String {
        switch kind {
        case .directory: return "Folder"
        case .symlink: return targetIsDirectory ? "Alias (folder)" : "Alias"
        case .other: return "Special"
        case .file:
            let ext = (name as NSString).pathExtension
            return ext.isEmpty ? "Document" : ext.uppercased() + " file"
        }
    }
}

/// Unix permission bits as rwxr-xr-x.
public func permissionString(_ mode: UInt32, kind: EntryKind) -> String {
    let t: Character = kind == .directory ? "d" : kind == .symlink ? "l" : "-"
    var s = String(t)
    let chars: [Character] = ["r", "w", "x"]
    for i in (0..<9).reversed() {
        s.append(mode & (1 << UInt32(i)) != 0 ? chars[(8 - i) % 3] : "-")
    }
    return s
}

/// Natural ordering: "file2" before "file10", case-insensitive, folders first by default.
public enum NaturalSort {
    public static func less(_ a: String, _ b: String) -> Bool {
        a.compare(b, options: [.numeric, .caseInsensitive, .widthInsensitive], range: nil, locale: .current) == .orderedAscending
    }
}

/// What a backend can do. The UI disables what is missing rather than trying another protocol.
public struct Capabilities: OptionSet, Sendable, Codable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let list = Capabilities(rawValue: 1 << 0)
    public static let stat = Capabilities(rawValue: 1 << 1)
    public static let read = Capabilities(rawValue: 1 << 2)
    public static let write = Capabilities(rawValue: 1 << 3)
    public static let mkdir = Capabilities(rawValue: 1 << 4)
    public static let rename = Capabilities(rawValue: 1 << 5)
    public static let remove = Capabilities(rawValue: 1 << 6)
    public static let resume = Capabilities(rawValue: 1 << 7)
    /// Uploads can go to a temporary name and be renamed into place.
    public static let safeCommit = Capabilities(rawValue: 1 << 8)
    public static let verifyHash = Capabilities(rawValue: 1 << 9)
    public static let setTimes = Capabilities(rawValue: 1 << 10)
    /// Unix permissions can be changed (SFTP setstat, FTP SITE CHMOD).
    public static let chmod = Capabilities(rawValue: 1 << 11)

    public static let all: Capabilities = [.list, .stat, .read, .write, .mkdir, .rename, .remove, .resume, .safeCommit, .setTimes, .chmod, .verifyHash]

    public var names: [String] {
        var n: [String] = []
        if contains(.list) { n.append("browse") }
        if contains(.read) { n.append("download") }
        if contains(.write) { n.append("upload") }
        if contains(.mkdir) { n.append("new folder") }
        if contains(.rename) { n.append("rename") }
        if contains(.remove) { n.append("delete") }
        if contains(.resume) { n.append("resume") }
        if contains(.safeCommit) { n.append("safe replace") }
        if contains(.verifyHash) { n.append("hash verify") }
        if contains(.chmod) { n.append("permissions") }
        return n
    }
}

public struct HostKeyInfo: Codable, Sendable, Hashable {
    /// "host:port" as connected (after alias resolution).
    public var endpoint: String
    public var keyType: String
    /// "SHA256:base64", the form OpenSSH prints.
    public var fingerprint: String

    public init(endpoint: String, keyType: String, fingerprint: String) {
        self.endpoint = endpoint
        self.keyType = keyType
        self.fingerprint = fingerprint
    }
}

/// Remote paths are POSIX-style on every protocol we speak.
public enum RemotePath {
    /// Names sent to a server in precomposed form (NFC): macOS often hands us decomposed
    /// "u + combining diaeresis", which Linux servers store as a different name.
    public static func serverName(_ s: String) -> String { s.precomposedStringWithCanonicalMapping }

    public static func join(_ dir: String, _ name: String) -> String {
        if dir.isEmpty { return name }
        return dir.hasSuffix("/") ? dir + name : dir + "/" + name
    }

    public static func parent(_ p: String) -> String {
        if p == "/" || p.isEmpty { return "/" }
        var s = p
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        guard let r = s.range(of: "/", options: .backwards) else { return "/" }
        let parent = String(s[s.startIndex..<r.lowerBound])
        return parent.isEmpty ? "/" : parent
    }

    public static func name(_ p: String) -> String {
        var s = p
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s.components(separatedBy: "/").last ?? s
    }

    /// Normalises "/a/./b/../c" to "/a/c". Never climbs above "/".
    public static func normalize(_ p: String) -> String {
        var parts: [String] = []
        for c in p.split(separator: "/", omittingEmptySubsequences: true) {
            if c == "." { continue }
            if c == ".." { if !parts.isEmpty { parts.removeLast() }; continue }
            parts.append(String(c))
        }
        return (p.hasPrefix("/") ? "/" : "") + parts.joined(separator: "/")
    }

    /// A single file or folder name we are willing to create or accept from a server listing.
    /// Rejects separators, NUL, CR/LF (FTP command injection) and the "." / ".." pseudo-entries.
    /// Control characters (C0, DEL, C1) and the invisible bidi and direction marks that let a
    /// name like "invoice\u{202E}gpj.app" display as an innocent "invoiceppa.jpg".
    static func isUnsafeScalar(_ c: Unicode.Scalar) -> Bool {
        let v = c.value
        return v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) || v == 0x200E || v == 0x200F
            || (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) || v == 0x061C || v == 0xFEFF
    }

    public static func isSafeName(_ n: String) -> Bool {
        if n.isEmpty || n == "." || n == ".." { return false }
        // Scalars, not Characters: Swift treats "\r\n" as one Character, so contains("\n") misses it.
        if n.unicodeScalars.contains(where: { $0 == "/" || isUnsafeScalar($0) }) { return false }
        return n.utf8.count <= 1024
    }

    /// A full path we are willing to send: absolute, no CR/LF/NUL.
    public static func isSafePath(_ p: String) -> Bool {
        p.hasPrefix("/") && !hasControlBreak(p) && p.utf8.count <= 4096
    }

    /// True when the string holds NUL, CR or LF anywhere (checked per scalar).
    public static func hasControlBreak(_ s: String) -> Bool {
        s.unicodeScalars.contains { $0.value == 0 || $0 == "\n" || $0 == "\r" }
    }
}

public enum LocalPath {
    /// True when `child` is inside `root` after resolving "..", so a server-supplied name can
    /// never write outside the folder the user chose.
    public static func isInside(_ child: URL, root: URL) -> Bool {
        let c = real(child), r = real(root)
        return c == r || c.hasPrefix(r.hasSuffix("/") ? r : r + "/")
    }

    /// The real path, with symlinks resolved as far as the path exists and the rest appended.
    /// (`resolvingSymlinksInPath` drops /private from paths that exist but not from ones that
    /// do not, so a missing file under /tmp looked outside its own folder.)
    static func real(_ url: URL) -> String {
        var head = url.standardizedFileURL.path
        var tail: [String] = []
        while head != "/" && !head.isEmpty {
            if let p = realpath(head, nil) {
                defer { free(p) }
                let base = String(cString: p)
                return tail.isEmpty ? base : (base as NSString).appendingPathComponent(tail.reversed().joined(separator: "/"))
            }
            tail.append((head as NSString).lastPathComponent)
            head = (head as NSString).deletingLastPathComponent
        }
        return "/" + tail.reversed().joined(separator: "/")
    }
}

public enum ByteFormat {
    public static func string(_ n: Int64?) -> String {
        guard let n else { return "—" }
        return ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    public static func rate(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond > 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file) + "/s"
    }

    public static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "—" }
        let s = Int(seconds.rounded())
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \((s % 3600) / 60)m"
    }
}
