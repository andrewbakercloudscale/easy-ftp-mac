import Foundation

/// S3 and S3-compatible object storage (AWS, Backblaze B2, Cloudflare R2, Wasabi, MinIO…), signed
/// with AWS Signature V4 over HTTPS.
///
/// Paths are `/bucket/key`: "/" lists the buckets, and folders are key prefixes, so a folder
/// exists while anything is under it (mkdir writes an empty `name/` marker, as the consoles do).
/// A PUT is atomic, so nothing half-written is ever visible and no temporary name is needed.
final class S3Backend: RemoteBackend {
    let target: ConnectionTarget
    private let http: CurlHTTP
    /// Uploads above this go in parts; each part is held in memory while it is sent.
    static let partSize = 32 << 20
    /// S3's limit for a single PUT and for a server-side copy.
    static let singleLimit: Int64 = 5 << 30

    init(target: ConnectionTarget) {
        self.target = target
        let r = target.region?.trimmingCharacters(in: .whitespaces) ?? ""
        http = CurlHTTP(user: target.username, signing: .awsSigV4(region: r.isEmpty ? Self.defaultRegion(for: target.host) : r),
                        caPath: target.customCAPath, logCategory: "s3")
    }

    public static func defaultRegion(for host: String) -> String { regionInHost(host) ?? "us-east-1" }

    /// The region a host name spells out, if it does.
    public static func regionInHost(_ host: String) -> String? {
        if host.hasSuffix(".r2.cloudflarestorage.com") { return "auto" }
        // s3.eu-west-1.amazonaws.com, s3.us-west-004.backblazeb2.com, s3.eu-central-1.wasabisys.com
        let parts = host.split(separator: ".")
        if parts.count >= 4, parts[0] == "s3" { return String(parts[1]) }
        if parts.count >= 4, parts[0].hasPrefix("s3-") { return String(parts[0].dropFirst(3)) }
        return nil
    }

    var capabilities: Capabilities { [.list, .stat, .read, .write, .mkdir, .rename, .remove] }
    var protocolDescription: String { "S3 (HTTPS, SigV4)" }

    // MARK: addressing

    /// (bucket, key) for a path; the bucket is nil for "/".
    static func split(_ path: String) -> (bucket: String?, key: String) {
        let parts = path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
        guard let b = parts.first else { return (nil, "") }
        var key = parts.count > 1 ? String(parts[1]) : ""
        while key.hasSuffix("/") { key.removeLast() }
        return (String(b), key)
    }

    private var hostPort: String {
        let h = target.host.contains(":") ? "[\(target.host)]" : target.host
        return target.port == 443 ? h : "\(h):\(target.port)"
    }

    /// AWS gets virtual-hosted addressing (path style is deprecated there); everything else,
    /// and buckets with dots (which would break the certificate match), use path style.
    func url(bucket: String?, key: String = "", query: [(String, String)] = []) -> String {
        var u: String
        if let bucket {
            if target.host.hasSuffix("amazonaws.com") && !bucket.contains(".") {
                u = "https://\(bucket).\(hostPort)/" + URLText.encodePath(key).dropFirst()
            } else {
                u = "https://\(hostPort)/\(URLText.encode(bucket))" + (key.isEmpty ? "" : URLText.encodePath(key))
            }
        } else {
            u = "https://\(hostPort)/"
        }
        if !query.isEmpty { u += "?" + URLText.query(query) }
        return u
    }

    private func check(_ path: String) throws -> (bucket: String?, key: String) {
        guard RemotePath.isSafePath(path) else { throw FTPError.invalidPath(path) }
        let parts = Self.split(path)
        // A bucket becomes part of the host name on AWS: nothing that could change the host.
        if let b = parts.bucket, !Self.isBucketName(b) {
            throw FTPError.invalidPath("\(b) is not a bucket name (letters, digits, dots, hyphens and underscores, 3 to 63 characters).")
        }
        return parts
    }

