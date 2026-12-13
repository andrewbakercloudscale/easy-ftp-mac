import CCurl
import Foundation

/// One HTTP exchange: status, response headers (lowercased names) and, when no sink took it, the body.
struct HTTPReply {
    var status: Int
    var headers: [String: String]
    var body: Data

    func header(_ name: String) -> String? { headers[name.lowercased()] }
    var ok: Bool { (200..<300).contains(status) }
}

/// The context libcurl's C callbacks reach through their userdata pointer.
private final class HTTPContext {
    var sink: ((UnsafeRawBufferPointer) throws -> Void)?
    /// Statuses whose body goes to `sink`; any other body is kept for the error message.
    var sinkStatuses: Set<Int> = []
    var source: ((UnsafeMutableRawBufferPointer) throws -> Int)?
    var thrown: Error?
    var cancel: CancelToken?
    var status = 0
    var headers: [String: String] = [:]
    var body = Data()

    func reset() {
        sink = nil; sinkStatuses = []; source = nil; thrown = nil; cancel = nil
        status = 0; headers = [:]; body = Data()
    }
}

/// Bodies kept in memory (listings, error documents) stop here.
private let maxBufferedBody = 64 << 20

private let httpHeader: ccurl_io_cb = { ptr, size, n, ud in
    let ctx = Unmanaged<HTTPContext>.fromOpaque(ud!).takeUnretainedValue()
    let len = size * n
    guard let ptr else { return len }
    let line = String(decoding: UnsafeRawBufferPointer(start: ptr, count: len), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if line.hasPrefix("HTTP/") {
        // A new status line (after 100 Continue or an auth round) starts the headers over.
        ctx.headers = [:]
        let parts = line.split(separator: " ")
        ctx.status = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
    } else if let i = line.firstIndex(of: ":") {
        ctx.headers[line[..<i].lowercased()] = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
    }
    return len
}

private let httpWrite: ccurl_io_cb = { ptr, size, n, ud in
    let ctx = Unmanaged<HTTPContext>.fromOpaque(ud!).takeUnretainedValue()
    let len = size * n
    guard let ptr else { return len }
    let buf = UnsafeRawBufferPointer(start: ptr, count: len)
    if let sink = ctx.sink, ctx.sinkStatuses.contains(ctx.status) {
        do { try sink(buf) } catch { ctx.thrown = error; return 0 }
        return len
    }
    guard ctx.body.count + len <= maxBufferedBody else {
        ctx.thrown = FTPError.protocolError(code: ctx.status, message: "The server's reply was larger than \(maxBufferedBody >> 20) MB.")
        return 0
    }
    ctx.body.append(contentsOf: buf)
    return len
}

private let httpRead: ccurl_io_cb = { ptr, size, n, ud in
    let ctx = Unmanaged<HTTPContext>.fromOpaque(ud!).takeUnretainedValue()
    guard let source = ctx.source, let ptr else { return 0 }
    do {
        return try source(UnsafeMutableRawBufferPointer(start: ptr, count: size * n))
    } catch {
        ctx.thrown = error
        return Int(CURL_READFUNC_ABORT)
    }
}

private let httpProgress: ccurl_xfer_cb = { ud, _, _, _, _ in
    let ctx = Unmanaged<HTTPContext>.fromOpaque(ud!).takeUnretainedValue()
    return ctx.cancel?.isCancelled == true ? 1 : 0
}

/// HTTPS requests through the system libcurl, for the S3 and WebDAV backends. Only https is
/// allowed (redirects included), certificates and host names are always verified, and the
/// secret never reaches the log.
final class CurlHTTP {
    enum Signing {
        /// Basic, sent up front (TLS only, so never in the clear); Digest when the server asks
        /// for nothing else.
        case basicOrDigest
        /// AWS Signature V4 for S3, with the access key as user and the secret as password.
        case awsSigV4(region: String)
    }

    var user: String
    var password = ""
    /// AWS: the session token that comes with short-lived keys.
    var sessionToken: String?
    /// AWS: asked before every request for keys, for a profile whose keys run out and are renewed.
    var credentials: (() throws -> AWSCredentials)?
    let signing: Signing
    let caPath: String?
    let logCategory: String
    /// Set when a server refused Basic and offered only Digest.
    private var useDigest = false
    private var curl: UnsafeMutableRawPointer?
    private let ctx = HTTPContext()
    private let errorBuffer: UnsafeMutablePointer<CChar> = {
        let p = UnsafeMutablePointer<CChar>.allocate(capacity: Int(CURL_ERROR_SIZE) + 1)
        p.initialize(repeating: 0, count: Int(CURL_ERROR_SIZE) + 1)
        return p
    }()

    init(user: String, signing: Signing, caPath: String?, logCategory: String) {
        self.user = user
        self.signing = signing
        self.caPath = caPath
        self.logCategory = logCategory
        CurlLibrary.initialize()
    }

    deinit {
        if let c = curl { curl_easy_cleanup(c) }
        errorBuffer.deallocate()
    }

    func close() {
        if let c = curl { curl_easy_cleanup(c); curl = nil }
    }

    /// Sends one request. `upload` streams a body of known size; `body` sends bytes in memory.
    /// With a `sink`, the body of a reply whose status is in `sinkStatuses` streams there;
    /// every other body is returned in the reply.
    func send(_ method: String, _ url: String, headers: [String] = [], body: Data? = nil,
              upload: (size: Int64, source: (UnsafeMutableRawBufferPointer) throws -> Int)? = nil,
              sink: ((UnsafeRawBufferPointer) throws -> Void)? = nil, sinkStatuses: Set<Int> = [200],
              cancel: CancelToken? = nil, action: String) throws -> HTTPReply {
        let r = try exchange(method, url, headers: headers, body: body, upload: upload, sink: sink, sinkStatuses: sinkStatuses, cancel: cancel, action: action)
        if r.status == 401, case .basicOrDigest = signing, !useDigest, upload == nil,
           let offer = r.header("www-authenticate")?.lowercased(), offer.contains("digest"), !offer.contains("basic") {
            useDigest = true
            Log.shared.info(logCategory, "Server wants Digest sign-in", [:])
            return try exchange(method, url, headers: headers, body: body, upload: upload, sink: sink, sinkStatuses: sinkStatuses, cancel: cancel, action: action)
        }
        return r
    }

    private func exchange(_ method: String, _ url: String, headers: [String], body: Data?,
                          upload: (size: Int64, source: (UnsafeMutableRawBufferPointer) throws -> Int)?,
                          sink: ((UnsafeRawBufferPointer) throws -> Void)?, sinkStatuses: Set<Int>,
                          cancel: CancelToken?, action: String) throws -> HTTPReply {
        guard url.hasPrefix("https://") else { throw FTPError.invalidPath("Only HTTPS is allowed.") }
        if curl == nil { curl = curl_easy_init() }
        guard let c = curl else { throw FTPError.local("libcurl could not start.") }
        curl_easy_reset(c)
        ctx.reset()
        ctx.cancel = cancel
        ctx.sink = sink
        ctx.sinkStatuses = sinkStatuses
        let ud = Unmanaged.passUnretained(ctx).toOpaque()
        ccurl_setopt_str(c, CURLOPT_URL, url)
        ccurl_setopt_str(c, CURLOPT_PROTOCOLS_STR, "https")
        ccurl_setopt_str(c, CURLOPT_REDIR_PROTOCOLS_STR, "https")
        ccurl_setopt_long(c, CURLOPT_FOLLOWLOCATION, 0)
        ccurl_setopt_long(c, CURLOPT_NOSIGNAL, 1)
        ccurl_setopt_long(c, CURLOPT_CONNECTTIMEOUT, 15)
        ccurl_setopt_long(c, CURLOPT_LOW_SPEED_LIMIT, 1)
        ccurl_setopt_long(c, CURLOPT_LOW_SPEED_TIME, 60)
        ccurl_setopt_long(c, CURLOPT_TCP_KEEPALIVE, 1)
        ccurl_setopt_long(c, CURLOPT_SSL_VERIFYPEER, 1)
        ccurl_setopt_long(c, CURLOPT_SSL_VERIFYHOST, 2)
        if let ca = caPath, !ca.isEmpty { ccurl_setopt_str(c, CURLOPT_CAINFO, ca) }
        if let credentials {
            let k = try credentials()
            user = k.accessKeyID
            password = k.secretAccessKey
            sessionToken = k.sessionToken
        }
        ccurl_setopt_str(c, CURLOPT_USERNAME, user)
        ccurl_setopt_str(c, CURLOPT_PASSWORD, password)
        var list: UnsafeMutablePointer<curl_slist>?
        defer { curl_slist_free_all(list) }
        switch signing {
        case .basicOrDigest:
            ccurl_setopt_long(c, CURLOPT_HTTPAUTH, useDigest ? ccurl_auth_digest() : ccurl_auth_basic())
        case .awsSigV4(let region):
            ccurl_setopt_str(c, CURLOPT_AWS_SIGV4, "aws:amz:\(region):s3")
            // The body streams, so it is not part of the signature; TLS protects it in transit
            // and the transfer engine checks the size (and SHA-256 where it can) afterwards.
            list = curl_slist_append(list, "x-amz-content-sha256: UNSIGNED-PAYLOAD")
            // Signed with the rest: curl signs every header it is given.
            if let t = sessionToken, !t.isEmpty {
                guard !RemotePath.hasControlBreak(t) else { throw FTPError.authenticationFailed("The AWS session token held a line break.") }
                list = curl_slist_append(list, "x-amz-security-token: \(t)")
            }
        }
        for h in headers {
            guard !RemotePath.hasControlBreak(h) else { throw FTPError.invalidPath("A request header held a line break.") }
            list = curl_slist_append(list, h)
        }

        if method == "HEAD" {
            ccurl_setopt_long(c, CURLOPT_NOBODY, 1)
        } else if method != "GET" {
            ccurl_setopt_str(c, CURLOPT_CUSTOMREQUEST, method)
        }
        if let body {
            // Copied into curl, so it can be resent after an auth round or a redirect.
            ccurl_setopt_off(c, CURLOPT_POSTFIELDSIZE_LARGE, curl_off_t(body.count))
            _ = body.withUnsafeBytes { ccurl_setopt_ptr(c, CURLOPT_COPYPOSTFIELDS, UnsafeMutableRawPointer(mutating: $0.baseAddress ?? UnsafeRawPointer(bitPattern: 1)!)) }
            if method == "GET" || method == "HEAD" { throw FTPError.local("A \(method) request cannot carry a body.") }
            if !headers.contains(where: { $0.lowercased().hasPrefix("content-type:") }) { list = curl_slist_append(list, "Content-Type:") }
        } else if let upload {
            ctx.source = upload.source
            ccurl_setopt_long(c, CURLOPT_UPLOAD, 1)
            ccurl_setopt_off(c, CURLOPT_INFILESIZE_LARGE, curl_off_t(upload.size))
            // A streamed body cannot be sent twice; with Digest, 100-continue lets the server
            // refuse before any of it is read.
            if !useDigest { list = curl_slist_append(list, "Expect:") }
        }
        ccurl_setopt_ptr(c, CURLOPT_HTTPHEADER, list)

        errorBuffer[0] = 0
        ccurl_setopt_ptr(c, CURLOPT_ERRORBUFFER, errorBuffer)
        ccurl_setopt_io(c, CURLOPT_HEADERFUNCTION, httpHeader)
        ccurl_setopt_ptr(c, CURLOPT_HEADERDATA, ud)
        ccurl_setopt_io(c, CURLOPT_WRITEFUNCTION, httpWrite)
        ccurl_setopt_ptr(c, CURLOPT_WRITEDATA, ud)
        ccurl_setopt_io(c, CURLOPT_READFUNCTION, httpRead)
        ccurl_setopt_ptr(c, CURLOPT_READDATA, ud)
        ccurl_setopt_long(c, CURLOPT_NOPROGRESS, 0)
        ccurl_setopt_xfer(c, httpProgress)
        ccurl_setopt_ptr(c, CURLOPT_XFERINFODATA, ud)

        let started = Date()
        let rc = curl_easy_perform(c)
        let reply = HTTPReply(status: ctx.status, headers: ctx.headers, body: ctx.body)
        let ms = String(Int(Date().timeIntervalSince(started) * 1000))
        ctx.sink = nil
        ctx.source = nil
        if rc != CURLE_OK {
            if let t = ctx.thrown { throw t }
            throw map(rc, action: action)
        }
        Log.shared.debug(logCategory, "\(method) \(reply.status)", ["action": .sensitive(action), "ms": .plain(ms)])
        return reply
    }

    private func map(_ rc: CURLcode, action: String) -> FTPError {
        let buf = String(cString: errorBuffer)
        let detail = buf.isEmpty ? String(cString: curl_easy_strerror(rc)) : buf
        let m = "Could not \(action): \(detail)"
        switch rc {
        case CURLE_ABORTED_BY_CALLBACK: return .cancelled
        case CURLE_COULDNT_RESOLVE_HOST, CURLE_COULDNT_CONNECT: return .connectionFailed(m)
        case CURLE_OPERATION_TIMEDOUT: return .timeout(m)
        case CURLE_LOGIN_DENIED: return .authenticationFailed(m)
        // Certificate problems are security failures; a handshake cut short is just a dropped line.
        case CURLE_PEER_FAILED_VERIFICATION, CURLE_SSL_CACERT_BADFILE, CURLE_SSL_CERTPROBLEM, CURLE_SSL_CIPHER,
             CURLE_SSL_ISSUER_ERROR, CURLE_SSL_PINNEDPUBKEYNOTMATCH:
            return .tlsFailure(m)
        case CURLE_UNSUPPORTED_PROTOCOL: return .invalidPath(m)
        case CURLE_RECV_ERROR, CURLE_SEND_ERROR, CURLE_PARTIAL_FILE, CURLE_GOT_NOTHING, CURLE_SSL_CONNECT_ERROR,
             CURLE_SSL_SHUTDOWN_FAILED, CURLE_HTTP2, CURLE_HTTP2_STREAM, CURLE_HTTP3:
            return .connectionLost(m)
        default: return .protocolError(code: Int(rc.rawValue), message: m)
        }
    }

    /// An error for a reply that was not what the request needed. `detail` is the service's own
    /// message, when it gave one.
    static func error(_ r: HTTPReply, action: String, code: String? = nil, detail: String? = nil) -> FTPError {
        let m = "Could not \(action): HTTP \(r.status)" + (detail.map { " — \($0)" } ?? "")
        switch code {
        case "InvalidAccessKeyId", "SignatureDoesNotMatch", "InvalidToken", "ExpiredToken":
            return .authenticationFailed(m)
        case "BucketNotEmpty": return .notEmpty(m)
        case "NoSuchBucket", "NoSuchKey": return .notFound(m)
        case "BucketAlreadyExists", "BucketAlreadyOwnedByYou": return .alreadyExists(m)
        default: break
        }
        switch r.status {
        case 401: return .authenticationFailed(m)
        case 403, 423: return .permissionDenied(m)
        case 404, 410: return .notFound(m)
        case 412: return .alreadyExists(m)
        case 413: return .unsupported(m)
        case 507: return .diskFull(m)
        case 408, 429, 500, 502, 503, 504: return .connectionLost(m)
        case 301, 307:
            // Settings, not the network: retrying cannot help.
            if let region = r.header("x-amz-bucket-region") {
                return .unsupported("This bucket is in the \(region) region. Set Region to \(region) in the host's settings.")
            }
            return .unsupported(m + " (the service redirected; check the endpoint and region)")
        default: return .protocolError(code: r.status, message: m)
        }
    }
}

/// Percent-encoding for HTTP paths: everything but RFC 3986 unreserved characters.
enum URLText {
    static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func encode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s
    }

    /// An absolute path, each segment encoded, keeping the slashes.
    /// A trailing slash is kept: S3 folder markers are keys that end in one.
    static func encodePath(_ path: String) -> String {
        let p = "/" + path.split(separator: "/", omittingEmptySubsequences: true).map { encode(String($0)) }.joined(separator: "/")
        return path.hasSuffix("/") && p != "/" ? p + "/" : p
    }

    static func query(_ items: [(String, String)]) -> String {
        items.sorted { $0.0 < $1.0 }.map { "\(encode($0.0))=\(encode($0.1))" }.joined(separator: "&")
    }
}

