import Foundation
import Security

/// Where the app keeps its files: ~/Library/Application Support/CloudScale Easy FTP.
public enum AppPaths {
    public static var support: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let u = base.appendingPathComponent(overrideFolder ?? "CloudScale Easy FTP", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return u
    }
    /// Tests point this elsewhere so they never touch the user's profiles.
    nonisolated(unsafe) public static var overrideFolder: String?

    public static var profiles: URL { support.appendingPathComponent("profiles.json") }
    public static var trust: URL { support.appendingPathComponent("trusted-host-keys.json") }
    public static var workspaces: URL { support.appendingPathComponent("workspaces.json") }
    public static var queue: URL { support.appendingPathComponent("queue.json") }
    public static var crashMarker: URL { support.appendingPathComponent("running.marker") }
}

/// Atomic, versioned JSON files: write to a temporary file then rename, so a crash mid-write
/// never leaves half a profile list.
public enum JSONStore {
    public struct Envelope<T: Codable>: Codable {
        public var schema: Int
        public var saved: Date
        public var items: T
    }

    public static func load<T: Codable>(_ type: T.Type, from url: URL, schema: Int) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        do {
            let env = try d.decode(Envelope<T>.self, from: data)
            if env.schema > schema {
                Log.shared.warning("storage", "File is from a newer version; reading what we understand", ["file": .plain(url.lastPathComponent), "schema": .plain(String(env.schema))])
            }
            return env.items
        } catch {
            // Keep the unreadable file for the owner rather than overwriting it.
            let aside = url.deletingPathExtension().appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.copyItem(at: url, to: aside)
            Log.shared.error("storage", "Could not read saved file; a copy was kept", error: error, ["file": .plain(url.lastPathComponent), "copy": .plain(aside.lastPathComponent)])
            return nil
        }
    }

    /// `compact` skips the pretty printing for large, machine-only files such as the queue.
    public static func save<T: Codable>(_ items: T, to url: URL, schema: Int, compact: Bool = false) throws {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = compact ? [] : [.prettyPrinted, .sortedKeys]
        let data = try e.encode(Envelope(schema: schema, saved: Date(), items: items))
        try data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// Passwords and passphrases, in the login Keychain. Profiles hold only the account name.
public enum Keychain {
    public static let service = "consulting.cloudscale.easyftp"

    public enum Kind: String { case password, passphrase }

    static func account(_ profile: UUID, _ kind: Kind) -> String { "\(profile.uuidString):\(kind.rawValue)" }

    public static func set(_ secret: String, for profile: UUID, kind: Kind) throws {
        let acct = account(profile, kind)
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: acct]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = Data(secret.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        add[kSecAttrLabel as String] = "CloudScale Easy FTP (\(kind.rawValue))"
        let s = SecItemAdd(add as CFDictionary, nil)
        guard s == errSecSuccess else {
            throw FTPError.local("The Keychain refused to save the \(kind.rawValue) (\(s)).")
        }
    }

    /// An app-wide setting kept in the Keychain rather than preferences, so it cannot be switched
    /// off with `defaults write` (used for "Require Touch ID to connect").
    public static func setFlag(_ name: String, _ on: Bool) throws {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: "setting:\(name)"]
        SecItemDelete(base as CFDictionary)
        guard on else { return }
        var add = base
        add[kSecValueData as String] = Data("1".utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        add[kSecAttrLabel as String] = "CloudScale Easy FTP (setting)"
        let s = SecItemAdd(add as CFDictionary, nil)
        guard s == errSecSuccess else { throw FTPError.local("The Keychain refused to save the setting (\(s)).") }
    }

    public static func flag(_ name: String) -> Bool {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: "setting:\(name)",
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess && (out as? Data) == Data("1".utf8)
    }

    public static func get(_ profile: UUID, kind: Kind) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account(profile, kind),
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// Any other secret the app keeps under its own account name (an AWS sign-in, for one).
    static func setItem(_ data: Data, account: String, label: String) throws {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        add[kSecAttrLabel as String] = label
        let s = SecItemAdd(add as CFDictionary, nil)
        guard s == errSecSuccess else { throw FTPError.local("The Keychain refused to save \(label) (\(s)).") }
    }

    static func item(_ account: String) -> Data? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    static func deleteItem(_ account: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
    }

    public static func delete(_ profile: UUID) {
        for k in [Kind.password, .passphrase] {
            let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account(profile, k)]
            SecItemDelete(q as CFDictionary)
        }
    }
}