    static func isBucketName(_ b: String) -> Bool {
        b.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{1,62}$", options: .regularExpression) != nil
    }

    /// The service's <Error><Code>/<Message>, when the body has one.
    private func failure(_ r: HTTPReply, _ action: String) -> FTPError {
        let doc = XMLNode.parse(r.body)
        let code = doc?.name == "Error" ? doc?.value("Code") : nil
        let msg = doc?.name == "Error" ? doc?.value("Message") : nil
        return CurlHTTP.error(r, action: action, code: code, detail: msg ?? code)
    }

    // MARK: session

    func open(cancel: CancelToken) throws -> HostKeyInfo? { nil }

    func authenticate(_ c: Credentials, cancel: CancelToken) throws {
        if let name = target.awsProfile {
            // Fetched before every request, so keys that run out mid-transfer are replaced.
            http.credentials = { try AWSAuth.shared.credentials(profile: name) }
        } else {
            http.password = c.password ?? ""
            guard !http.password.isEmpty else { throw FTPError.authenticationFailed("Enter the secret access key as the password.") }
        }
        // Listing buckets proves the key and secret. A key limited to one bucket may not list
        // buckets (AccessDenied): the signature was still accepted, so that is a sign-in.
        let start = target.startPath.map(Self.split)
        let probe = start?.bucket.map { url(bucket: $0, query: [("list-type", "2"), ("max-keys", "1")]) } ?? url(bucket: nil)
        let r = try http.send("GET", probe, cancel: cancel, action: "sign in")
        if !r.ok {
            let e = failure(r, "sign in")
            if case .permissionDenied = e, XMLNode.parse(r.body)?.value("Code") == "AccessDenied" {
                Log.shared.info("s3", "Key cannot list buckets; signed in", [:])
            } else {
                throw e
            }
        }
        Log.shared.notice("s3", "Signed in", ["endpoint": .sensitive(target.endpoint),
                                              target.awsProfile == nil ? "key" : "aws profile": .sensitive(target.awsProfile ?? target.username)])
    }

    func home() throws -> String { "/" }

    // MARK: listing

    func list(_ path: String, cancel: CancelToken) throws -> [DirectoryEntry] {
        let (bucket, key) = try check(path)
        guard let bucket else { return try listBuckets(cancel) }
        let prefix = key.isEmpty ? "" : key + "/"
        var out: [DirectoryEntry] = []
        var token: String?
        repeat {
            try cancel.check()
            var q = [("list-type", "2"), ("delimiter", "/"), ("prefix", prefix)]
            if let token { q.append(("continuation-token", token)) }
            let r = try http.send("GET", url(bucket: bucket, query: q), cancel: cancel, action: "list \(path)")
            guard r.ok, let doc = XMLNode.parse(r.body) else { throw failure(r, "list \(path)") }
            for p in doc.all("CommonPrefixes") {
                guard let full = p.value("Prefix"), full.hasPrefix(prefix) else { continue }
                let name = String(full.dropFirst(prefix.count).dropLast(full.hasSuffix("/") ? 1 : 0))
                // Keys can hold "..", control characters or a "/" run; those never become entries.
                guard RemotePath.isSafeName(name) else { continue }
                out.append(DirectoryEntry(name: name, path: RemotePath.join(path, name), kind: .directory))
            }
            for o in doc.all("Contents") {
                guard let k = o.value("Key"), k.hasPrefix(prefix), k != prefix else { continue }
                let name = String(k.dropFirst(prefix.count))
                // Keys can hold "..", control characters or a "/" run; those never become entries.
                guard RemotePath.isSafeName(name) else { continue }
                out.append(DirectoryEntry(name: name, path: RemotePath.join(path, name), kind: .file,
                                          size: o.value("Size").flatMap { Int64($0) }, modified: HTTPDate.parse(o.value("LastModified"))))
            }
            token = doc.value("IsTruncated") == "true" ? doc.value("NextContinuationToken") : nil
            if out.count > 200_000 { throw FTPError.unsupported("\(path) holds more than 200,000 items; open a folder inside it.") }
        } while token != nil
        return out
    }

