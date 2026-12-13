import Foundation

/// Keys for one AWS request signer. Short-lived ones (SSO, credential_process) carry a session
/// token and an expiry.
public struct AWSCredentials: Sendable, Equatable {
    public var accessKeyID: String
    public var secretAccessKey: String
    public var sessionToken: String?
    public var expiration: Date?

    public init(accessKeyID: String, secretAccessKey: String, sessionToken: String? = nil, expiration: Date? = nil) {
        self.accessKeyID = accessKeyID
        self.secretAccessKey = secretAccessKey
        self.sessionToken = sessionToken
        self.expiration = expiration
    }

    /// Still usable for at least `margin` seconds.
    func isFresh(margin: TimeInterval = 300, now: Date = Date()) -> Bool {
        expiration.map { $0.timeIntervalSince(now) > margin } ?? true
    }
}

/// The parts of ~/.aws/config and ~/.aws/credentials an S3 host uses when it signs in with an AWS
/// profile: IAM Identity Center (SSO), `credential_process`, or keys kept in the files.
/// Read only; Easy FTP never writes to ~/.aws.
public struct AWSConfig: Sendable {
    public struct Profile: Sendable, Equatable {
        public var name: String
        public var region: String?
        public var source: Source
    }

    public enum Source: Sendable, Equatable {
        case sso(SSO)
        /// A command, from the person's own config, that prints credentials as JSON.
        case process(String)
        case keys(AWSCredentials)
        /// Why Easy FTP cannot use this profile.
        case unsupported(String)
    }

    public struct SSO: Sendable, Equatable {
        /// The `[sso-session name]` it uses; nil for the older form with sso_start_url in the profile.
        public var sessionName: String?
        public var startURL: String
        public var region: String
        public var accountID: String
        public var roleName: String
        /// What the sign-in is cached under, as the AWS CLI does: the session name, else the start URL.
        public var cacheKey: String { sessionName ?? startURL }
    }

    /// Tests point this at a folder of their own.
    nonisolated(unsafe) public static var overrideDirectory: String?
    public static var directory: String { overrideDirectory ?? NSHomeDirectory() + "/.aws" }

    private let config: [String: [String: String]]
    private let credentials: [String: [String: String]]

    public init(directory: String? = nil) {
        let dir = directory ?? Self.directory
        config = Self.parse((try? String(contentsOfFile: dir + "/config", encoding: .utf8)) ?? "")
        credentials = Self.parse((try? String(contentsOfFile: dir + "/credentials", encoding: .utf8)) ?? "")
    }

    init(config: String, credentials: String = "") {
        self.config = Self.parse(config)
        self.credentials = Self.parse(credentials)
    }

    /// Every profile in either file, "default" first.
    public var profileNames: [String] {
        var names = Set<String>()
        for k in config.keys {
            if k == "default" { names.insert("default") }
            else if k.hasPrefix("profile ") { names.insert(String(k.dropFirst(8)).trimmingCharacters(in: .whitespaces)) }
        }
        for k in credentials.keys { names.insert(k) }
        names = names.filter(Self.isProfileName)
        return names.sorted { a, b in a == "default" ? b != "default" : (b == "default" ? false : a.localizedStandardCompare(b) == .orderedAscending) }
    }

    public static func isProfileName(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 128 && !RemotePath.hasControlBreak(s) && !s.contains("[") && !s.contains("]")
    }

    public func profile(_ name: String) -> Profile? {
        guard Self.isProfileName(name) else { return nil }
        let fromConfig = config[name == "default" ? "default" : "profile \(name)"] ?? (name == "default" ? config["profile default"] : nil)
        let fromCredentials = credentials[name]
        guard fromConfig != nil || fromCredentials != nil else { return nil }
        // The credentials file wins for a key in both, as it does for the AWS CLI.
        let v = (fromConfig ?? [:]).merging(fromCredentials ?? [:]) { _, b in b }
        let region = v["region"].flatMap { Self.isRegion($0) ? $0 : nil }
        return Profile(name: name, region: region, source: source(v))
    }

    private func source(_ v: [String: String]) -> Source {
        if v["role_arn"] != nil {
            return .unsupported("It takes on another role (role_arn). Easy FTP can use the profile that role starts from, or an SSO profile for the role itself.")
        }
        if v["web_identity_token_file"] != nil { return .unsupported("It signs in with a web identity token, which Easy FTP does not support.") }
        if let sessionName = v["sso_session"] {
            guard let s = config["sso-session \(sessionName)"] else {
                return .unsupported("It names the SSO session \(sessionName), which is not in ~/.aws/config.")
            }
            return sso(session: sessionName, startURL: s["sso_start_url"], region: s["sso_region"], v)
        }
        if v["sso_start_url"] != nil {
            return sso(session: nil, startURL: v["sso_start_url"], region: v["sso_region"], v)
        }
        if let cmd = v["credential_process"], !cmd.isEmpty { return .process(cmd) }
        if let key = v["aws_access_key_id"], let secret = v["aws_secret_access_key"], !key.isEmpty, !secret.isEmpty {
            return .keys(AWSCredentials(accessKeyID: key, secretAccessKey: secret, sessionToken: v["aws_session_token"]))
        }
        return .unsupported("It has no sign-in Easy FTP can use: SSO, credential_process or access keys.")
    }

    private func sso(session: String?, startURL: String?, region: String?, _ v: [String: String]) -> Source {
        guard let url = startURL, url.hasPrefix("https://"), URL(string: url)?.host != nil else {
            return .unsupported("Its SSO start URL is missing or not an https address.")
        }
        guard let region, Self.isRegion(region) else { return .unsupported("Its sso_region is missing or not a region name.") }
        guard let account = v["sso_account_id"], account.range(of: "^[0-9]{12}$", options: .regularExpression) != nil else {
            return .unsupported("It has no sso_account_id (12 digits).")
        }
        guard let role = v["sso_role_name"], role.range(of: "^[A-Za-z0-9+=,.@_-]{1,64}$", options: .regularExpression) != nil else {
            return .unsupported("It has no sso_role_name.")
        }
        return .sso(SSO(sessionName: session, startURL: url, region: region, accountID: account, roleName: role))
    }

    /// eu-west-1, us-gov-west-1, ap-southeast-2: part of a host name, so nothing else gets through.
    public static func isRegion(_ s: String) -> Bool {
        s.range(of: "^[a-z]{2}(-[a-z]+)+-[0-9]{1,2}$", options: .regularExpression) != nil
    }

    /// INI sections to their keys (lower case). Indented lines continue a nested setting (such as
    /// `s3 =` with its sub-keys) and are skipped.
    static func parse(_ text: String) -> [String: [String: String]] {
        var out: [String: [String: String]] = [:]
        var section: String?
        for raw in text.components(separatedBy: .newlines) {
            if raw.first == " " || raw.first == "\t" { continue }
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                let name = line.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                section = name.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                if out[section!] == nil { out[section!] = [:] }
                continue
            }
            guard let s = section, let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            // An inline comment needs a space before it, as in the AWS CLI.
            if let r = value.range(of: " #") ?? value.range(of: " ;") { value = value[..<r.lowerBound].trimmingCharacters(in: .whitespaces) }
            if !key.isEmpty { out[s]?[key] = value }
        }
        return out
    }
}

public extension AWSConfig.Profile {
    var isUsable: Bool { if case .unsupported = source { return false }; return true }
}
