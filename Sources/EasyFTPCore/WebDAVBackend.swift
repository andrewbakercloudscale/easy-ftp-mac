import Foundation

/// WebDAV over HTTPS (Nextcloud, ownCloud, Synology, Apache mod_dav, IIS, rclone, Box…).
/// Uploads go to a hidden temporary name and are MOVEd into place, like the other protocols.
final class WebDAVBackend: RemoteBackend {
    let target: ConnectionTarget
    private let http: CurlHTTP
    private var homePath = "/"

    init(target: ConnectionTarget) {
        self.target = target
        http = CurlHTTP(user: target.username, signing: .basicOrDigest, caPath: target.customCAPath, logCategory: "webdav")
    }

    var capabilities: Capabilities { [.list, .stat, .read, .write, .mkdir, .rename, .remove, .safeCommit] }
    var protocolDescription: String { "WebDAV (HTTPS)" }

    private var origin: String {
        let h = target.host.contains(":") ? "[\(target.host)]" : target.host
        return target.port == 443 ? "https://\(h)" : "https://\(h):\(target.port)"
    }

    func url(_ path: String, directory: Bool = false) -> String {
        var p = URLText.encodePath(path)
        if directory && !p.hasSuffix("/") { p += "/" }
        return origin + p
    }

    private func check(_ path: String) throws {
        guard RemotePath.isSafePath(path) else { throw FTPError.invalidPath(path) }
    }