/// A small XML tree, namespaces stripped to local names, for S3 and WebDAV replies.
final class XMLNode {
    let name: String
    var text = ""
    var children: [XMLNode] = []

    init(name: String) { self.name = name }

    func child(_ n: String) -> XMLNode? { children.first { $0.name == n } }
    func all(_ n: String) -> [XMLNode] { children.filter { $0.name == n } }
    func value(_ n: String) -> String? { child(n)?.text }
    /// Every descendant with this name, depth first.
    func find(_ n: String) -> [XMLNode] {
        var out: [XMLNode] = []
        for c in children {
            if c.name == n { out.append(c) }
            out += c.find(n)
        }
        return out
    }

    static func parse(_ data: Data) -> XMLNode? {
        let p = XMLParser(data: data)
        let b = Builder()
        p.delegate = b
        p.shouldProcessNamespaces = true
        // No external entities or DTDs from a server.
        p.shouldResolveExternalEntities = false
        guard p.parse() else { return nil }
        return b.root
    }

    private final class Builder: NSObject, XMLParserDelegate {
        var root: XMLNode?
        var stack: [XMLNode] = []

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes: [String: String] = [:]) {
            let n = XMLNode(name: elementName)
            if let top = stack.last { top.children.append(n) } else { root = n }
            stack.append(n)
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            _ = stack.popLast()
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            stack.last?.text += string
        }
    }
}

enum HTTPDate {
    private static let rfc1123: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f
    }()

    private static let isoFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let iso = ISO8601DateFormatter()
    /// Formatters are not thread-safe to share; every backend call runs on its connection's
    /// thread, but several connections parse at once.
    private static let lock = NSLock()

    static func parse(_ s: String?) -> Date? {
        guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        // S3 listings use ISO 8601; WebDAV and HTTP headers use RFC 1123.
        if s.contains("T") && !s.contains(",") {
            return isoFraction.date(from: s) ?? iso.date(from: s)
        }
        return rfc1123.date(from: s) ?? isoFraction.date(from: s) ?? iso.date(from: s)
    }
}