    private func listBuckets(_ cancel: CancelToken) throws -> [DirectoryEntry] {
        let r = try http.send("GET", url(bucket: nil), cancel: cancel, action: "list buckets")
        guard r.ok, let doc = XMLNode.parse(r.body) else {
            let e = failure(r, "list buckets")
            if case .permissionDenied = e {
                throw FTPError.permissionDenied("This key cannot list buckets. Set the host folder to /bucket-name in the host's settings.")
            }
            throw e
        }
        return doc.find("Bucket").compactMap { b in
            guard let n = b.value("Name"), RemotePath.isSafeName(n) else { return nil }
            return DirectoryEntry(name: n, path: "/" + n, kind: .directory, modified: HTTPDate.parse(b.value("CreationDate")))
        }
    }

    func stat(_ path: String) throws -> DirectoryEntry {
        let (bucket, key) = try check(path)
        guard let bucket else { return DirectoryEntry(name: "/", path: "/", kind: .directory) }
        if key.isEmpty {
            let r = try http.send("HEAD", url(bucket: bucket), action: "open \(bucket)")
            if r.status == 404 { throw FTPError.notFound(path) }
            if !r.ok && r.status != 403 { throw failure(r, "open \(bucket)") }
            return DirectoryEntry(name: bucket, path: "/" + bucket, kind: .directory)
        }
        let r = try http.send("HEAD", url(bucket: bucket, key: key), action: "check \(path)")
        if r.ok {
            return DirectoryEntry(name: RemotePath.name(path), path: path, kind: .file,
                                  size: r.header("content-length").flatMap { Int64($0) }, modified: HTTPDate.parse(r.header("last-modified")))
        }
        guard r.status == 404 else { throw failure(r, "check \(path)") }
        // No object by that name: a folder if anything sits under it.
        let q = [("list-type", "2"), ("prefix", key + "/"), ("max-keys", "1")]
        let l = try http.send("GET", url(bucket: bucket, query: q), action: "check \(path)")
        guard l.ok, let doc = XMLNode.parse(l.body) else { throw failure(l, "check \(path)") }
        guard !doc.all("Contents").isEmpty || !doc.all("CommonPrefixes").isEmpty else { throw FTPError.notFound(path) }
        return DirectoryEntry(name: RemotePath.name(path), path: path, kind: .directory)
    }

    // MARK: data

    func read(_ path: String, offset: Int64, cancel: CancelToken, sink: (UnsafeRawBufferPointer) throws -> Void) throws {
        let (bucket, key) = try check(path)
        guard let bucket, !key.isEmpty else { throw FTPError.unsupported("\(path) is a bucket, not a file.") }
        let headers = offset > 0 ? ["Range: bytes=\(offset)-"] : []
        let r = try withoutActuallyEscaping(sink) { s in
            try http.send("GET", url(bucket: bucket, key: key), headers: headers, sink: s,
                          sinkStatuses: offset > 0 ? [206] : [200], cancel: cancel, action: "download \(path)")
        }
        if offset > 0 && r.status == 416 { return }
        guard r.status == (offset > 0 ? 206 : 200) else { throw failure(r, "download \(path)") }
    }

    func write(_ path: String, offset: Int64, size: Int64?, mtime: Date?, cancel: CancelToken,
               source: (UnsafeMutableRawBufferPointer) throws -> Int) throws {
        let (bucket, key) = try check(path)
        guard let bucket, !key.isEmpty else { throw FTPError.invalidPath("Files go inside a bucket, not at the top level.") }
        guard offset == 0 else { throw FTPError.unsupported("S3 cannot append to an object.") }
        guard let size else { throw FTPError.unsupported("S3 needs the file's size before uploading.") }
        if size <= Int64(Self.partSize) {
            let r = try withoutActuallyEscaping(source) { s in
                try http.send("PUT", url(bucket: bucket, key: key), upload: (size, s), cancel: cancel, action: "upload \(path)")
            }
            guard r.ok else { throw failure(r, "upload \(path)") }
            return
        }
        try multipart(bucket: bucket, key: key, path: path, size: size, cancel: cancel, source: source)
    }