/// Saved hosts.
public final class ProfileStore: @unchecked Sendable {
    public static let schema = 1
    private let lock = NSLock()
    private var items: [HostProfile]

    public init() {
        items = JSONStore.load([HostProfile].self, from: AppPaths.profiles, schema: Self.schema) ?? []
    }

    public var all: [HostProfile] {
        lock.lock(); defer { lock.unlock() }
        return items
    }

    public func profile(_ id: UUID) -> HostProfile? { all.first { $0.id == id } }

    public func upsert(_ p: HostProfile) throws {
        lock.lock()
        if let i = items.firstIndex(where: { $0.id == p.id }) { items[i] = p } else { items.append(p) }
        let copy = items
        lock.unlock()
        try JSONStore.save(copy, to: AppPaths.profiles, schema: Self.schema)
        Log.shared.info("profiles", "Saved profile", ["profile": .sensitive(p.displayName), "protocol": .plain(p.protocolKind.rawValue)])
    }

    public func remove(_ id: UUID) throws {
        lock.lock()
        items.removeAll { $0.id == id }
        let copy = items
        lock.unlock()
        try JSONStore.save(copy, to: AppPaths.profiles, schema: Self.schema)
        // Secrets belong to exactly one profile, so they go with it.
        Keychain.delete(id)
        Log.shared.info("profiles", "Removed profile and its Keychain items")
    }

    public func touch(_ id: UUID) {
        lock.lock()
        if let i = items.firstIndex(where: { $0.id == id }) { items[i].lastUsed = Date() }
        let copy = items
        lock.unlock()
        try? JSONStore.save(copy, to: AppPaths.profiles, schema: Self.schema)
    }

    /// Profiles as JSON for sharing: never passwords, passphrases or key contents. Key file paths
    /// are dropped too, since they name files on this Mac only.
    public static func export(_ profiles: [HostProfile]) throws -> Data {
        let clean = profiles.map { p -> HostProfile in
            var c = p
            c.keyPath = nil
            c.customCAPath = nil
            c.lastUsed = nil
            c.favorites = c.favorites.map { $0.filter { $0.side == .remote } }
            return c
        }
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try e.encode(JSONStore.Envelope(schema: schema, saved: Date(), items: clean))
    }

    public static func importProfiles(_ data: Data) throws -> [HostProfile] {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        let env = try d.decode(JSONStore.Envelope<[HostProfile]>.self, from: data)
        // New ids, so an import never overwrites an existing profile or its Keychain items.
        // Paths on someone else's Mac mean nothing here, an alias must name a real Host entry
        // in this person's ~/.ssh/config, and unencrypted FTP is acknowledged again by hand.
        let aliases = Set(SSHConfig().aliases)
        let awsProfiles = Set(AWSConfig().profileNames)
        return env.items.map {
            var p = $0
            p.id = UUID()
            p.plainFTPAcknowledged = false
            p.keyPath = nil
            p.customCAPath = nil
            p.localStart = nil
            p.lastUsed = nil
            // Mac folders belong to the Mac that exported them; host folders must be safe paths.
            p.favorites = p.favorites.map { favs in
                Array(favs.filter { $0.side == .remote && FavoriteFolder.isAcceptable($0.path, side: .remote) }
                    .prefix(HostProfile.maxFavoritesPerSide))
                    .map { f in
                        var f = f
                        f.id = UUID()
                        if f.name.isEmpty || RemotePath.hasControlBreak(f.name) { f.name = FavoriteFolder.defaultName(for: f.path) }
                        f.name = String(f.name.prefix(60))
                        return f
                    }
            }
            if let a = p.sshAlias, !(aliases.contains(a) && SSHConfig.isSafeToken(a)) { p.sshAlias = nil }
            // Likewise an AWS profile must be one of this person's own (its credential_process runs).
            if let a = p.awsProfile, !awsProfiles.contains(a) { p.awsProfile = a.isEmpty ? nil : "" }
            if !p.username.isEmpty && !SSHConfig.isSafeToken(p.username) { p.username = "" }
            return p
        }
    }
}

