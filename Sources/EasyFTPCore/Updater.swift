import Foundation
import Security

/// Automatic updates from GitHub Releases. A release is installed only when its zip holds an
/// app with this bundle id, the version the release names, and a valid signature from the same
/// signer as the running copy (its designated requirement). Anything else is refused.
public enum Updater {
    public static let repo = "andrewbakercloudscale/easy-ftp-mac"
    public static let bundleID = "consulting.cloudscale.easyftp"
    public static var releasesPage: URL { URL(string: "https://github.com/\(repo)/releases")! }

    /// UserDefaults key for a custom update feed. Empty means GitHub Releases.
    public static let feedKey = "updateFeedURL"

    /// Where updates come from: GitHub Releases, or a feed the organisation hosts itself
    /// (an S3 bucket, MinIO or any web server) holding `latest.json` beside the zips.
    /// Whatever the source, an update installs only if it is signed by the same developer
    /// as the running copy, so a feed can offer only builds this copy would accept anyway.
    public enum Source: Sendable, Equatable {
        case gitHub
        case feed(URL)
        public var title: String {
            switch self {
            case .gitHub: "GitHub Releases"
            case .feed(let u): u.host ?? u.absoluteString
            }
        }
    }

    public static var source: Source {
        let raw = UserDefaults.standard.string(forKey: feedKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !raw.isEmpty, let u = feedURL(raw) else { return .gitHub }
        return .feed(u)
    }

    /// Turns what a person typed into the feed's latest.json address, or nil when it is not
    /// usable. Accepts `s3://bucket/prefix`, a bucket or folder URL, or the latest.json URL.
    public static func feedURL(_ raw: String) -> URL? {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.lowercased().hasPrefix("s3://") {
            let rest = t.dropFirst(5)
            let bucket = rest.prefix { $0 != "/" }
            guard !bucket.isEmpty, bucket.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." }) else { return nil }
            t = "https://\(bucket).s3.amazonaws.com" + rest.dropFirst(bucket.count)
        }
        guard var u = URL(string: t), let scheme = u.scheme?.lowercased(), scheme == "https" || scheme == "http",
              u.host?.isEmpty == false, u.user == nil, u.password == nil else { return nil }
        if u.pathExtension.lowercased() != "json" { u = u.appendingPathComponent("latest.json") }
        return u
    }

    /// Reads a feed's latest.json: {"version": "2.0.1", "zip": "CloudScale-Easy-FTP-2.0.1.zip",
    /// "notes": "...", "published": "2026-12-09T10:00:00Z"}. The zip may be relative to the
    /// feed, and must be on the feed's own host.
    public static func parseFeed(_ data: Data, base: URL) -> Release? {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let v = o["version"] as? String, isVersionTag(v) else { return nil }
        let zip = (o["zip"] as? String).flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }
            .flatMap { u -> URL? in
                guard let s = u.scheme?.lowercased(), s == "https" || s == "http", u.host?.lowercased() == base.host?.lowercased() else { return nil }
                return u
            }
        let date = (o["published"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
        let page = (o["page"] as? String).flatMap { URL(string: $0) }.flatMap { $0.scheme == "https" ? $0 : nil }
        return Release(version: v.hasPrefix("v") ? String(v.dropFirst()) : v, notes: o["notes"] as? String ?? "",
                       page: page, zip: zip, published: date)
    }

    public struct Release: Sendable, Equatable {
        public let version: String
        public let notes: String
        public let page: URL?
        public let zip: URL?
        public let published: Date?
    }

    public enum Status: Sendable, Equatable {
        case upToDate(String)
        case available(Release)
        case noReleases
        case failed(String)
    }

    public static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0-dev"
    }

    public static var currentBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
    }