    private static let propfindBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/><d:getcontentlength/><d:getlastmodified/></d:prop></d:propfind>
        """.utf8)

    /// PROPFIND at depth 0 (the item) or 1 (and its children), as entries keyed by decoded path.
    private func propfind(_ path: String, depth: Int, cancel: CancelToken?, action: String) throws -> [DirectoryEntry] {
        let r = try http.send("PROPFIND", url(path, directory: depth == 1), headers: ["Depth: \(depth)", "Content-Type: application/xml; charset=utf-8"],
                              body: Self.propfindBody, cancel: cancel, action: action)
        guard r.status == 207, let doc = XMLNode.parse(r.body) else {
            if r.status == 404 { throw FTPError.notFound(path) }
            throw CurlHTTP.error(r, action: action)
        }
        return doc.all("response").compactMap(Self.entry)
    }

    /// One <response>: its href decoded to a path, collection or file, size and date.
    static func entry(_ resp: XMLNode) -> DirectoryEntry? {
        guard var href = resp.value("href")?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if let u = URL(string: href), u.scheme != nil { href = Self.rawPath(u) }
        // Decoded a segment at a time: a name holding an encoded "/" (a%2Fb) must not turn
        // into two path components and point at a different file.
        var segments: [String] = []
        for raw in href.split(separator: "/", omittingEmptySubsequences: true) {
            guard let seg = String(raw).removingPercentEncoding, !seg.contains("/") else { return nil }
            segments.append(seg)
        }
        let path = "/" + segments.joined(separator: "/")
        var isDir = false, size: Int64?, date: Date?
        for ps in resp.all("propstat") {
            if let st = ps.value("status"), !st.contains(" 200") { continue }
            guard let prop = ps.child("prop") else { continue }
            if prop.child("resourcetype")?.child("collection") != nil { isDir = true }
            if let s = prop.value("getcontentlength"), let n = Int64(s.trimmingCharacters(in: .whitespaces)) { size = n }
            if let d = HTTPDate.parse(prop.value("getlastmodified")) { date = d }
        }
        return DirectoryEntry(name: path == "/" ? "/" : RemotePath.name(path), path: path, kind: isDir ? .directory : .file,
                              size: isDir ? nil : size, modified: date)
    }

    /// The still-encoded path of an absolute URL, so an encoded "/" in a name is not split.
    private static func rawPath(_ u: URL) -> String {
        guard let c = URLComponents(url: u, resolvingAgainstBaseURL: false) else { return u.path }
        return c.percentEncodedPath.isEmpty ? "/" : c.percentEncodedPath
    }

    private static func normal(_ p: String) -> String {
        var s = p
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }

    // MARK: session

    func open(cancel: CancelToken) throws -> HostKeyInfo? { nil }

    func authenticate(_ c: Credentials, cancel: CancelToken) throws {
        http.password = c.password ?? ""
        var start = target.startPath.flatMap { $0.isEmpty ? nil : $0 } ?? "/"
        if !start.hasPrefix("/") { start = "/" + start }
        try check(start)
        let found = try propfind(start, depth: 0, cancel: cancel, action: "sign in")
        if let e = found.first, e.kind == .directory { homePath = Self.normal(start) }
        Log.shared.notice("webdav", "Signed in", ["endpoint": .sensitive(target.endpoint), "user": .sensitive(target.username)])
    }

    func home() throws -> String { homePath }

    // MARK: listing

    func list(_ path: String, cancel: CancelToken) throws -> [DirectoryEntry] {
        try check(path)
        let me = Self.normal(path).precomposedStringWithCanonicalMapping
        let found = try propfind(path, depth: 1, cancel: cancel, action: "list \(path)")
        return found.enumerated().compactMap { i, e in
            // The folder itself, whichever Unicode form or prefix the server spells it with
            // (it answers first, and its path ends in the name asked for).
            let p = Self.normal(e.path).precomposedStringWithCanonicalMapping
            if p == me { return nil }
            if i == 0 && e.isDirectory && found.count > 1 && found.dropFirst().allSatisfy({
                Self.normal($0.path).precomposedStringWithCanonicalMapping.hasPrefix(p == "/" ? "/" : p + "/")
            }) && (p.hasSuffix(me) || me == "/") { return nil }
            // A server-chosen name such as ".." never becomes a path.
            guard RemotePath.isSafeName(e.name) else { return nil }
            // Some servers answer with paths under a prefix; children keep the folder asked for.
            var child = e
            child.path = RemotePath.join(path, e.name)
            return child
        }
    }

    func stat(_ path: String) throws -> DirectoryEntry {
        try check(path)
        guard var e = try propfind(path, depth: 0, cancel: nil, action: "check \(path)").first else { throw FTPError.notFound(path) }
        e.path = path
        e.name = RemotePath.name(path)
        return e
    }

    // MARK: data

    func read(_ path: String, offset: Int64, cancel: CancelToken, sink: (UnsafeRawBufferPointer) throws -> Void) throws {
        try check(path)
        let headers = offset > 0 ? ["Range: bytes=\(offset)-"] : []
        let r = try withoutActuallyEscaping(sink) { s in
            try http.send("GET", url(path), headers: headers, sink: s, sinkStatuses: offset > 0 ? [206] : [200],
                          cancel: cancel, action: "download \(path)")
        }
        if offset > 0 && r.status == 416 { return }
        guard r.status == (offset > 0 ? 206 : 200) else { throw CurlHTTP.error(r, action: "download \(path)") }
    }

    func write(_ path: String, offset: Int64, size: Int64?, mtime: Date?, cancel: CancelToken,
               source: (UnsafeMutableRawBufferPointer) throws -> Int) throws {
        try check(path)
        guard offset == 0 else { throw FTPError.unsupported("WebDAV cannot append to a file.") }
        guard let size else { throw FTPError.unsupported("WebDAV needs the file's size before uploading.") }
        let r = try withoutActuallyEscaping(source) { s in
            try http.send("PUT", url(path), upload: (size, s), cancel: cancel, action: "upload \(path)")
        }
        if r.status == 409 { throw FTPError.notFound("The folder for \(RemotePath.name(path)) does not exist.") }
        guard r.ok else { throw CurlHTTP.error(r, action: "upload \(path)") }
    }

    // MARK: changes

    func mkdir(_ path: String) throws {
        try check(path)
        let r = try http.send("MKCOL", url(path, directory: true), action: "create \(path)")
        switch r.status {
        case 200..<300: return
        case 405: throw FTPError.alreadyExists(path)
        case 409: throw FTPError.notFound("The folder above \(RemotePath.name(path)) does not exist.")
        default: throw CurlHTTP.error(r, action: "create \(path)")
        }
    }

    /// MOVE with Overwrite: F, so a rename never replaces anything; the engine moves an
    /// existing file aside itself when the person chose Replace.
    func rename(_ from: String, _ to: String) throws {
        try check(from)
        try check(to)
        let isDir = (try? stat(from))?.kind == .directory
        let r = try http.send("MOVE", url(from, directory: isDir), headers: ["Destination: \(url(to, directory: isDir))", "Overwrite: F"],
                              action: "rename \(RemotePath.name(from))")
        switch r.status {
        case 200..<300: return
        case 412: throw FTPError.alreadyExists(to)
        case 409: throw FTPError.notFound("The folder for \(RemotePath.name(to)) does not exist.")
        default: throw CurlHTTP.error(r, action: "rename \(RemotePath.name(from))")
        }
    }

    /// WebDAV deletes folders with everything in them; Easy FTP removes contents itself first,
    /// so a folder that still has anything in it is refused, as rmdir would.
    func remove(_ path: String, isDirectory: Bool) throws {
        try check(path)
        guard Self.normal(path) != "/" else { throw FTPError.permissionDenied("The top folder cannot be removed.") }
        if isDirectory, try !list(path, cancel: CancelToken()).isEmpty { throw FTPError.notEmpty(path) }
        let r = try http.send("DELETE", url(path, directory: isDirectory), action: "remove \(path)")
        guard r.ok else { throw CurlHTTP.error(r, action: "remove \(path)") }
    }

    func setModified(_ path: String, date: Date) throws {
        throw FTPError.unsupported("WebDAV servers set a file's date themselves.")
    }

    func close() { http.close() }
}