    /// Larger files go up in parts, then are joined; an abandoned upload is aborted so the
    /// service does not keep (and bill for) its parts.
    private func multipart(bucket: String, key: String, path: String, size: Int64, cancel: CancelToken,
                           source: (UnsafeMutableRawBufferPointer) throws -> Int) throws {
        let start = try http.send("POST", url(bucket: bucket, key: key, query: [("uploads", "")]), body: Data(), cancel: cancel, action: "start uploading \(path)")
        guard start.ok, let id = XMLNode.parse(start.body)?.value("UploadId") else { throw failure(start, "start uploading \(path)") }
        var etags: [String] = []
        do {
            // One buffer per upload, streamed to curl from here (no copies), so a part that
            // fails on a dropped line can be sent again without starting the file over.
            let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.partSize, alignment: 16)
            defer { buf.deallocate() }
            var sent: Int64 = 0
            while sent < size {
                try cancel.check()
                var filled = 0
                while filled < Self.partSize {
                    let n = try source(UnsafeMutableRawBufferPointer(rebasing: buf[filled...]))
                    if n == 0 { break }
                    filled += n
                }
                if filled == 0 { break }
                let q = [("partNumber", String(etags.count + 1)), ("uploadId", id)]
                var attempt = 0
                while true {
                    attempt += 1
                    var off = 0
                    do {
                        let r = try http.send("PUT", url(bucket: bucket, key: key, query: q), upload: (Int64(filled), { out in
                            let n = min(out.count, filled - off)
                            out.copyMemory(from: UnsafeRawBufferPointer(rebasing: buf[off..<(off + n)]))
                            off += n
                            return n
                        }), cancel: cancel, action: "upload part of \(path)")
                        guard r.ok, let tag = r.header("etag") else { throw failure(r, "upload part of \(path)") }
                        etags.append(tag)
                        break
                    } catch let e as FTPError where e.isTransient && attempt < 3 {
                        Log.shared.warning("s3", "Part upload failed; retrying", ["part": .plain(String(etags.count + 1)), "error": .sensitive(e.localizedDescription)])
                        Thread.sleep(forTimeInterval: Double(attempt))
                    }
                }
                sent += Int64(filled)
            }
            guard sent == size else { throw FTPError.sourceChanged("The source gave \(sent) bytes, expected \(size).") }
            var xml = "<CompleteMultipartUpload>"
            for (i, t) in etags.enumerated() {
                let tag = t.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                xml += "<Part><PartNumber>\(i + 1)</PartNumber><ETag>\(tag)</ETag></Part>"
            }
            xml += "</CompleteMultipartUpload>"
            let done = try http.send("POST", url(bucket: bucket, key: key, query: [("uploadId", id)]), headers: ["Content-Type: application/xml"],
                                     body: Data(xml.utf8), cancel: cancel, action: "finish uploading \(path)")
            // S3 can answer 200 and still report an error in the body.
            guard done.ok, XMLNode.parse(done.body)?.name != "Error" else { throw failure(done, "finish uploading \(path)") }
        } catch {
            do {
                let r = try http.send("DELETE", url(bucket: bucket, key: key, query: [("uploadId", id)]), action: "abort upload")
                if !r.ok && r.status != 404 { throw failure(r, "abort upload") }
                Log.shared.info("s3", "Unfinished multipart upload aborted", ["key": .sensitive(path)])
            } catch let abort {
                // Parts left behind are stored (and billed) until a lifecycle rule clears them.
                Log.shared.warning("s3", "Could not abort an unfinished multipart upload; its parts stay in the bucket",
                                   ["key": .sensitive(path), "uploadId": .sensitive(id), "error": .sensitive(abort.localizedDescription)])
            }
            throw error
        }
    }

    // MARK: changes

    func mkdir(_ path: String) throws {
        let (bucket, key) = try check(path)
        guard let bucket else { throw FTPError.alreadyExists("/") }
        if key.isEmpty {
            let r = try http.send("PUT", url(bucket: bucket), body: Data(), action: "create bucket \(bucket)")
            guard r.ok else { throw failure(r, "create bucket \(bucket)") }
            return
        }
        if (try? stat(path)) != nil { throw FTPError.alreadyExists(path) }
        let r = try http.send("PUT", url(bucket: bucket, key: key + "/"), body: Data(), action: "create \(path)")
        guard r.ok else { throw failure(r, "create \(path)") }
    }

    /// Objects are copied server-side and the original deleted; S3 has no rename, and no
    /// folders to rename.
    func rename(_ from: String, _ to: String) throws {
        let (fb, fk) = try check(from)
        let (tb, tk) = try check(to)
        guard let fb, let tb, !fk.isEmpty, !tk.isEmpty else { throw FTPError.unsupported("Buckets cannot be renamed.") }
        let st = try stat(from)
        guard st.kind == .file else {
            throw FTPError.unsupported("S3 has no real folders, so a folder cannot be renamed. Make the new folder and move the files into it.")
        }
        if let s = st.size, s > Self.singleLimit { throw FTPError.unsupported("S3 cannot copy objects over 5 GB in one step.") }
        if (try? stat(to)) != nil { throw FTPError.alreadyExists(to) }
        let source = "x-amz-copy-source: /\(URLText.encode(fb))\(URLText.encodePath(fk))"
        let r = try http.send("PUT", url(bucket: tb, key: tk), headers: [source], body: Data(), action: "rename \(RemotePath.name(from))")
        guard r.ok, XMLNode.parse(r.body)?.name != "Error" else { throw failure(r, "rename \(RemotePath.name(from))") }
        let d = try http.send("DELETE", url(bucket: fb, key: fk), action: "rename \(RemotePath.name(from))")
        guard d.ok else { throw failure(d, "remove the old name of \(RemotePath.name(from))") }
    }

    /// A folder is removed only when empty (its marker alone), as rmdir would.
    func remove(_ path: String, isDirectory: Bool) throws {
        let (bucket, key) = try check(path)
        guard let bucket else { throw FTPError.permissionDenied("The top level cannot be removed.") }
        if key.isEmpty {
            let r = try http.send("DELETE", url(bucket: bucket), action: "remove bucket \(bucket)")
            guard r.ok else { throw failure(r, "remove bucket \(bucket)") }
            return
        }
        if isDirectory {
            let q = [("list-type", "2"), ("prefix", key + "/"), ("max-keys", "2")]
            let l = try http.send("GET", url(bucket: bucket, query: q), action: "check \(path)")
            guard l.ok, let doc = XMLNode.parse(l.body) else { throw failure(l, "check \(path)") }
            let keys = doc.all("Contents").compactMap { $0.value("Key") }
            if keys.contains(where: { $0 != key + "/" }) { throw FTPError.notEmpty(path) }
            let r = try http.send("DELETE", url(bucket: bucket, key: key + "/"), action: "remove \(path)")
            guard r.ok || r.status == 404 else { throw failure(r, "remove \(path)") }
            return
        }
        let r = try http.send("DELETE", url(bucket: bucket, key: key), action: "remove \(path)")
        guard r.ok else { throw failure(r, "remove \(path)") }
    }

    func setModified(_ path: String, date: Date) throws {
        throw FTPError.unsupported("S3 sets an object's date itself when it is written.")
    }

    func close() { http.close() }
}

public enum S3Region {
    /// The region signing uses when the profile leaves it empty.
    public static func guess(host: String) -> String { S3Backend.defaultRegion(for: host) }
}