    /// True when `a` is a later version than `b`.
    public static func isNewer(_ a: String, than b: String) -> Bool {
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    static func parts(_ v: String) -> [Int] {
        v.trimmingCharacters(in: CharacterSet(charactersIn: "v")).split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
    }

    static func isVersionTag(_ t: String) -> Bool {
        t.range(of: #"^v?[0-9]{1,4}(\.[0-9]{1,4}){1,3}$"#, options: .regularExpression) != nil
    }

    static func gitHubURL(_ s: String) -> URL? {
        guard let u = URL(string: s), u.scheme == "https", let host = u.host?.lowercased(),
              host == "github.com" || host.hasSuffix(".github.com") || host.hasSuffix(".githubusercontent.com") else { return nil }
        return u
    }

    public static func parse(_ data: Data) -> Release? {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = o["tag_name"] as? String, isVersionTag(tag) else { return nil }
        let assets = o["assets"] as? [[String: Any]] ?? []
        let zip = assets.first { ($0["name"] as? String)?.hasSuffix(".zip") == true }
            .flatMap { $0["browser_download_url"] as? String }.flatMap(gitHubURL)
        let date = (o["published_at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
        return Release(version: tag.hasPrefix("v") ? String(tag.dropFirst()) : tag, notes: o["body"] as? String ?? "",
                       page: (o["html_url"] as? String).flatMap(gitHubURL), zip: zip, published: date)
    }

    public static func check() async -> Status {
        if case .feed(let url) = source { return await checkFeed(url) }
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("CloudScale-Easy-FTP/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 {
                Log.shared.info("update", "No releases published yet")
                return .noReleases
            }
            guard code == 200 else { return .failed("GitHub answered HTTP \(code).") }
            guard let r = parse(data) else { return .failed("The latest release could not be read.") }
            Log.shared.info("update", "Checked for updates", ["current": .plain(currentVersion), "latest": .plain(r.version)])
            return isNewer(r.version, than: currentVersion) ? .available(r) : .upToDate(r.version)
        } catch {
            Log.shared.error("update", "Update check failed", error: error)
            return .failed(error.localizedDescription)
        }
    }

    static func checkFeed(_ url: URL) async -> Status {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        req.setValue("CloudScale-Easy-FTP/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 || code == 403 {
                Log.shared.info("update", "Update feed has no latest.json", ["status": .plain(String(code))])
                return code == 404 ? .noReleases : .failed("The update feed refused access (HTTP 403). Is latest.json public?")
            }
            guard code == 200 else { return .failed("The update feed answered HTTP \(code).") }
            guard let r = parseFeed(data, base: url) else { return .failed("The update feed's latest.json could not be read.") }
            Log.shared.info("update", "Checked for updates", ["source": .sensitive(url.host ?? ""), "current": .plain(currentVersion), "latest": .plain(r.version)])
            return isNewer(r.version, than: currentVersion) ? .available(r) : .upToDate(r.version)
        } catch {
            Log.shared.error("update", "Update check failed", error: error)
            return .failed(error.localizedDescription)
        }
    }

    /// Downloads, extracts and verifies the release; returns the verified app's location.
    public static func download(_ r: Release, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        guard let zip = r.zip else { throw FTPError.unsupported("This release has no app download yet.") }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("easyftp-update-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        Log.shared.info("update", "Downloading update", ["version": .plain(r.version)])
        let (file, resp) = try await URLSession.shared.download(from: zip)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw FTPError.protocolError(code: (resp as? HTTPURLResponse)?.statusCode ?? 0, message: "The download failed.") }
        progress(0.6)
        let zipPath = work.appendingPathComponent("update.zip")
        try FileManager.default.moveItem(at: file, to: zipPath)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-x", "-k", zipPath.path, work.appendingPathComponent("x").path]
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw FTPError.local("The update could not be unpacked.") }
        progress(0.8)
        let items = (try? FileManager.default.contentsOfDirectory(at: work.appendingPathComponent("x"), includingPropertiesForKeys: nil)) ?? []
        guard let app = items.first(where: { $0.pathExtension == "app" }) else { throw FTPError.local("The update has no app inside.") }
        if let why = verify(app, version: r.version) {
            Log.shared.error("update", "Update refused", ["reason": .plain(why)])
            throw FTPError.verificationFailed(why)
        }
        progress(1)
        Log.shared.notice("update", "Update verified", ["version": .plain(r.version)])
        return app
    }

    /// Why `app` must not replace this copy, or nil when it may.
    public static func verify(_ app: URL, version: String) -> String? {
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) else { return "The download has no Info.plist." }
        guard info["CFBundleIdentifier"] as? String == bundleID else { return "The download is a different app." }
        guard info["CFBundleShortVersionString"] as? String == version else { return "The download's version does not match the release." }
        var me: SecCode?, mine: SecStaticCode?, req: SecRequirement?, theirs: SecStaticCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &mine) == errSecSuccess, let mine,
              SecCodeCopyDesignatedRequirement(mine, [], &req) == errSecSuccess, let req,
              SecStaticCodeCreateWithPath(app as CFURL, [], &theirs) == errSecSuccess, let theirs else {
            return "The signatures could not be read."
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        guard SecStaticCodeCheckValidity(theirs, flags, req) == errSecSuccess else {
            return "The download is not signed by the same developer as this copy, so it was not installed."
        }
        return nil
    }

    /// Replaces the running app with `newApp` after this process exits, then relaunches it.
    /// The swap runs in a tiny shell script with only fixed paths as arguments.
    public static func installAndRelaunch(_ newApp: URL) throws {
        let current = Bundle.main.bundleURL
        guard current.pathExtension == "app" else { throw FTPError.unsupported("Running from a build folder; install the app to update it.") }
        let script = """
        pid="$1"; new="$2"; dest="$3"
        while kill -0 "$pid" 2>/dev/null; do sleep 0.2; done
        backup="${dest}.previous"
        rm -rf "$backup"
        mv "$dest" "$backup" || exit 1
        if /usr/bin/ditto "$new" "$dest"; then rm -rf "$backup"; else rm -rf "$dest"; mv "$backup" "$dest"; fi
        /usr/bin/xattr -dr com.apple.quarantine "$dest" 2>/dev/null
        /usr/bin/open "$dest"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script, "easyftp-update", String(ProcessInfo.processInfo.processIdentifier), newApp.path, current.path]
        try p.run()
        Log.shared.notice("update", "Installing update and relaunching")
        Log.shared.flush()
    }
}