/// SSH host keys the user has trusted, pinned by SHA-256 fingerprint.
public final class TrustStore: @unchecked Sendable {
    public static let shared = TrustStore()
    public static let schema = 1

    public struct Entry: Codable, Sendable, Identifiable, Hashable {
        public var endpoint: String
        public var keyType: String
        public var fingerprint: String
        public var trusted: Date
        public var id: String { endpoint }
    }

    public enum Verdict: Equatable, Sendable {
        case trusted
        case unknown
        case changed(expected: String)
    }

    private let lock = NSLock()
    private var entries: [String: Entry]

    init() {
        let list = JSONStore.load([Entry].self, from: AppPaths.trust, schema: Self.schema) ?? []
        entries = Dictionary(list.map { ($0.endpoint, $0) }, uniquingKeysWith: { a, _ in a })
    }

    public func reload() {
        let list = JSONStore.load([Entry].self, from: AppPaths.trust, schema: Self.schema) ?? []
        lock.lock()
        entries = Dictionary(list.map { ($0.endpoint, $0) }, uniquingKeysWith: { a, _ in a })
        lock.unlock()
    }

    public var all: [Entry] {
        lock.lock(); defer { lock.unlock() }
        return entries.values.sorted { $0.endpoint < $1.endpoint }
    }

    /// The key type pinned for an endpoint, so the handshake can ask for that type first.
    public func pinnedKeyType(_ endpoint: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return entries[endpoint]?.keyType
    }

    public func check(_ k: HostKeyInfo) -> Verdict {
        lock.lock(); defer { lock.unlock() }
        guard let e = entries[k.endpoint] else { return .unknown }
        return e.fingerprint == k.fingerprint && e.keyType == k.keyType ? .trusted : .changed(expected: "\(e.keyType) \(e.fingerprint)")
    }

    /// Trusts a key. For a changed key the UI must have shown both fingerprints and had the user
    /// confirm replacement; `replacing` makes that explicit at the call site.
    public func trust(_ k: HostKeyInfo, replacing: Bool = false) throws {
        lock.lock()
        if entries[k.endpoint] != nil && !replacing {
            lock.unlock()
            throw FTPError.hostKeyChanged(expected: entries[k.endpoint]!.fingerprint, actual: k)
        }
        entries[k.endpoint] = Entry(endpoint: k.endpoint, keyType: k.keyType, fingerprint: k.fingerprint, trusted: Date())
        let list = Array(entries.values)
        lock.unlock()
        try JSONStore.save(list, to: AppPaths.trust, schema: Self.schema)
        Log.shared.notice("trust", replacing ? "Replaced trusted host key" : "Trusted new host key",
                          ["endpoint": .sensitive(k.endpoint), "type": .plain(k.keyType), "fingerprint": .plain(k.fingerprint)])
    }

    public func forget(_ endpoint: String) throws {
        lock.lock()
        entries[endpoint] = nil
        let list = Array(entries.values)
        lock.unlock()
        try JSONStore.save(list, to: AppPaths.trust, schema: Self.schema)
        Log.shared.notice("trust", "Removed trusted host key", ["endpoint": .sensitive(endpoint)])
    }
}
