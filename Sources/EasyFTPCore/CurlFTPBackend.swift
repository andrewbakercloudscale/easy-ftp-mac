import CCurl
import Foundation

public enum CurlLibrary {
    private static let once: Void = {
        curl_global_init(Int(CURL_GLOBAL_ALL))
        Log.shared.info("ftp", "libcurl initialised", ["version": .plain(version), "tls": .plain(tlsBackend)])
    }()
    public static func initialize() { _ = once }
    public static var version: String { String(cString: curl_version()) }
    public static var tlsBackend: String {
        guard let info = curl_version_info(CURLversion(rawValue: UInt32(CURLVERSION_LAST.rawValue - 1))), let ssl = info.pointee.ssl_version else { return "none" }
        return String(cString: ssl)
    }
    public static var protocols: [String] {
        guard let info = curl_version_info(CURLversion(rawValue: UInt32(CURLVERSION_LAST.rawValue - 1))), var p = info.pointee.protocols else { return [] }
        var out: [String] = []
        while let s = p.pointee { out.append(String(cString: s)); p = p.advanced(by: 1) }
        return out
    }
}

/// The context libcurl's C callbacks reach through their userdata pointer.
private final class CurlContext {
    var sink: ((UnsafeRawBufferPointer) throws -> Void)?
    var source: ((UnsafeMutableRawBufferPointer) throws -> Int)?
    var thrown: Error?
    var cancel: CancelToken?
    var responses: [String] = []
    var lastReply = ""

    func reset() {
        sink = nil; source = nil; thrown = nil; cancel = nil; responses = []; lastReply = ""
    }
}

private let curlWrite: ccurl_io_cb = { ptr, size, n, ud in
    let ctx = Unmanaged<CurlContext>.fromOpaque(ud!).takeUnretainedValue()
    let len = size * n
    guard let sink = ctx.sink, let ptr else { return len }
    do {
        try sink(UnsafeRawBufferPointer(start: ptr, count: len))
        return len
    } catch {
        ctx.thrown = error
        return 0
    }
}

private let curlRead: ccurl_io_cb = { ptr, size, n, ud in
    let ctx = Unmanaged<CurlContext>.fromOpaque(ud!).takeUnretainedValue()
    guard let source = ctx.source, let ptr else { return 0 }
    do {
        return try source(UnsafeMutableRawBufferPointer(start: ptr, count: size * n))
    } catch {
        ctx.thrown = error
        return Int(CURL_READFUNC_ABORT)
    }
}

private let curlProgress: ccurl_xfer_cb = { ud, _, _, _, _ in
    let ctx = Unmanaged<CurlContext>.fromOpaque(ud!).takeUnretainedValue()
    return ctx.cancel?.isCancelled == true ? 1 : 0
}

private let curlDebug: ccurl_debug_cb = { _, type, data, size, ud in
    guard let data, let ud else { return 0 }
    let ctx = Unmanaged<CurlContext>.fromOpaque(ud).takeUnretainedValue()
    guard type == CURLINFO_HEADER_IN || type == CURLINFO_HEADER_OUT || type == CURLINFO_TEXT else { return 0 }
    let text = String(decoding: UnsafeRawBufferPointer(start: data, count: size), as: UTF8.self)
    for raw in text.split(whereSeparator: \.isNewline) {
        var line = String(raw)
        if type == CURLINFO_HEADER_OUT {
            // Never log credentials, in any form.
            if line.uppercased().hasPrefix("PASS") { line = "PASS ********" }
            if line.uppercased().hasPrefix("USER") { Log.shared.debug("ftp", "> USER", ["user": .sensitive(String(line.dropFirst(5)))]); continue }
            Log.shared.debug("ftp", "> " + line.prefix(5), ["arg": .sensitive(String(line.dropFirst(5)))])
        } else if type == CURLINFO_HEADER_IN {
            ctx.responses.append(line)
            if ctx.responses.count > 40 { ctx.responses.removeFirst() }
            ctx.lastReply = line
            Log.shared.debug("ftp", "< " + line.prefix(4), ["text": .sensitive(String(line.dropFirst(4)))])
        } else {
            Log.shared.debug("ftp", "curl", ["info": .sensitive(line)])
        }
    }
    return 0
}

/// FTP, explicit FTPS and implicit FTPS through the system libcurl (SecureTransport, so the
/// system trust store validates certificates). TLS is required for control and data on FTPS
/// profiles, with no downgrade; plain FTP exists only behind an explicit per-profile opt-in.
final class CurlFTPBackend: RemoteBackend {
    let target: ConnectionTarget
    private var curl: UnsafeMutableRawPointer?
    private let ctx = CurlContext()
    private var password = ""
    private let errorBuffer: UnsafeMutablePointer<CChar> = {
        let p = UnsafeMutablePointer<CChar>.allocate(capacity: Int(CURL_ERROR_SIZE) + 1)
        p.initialize(repeating: 0, count: Int(CURL_ERROR_SIZE) + 1)
        return p
    }()
    private var mlsdSupported = true
    private(set) var homeDir = "/"

    init(target: ConnectionTarget) {
        self.target = target
        CurlLibrary.initialize()
    }

    deinit { close(); errorBuffer.deallocate() }

    var capabilities: Capabilities {
        [.list, .stat, .read, .write, .mkdir, .rename, .remove, .resume, .safeCommit, .chmod]
    }

    var protocolDescription: String {
        switch target.protocolKind {
        case .ftpsExplicit: return "FTPS (explicit TLS)"
        case .ftpsImplicit: return "FTPS (implicit TLS)"
        default: return "FTP (unencrypted)"
        }
    }

    private var scheme: String { target.protocolKind == .ftpsImplicit ? "ftps" : "ftp" }

    private var base: String {
        let h = target.host.contains(":") ? "[\(target.host)]" : target.host
        return "\(scheme)://\(h):\(target.port)"
    }

    /// A URL for an absolute path. "%2F" makes it absolute rather than relative to the login folder.
    private func url(_ path: String, directory: Bool = false) -> String {
        let segs = path.split(separator: "/", omittingEmptySubsequences: true).map {
            String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/;?#%")))!
        }
        var u = base + "/%2F" + segs.joined(separator: "/")
        if directory && !u.hasSuffix("/") { u += "/" }
        return u
    }

    // MARK: request plumbing

    private func prepare(_ cancel: CancelToken?) throws -> UnsafeMutableRawPointer {
        if curl == nil { curl = curl_easy_init() }
        guard let c = curl else { throw FTPError.local("libcurl could not start.") }
        curl_easy_reset(c)
        ctx.reset()
        ctx.cancel = cancel
        let ud = Unmanaged.passUnretained(ctx).toOpaque()
        ccurl_setopt_str(c, CURLOPT_USERNAME, target.username)
        ccurl_setopt_str(c, CURLOPT_PASSWORD, password)
        ccurl_setopt_long(c, CURLOPT_NOSIGNAL, 1)
        ccurl_setopt_long(c, CURLOPT_CONNECTTIMEOUT, 15)
        ccurl_setopt_long(c, CURLOPT_LOW_SPEED_LIMIT, 1)
        ccurl_setopt_long(c, CURLOPT_LOW_SPEED_TIME, 60)
        ccurl_setopt_long(c, CURLOPT_FTP_USE_EPSV, 1)
        ccurl_setopt_long(c, CURLOPT_FTP_FILEMETHOD, Int(CURLFTPMETHOD_SINGLECWD.rawValue))
        ccurl_setopt_long(c, CURLOPT_SERVER_RESPONSE_TIMEOUT, 30)
        ccurl_setopt_long(c, CURLOPT_TCP_KEEPALIVE, 1)
        // TLS: required for control and data on FTPS, peers and names always verified.
        if target.protocolKind.isEncrypted {
            // Both FTPS kinds: a refused PROT P fails the transfer instead of falling back
            // to a cleartext data channel.
            ccurl_setopt_long(c, CURLOPT_USE_SSL, curlConstant(CURLUSESSL_ALL))
        }
        if target.protocolKind == .ftpsExplicit {
            ccurl_setopt_long(c, CURLOPT_FTPSSLAUTH, Int(CURLFTPAUTH_TLS.rawValue))
        }
        if target.protocolKind.isEncrypted {
            ccurl_setopt_long(c, CURLOPT_SSL_VERIFYPEER, 1)
            ccurl_setopt_long(c, CURLOPT_SSL_VERIFYHOST, 2)
            ccurl_setopt_long(c, CURLOPT_FTP_SSL_CCC, Int(CURLFTPSSL_CCC_NONE.rawValue))
            if let ca = target.customCAPath, !ca.isEmpty { ccurl_setopt_str(c, CURLOPT_CAINFO, ca) }
        } else {
            ccurl_setopt_long(c, CURLOPT_USE_SSL, curlConstant(CURLUSESSL_NONE))
        }
        errorBuffer[0] = 0
        ccurl_setopt_ptr(c, CURLOPT_ERRORBUFFER, errorBuffer)
        ccurl_setopt_io(c, CURLOPT_WRITEFUNCTION, curlWrite)
        ccurl_setopt_ptr(c, CURLOPT_WRITEDATA, ud)
        ccurl_setopt_io(c, CURLOPT_READFUNCTION, curlRead)
        ccurl_setopt_ptr(c, CURLOPT_READDATA, ud)
        ccurl_setopt_long(c, CURLOPT_NOPROGRESS, 0)
        ccurl_setopt_xfer(c, curlProgress)
        ccurl_setopt_ptr(c, CURLOPT_XFERINFODATA, ud)
        ccurl_setopt_long(c, CURLOPT_VERBOSE, 1)
        ccurl_setopt_debug(c, curlDebug)
        ccurl_setopt_ptr(c, CURLOPT_DEBUGDATA, ud)
        return c
    }

    private func perform(_ c: UnsafeMutableRawPointer, _ action: String) throws {
        let rc = curl_easy_perform(c)
        if rc == CURLE_OK { return }
        if let t = ctx.thrown { throw t }
        throw map(rc, action: action)
    }

    private func responseCode() -> Int {
        var code = 0
        if let c = curl { ccurl_getinfo_long(c, CURLINFO_RESPONSE_CODE, &code) }
        return code
    }

    private func map(_ rc: CURLcode, action: String) -> FTPError {
        let buf = String(cString: errorBuffer)
        let detail = buf.isEmpty ? String(cString: curl_easy_strerror(rc)) : buf
        let reply = ctx.lastReply
        let code = responseCode()
        let m = "Could not \(action): \(detail)" + (reply.isEmpty ? "" : " — server: \(reply)")
        switch rc {
        case CURLE_ABORTED_BY_CALLBACK: return .cancelled
        case CURLE_COULDNT_RESOLVE_HOST, CURLE_COULDNT_CONNECT: return .connectionFailed(m)
        case CURLE_OPERATION_TIMEDOUT: return .timeout(m)
        case CURLE_LOGIN_DENIED: return .authenticationFailed(m)
        case CURLE_PEER_FAILED_VERIFICATION, CURLE_SSL_CONNECT_ERROR, CURLE_SSL_CACERT_BADFILE, CURLE_USE_SSL_FAILED,
             CURLE_SSL_CERTPROBLEM, CURLE_SSL_CIPHER, CURLE_SSL_ISSUER_ERROR, CURLE_SSL_SHUTDOWN_FAILED:
            return .tlsFailure(m)
        case CURLE_REMOTE_FILE_NOT_FOUND: return .notFound(m)
        case CURLE_REMOTE_ACCESS_DENIED: return code == 530 ? .authenticationFailed(m) : .permissionDenied(m)
        case CURLE_REMOTE_DISK_FULL: return .diskFull(m)
        case CURLE_RECV_ERROR, CURLE_SEND_ERROR, CURLE_PARTIAL_FILE, CURLE_GOT_NOTHING, CURLE_FTP_ACCEPT_TIMEOUT,
             CURLE_FTP_CANT_GET_HOST, CURLE_FTP_WEIRD_PASV_REPLY, CURLE_FTP_WEIRD_227_FORMAT:
            return .connectionLost(m)
        default:
            return mapReply(code, m)
        }
    }

    private func mapReply(_ code: Int, _ m: String) -> FTPError {
        let low = ctx.lastReply.lowercased()
        switch code {
        case 530: return .authenticationFailed(m)
        case 421: return .connectionLost(m)
        case 452, 552: return .diskFull(m)
        case 553: return .invalidPath(m)
        case 550:
            if low.contains("exist") && !low.contains("not exist") && !low.contains("no such") { return .alreadyExists(m) }
            if low.contains("denied") || low.contains("permission") { return .permissionDenied(m) }
            if low.contains("not empty") { return .notEmpty(m) }
            return .notFound(m)
        default: return .protocolError(code: code, message: m)
        }
    }

    /// Runs raw FTP commands (RNFR/RNTO, MKD, DELE, RMD). Paths were checked for CR/LF first,
    /// which is what would let a name smuggle in a second command.
    private func quote(_ commands: [String], action: String) throws {
        for cmd in commands where RemotePath.hasControlBreak(cmd) { throw FTPError.invalidPath(cmd) }
        let c = try prepare(nil)
        var list: UnsafeMutablePointer<curl_slist>?
        for cmd in commands { list = curl_slist_append(list, cmd) }
        defer { curl_slist_free_all(list) }
        ccurl_setopt_str(c, CURLOPT_URL, base + "/")
        ccurl_setopt_long(c, CURLOPT_NOBODY, 1)
        ccurl_setopt_ptr(c, CURLOPT_QUOTE, list)
        try perform(c, action)
    }

    // MARK: RemoteBackend

    func open(cancel: CancelToken) throws -> HostKeyInfo? {
        if target.protocolKind == .ftp {
            Log.shared.warning("ftp", "Plain FTP: credentials and data are unencrypted", ["endpoint": .sensitive(target.endpoint)])
        }
        return nil
    }

    func authenticate(_ c: Credentials, cancel: CancelToken) throws {
        password = c.password ?? ""
        let started = Date()
        let h = try prepare(cancel)
        var list: UnsafeMutablePointer<curl_slist>?
        list = curl_slist_append(list, "PWD")
        defer { curl_slist_free_all(list) }
        ccurl_setopt_str(h, CURLOPT_URL, base + "/")
        ccurl_setopt_long(h, CURLOPT_NOBODY, 1)
        ccurl_setopt_ptr(h, CURLOPT_QUOTE, list)
        try perform(h, "sign in")
        if let pwd = ctx.responses.last(where: { $0.hasPrefix("257") }), let a = pwd.firstIndex(of: "\""),
           let b = pwd[pwd.index(after: a)...].firstIndex(of: "\"") {
            homeDir = String(pwd[pwd.index(after: a)..<b])
        }
        var tls: UnsafeMutablePointer<CChar>?
        ccurl_getinfo_str(h, CURLINFO_SCHEME, &tls)
        Log.shared.notice("ftp", "Signed in", ["endpoint": .sensitive(target.endpoint), "user": .sensitive(target.username),
                                                "protocol": .plain(protocolDescription), "ms": .plain(String(Int(Date().timeIntervalSince(started) * 1000)))])
    }

    func home() throws -> String { homeDir.hasPrefix("/") ? homeDir : "/" }

    func list(_ path: String, cancel: CancelToken) throws -> [DirectoryEntry] {
        guard RemotePath.isSafePath(path) else { throw FTPError.invalidPath(path) }
        if mlsdSupported {
            do {
                let text = try fetchListing(path, command: "MLSD", cancel: cancel)
                return FTPListParser.mlsd(text, in: path)
            } catch let e as FTPError {
                if case .cancelled = e { throw e }
                if case .protocolError(let code, _) = e, (500...504).contains(code) {
                    mlsdSupported = false
                    Log.shared.info("ftp", "Server has no MLSD; using LIST")
                } else if case .notFound = e { throw e } else if case .permissionDenied = e { throw e } else if e.isTransient || e.isSecurity { throw e } else {
                    mlsdSupported = false
                    Log.shared.info("ftp", "MLSD failed; falling back to LIST", ["reason": .plain(e.detail)])
                }
            }
        }
        let text = try fetchListing(path, command: "LIST -a", cancel: cancel)
        return FTPListParser.list(text, in: path)
    }

    private func fetchListing(_ path: String, command: String, cancel: CancelToken) throws -> String {
        let c = try prepare(cancel)
        var data = Data()
        ctx.sink = { buf in
            data.append(contentsOf: buf)
            if data.count > 64 * 1024 * 1024 { throw FTPError.unsupported("The folder listing is larger than 64 MB.") }
        }
        ccurl_setopt_str(c, CURLOPT_URL, url(path, directory: true))
        ccurl_setopt_str(c, CURLOPT_CUSTOMREQUEST, command)
        try perform(c, "list \(path)")
        return String(decoding: data, as: UTF8.self)
    }

    func stat(_ path: String) throws -> DirectoryEntry {
        guard RemotePath.isSafePath(path) else { throw FTPError.invalidPath(path) }
        if path == "/" { return DirectoryEntry(name: "/", path: "/", kind: .directory) }
        let parent = RemotePath.parent(path), name = RemotePath.name(path)
        let entries: [DirectoryEntry]
        do { entries = try list(parent, cancel: CancelToken()) } catch FTPError.notFound { throw FTPError.notFound(path) }
        guard let e = entries.first(where: { $0.name == name }) else { throw FTPError.notFound(path) }
        return e
    }

    func read(_ path: String, offset: Int64, cancel: CancelToken, sink: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard RemotePath.isSafePath(path) else { throw FTPError.invalidPath(path) }
        let c = try prepare(cancel)
        try withoutActuallyEscaping(sink) { s in
            ctx.sink = s
            defer { ctx.sink = nil }
            ccurl_setopt_str(c, CURLOPT_URL, url(path))
            if offset > 0 { ccurl_setopt_off(c, CURLOPT_RESUME_FROM_LARGE, curl_off_t(offset)) }
            try perform(c, "download \(path)")
        }
    }

    func write(_ path: String, offset: Int64, size: Int64?, mtime: Date?, cancel: CancelToken,
               source: (UnsafeMutableRawBufferPointer) throws -> Int) throws {
        guard RemotePath.isSafePath(path) else { throw FTPError.invalidPath(path) }
        let c = try prepare(cancel)
        try withoutActuallyEscaping(source) { s in
            ctx.source = s
            defer { ctx.source = nil }
            ccurl_setopt_str(c, CURLOPT_URL, url(path))
            ccurl_setopt_long(c, CURLOPT_UPLOAD, 1)
            if let size { ccurl_setopt_off(c, CURLOPT_INFILESIZE_LARGE, curl_off_t(size - offset)) }
            if offset > 0 { ccurl_setopt_long(c, CURLOPT_APPEND, 1) }
            try perform(c, "upload \(path)")
        }
        if let mtime { try? setModified(path, date: mtime) }
    }

    func mkdir(_ path: String) throws {
        guard RemotePath.isSafePath(path) else { throw FTPError.invalidPath(path) }
        try quote(["MKD " + path], action: "create folder \(path)")
    }

    func rename(_ from: String, _ to: String) throws {
        guard RemotePath.isSafePath(from), RemotePath.isSafePath(to) else { throw FTPError.invalidPath(to) }
        try quote(["RNFR " + from, "RNTO " + to], action: "rename \(from)")
    }

    func remove(_ path: String, isDirectory: Bool) throws {
        guard RemotePath.isSafePath(path), path != "/" else { throw FTPError.invalidPath(path) }
        try quote([(isDirectory ? "RMD " : "DELE ") + path], action: "delete \(path)")
    }

    func setModified(_ path: String, date: Date) throws {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMddHHmmss"
        do { try quote(["MFMT \(f.string(from: date)) \(path)"], action: "set the date on \(path)") } catch {
            Log.shared.debug("ftp", "Server did not accept MFMT; modification time not preserved")
        }
    }

    func setPermissions(_ path: String, mode: UInt32) throws {
        guard mode <= 0o777 else { throw FTPError.invalidPath("Permissions must be between 000 and 777.") }
        let octal = String(format: "%03o", mode)
        do {
            try quote(["SITE CHMOD \(octal) \(path)"], action: "change permissions on \(path)")
        } catch FTPError.protocolError(let code, let message) where code == 500 || code == 502 || code == 504 {
            throw FTPError.unsupported("This FTP server does not support SITE CHMOD (\(code) \(message)).")
        }
        Log.shared.info("ftp", "Permissions changed", ["path": .sensitive(path), "mode": .plain(octal)])
    }

    func close() {
        if let c = curl { curl_easy_cleanup(c); curl = nil }
        password = ""
    }
}

/// Parses FTP directory listings. MLSD is standard and preferred; LIST output is whatever the
/// server's `ls` prints, so only the common Unix and Windows/IIS shapes are understood and
/// anything else is skipped rather than guessed.
public enum FTPListParser {
    public static func mlsd(_ text: String, in dir: String) -> [DirectoryEntry] {
        text.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = String(raw)
            guard let sp = line.firstIndex(of: " ") else { return nil }
            let facts = line[..<sp], name = String(line[line.index(after: sp)...])
            guard RemotePath.isSafeName(name) else { return nil }
            var type = "file", size: Int64?, modified: Date?, mode: String?
            for f in facts.split(separator: ";") {
                let kv = f.split(separator: "=", maxSplits: 1)
                guard kv.count == 2 else { continue }
                switch kv[0].lowercased() {
                case "type": type = kv[1].lowercased()
                case "size", "sizd": size = Int64(kv[1])
                case "modify": modified = parseMLSDTime(String(kv[1]))
                case "unix.mode": mode = String(kv[1])
                default: break
                }
            }
            if type == "cdir" || type == "pdir" { return nil }
            let kind: EntryKind = type == "dir" ? .directory : type.hasPrefix("os.unix=symlink") || type.hasPrefix("os.unix=slink") ? .symlink : type == "file" ? .file : .other
            let perms = mode.flatMap { UInt32($0, radix: 8) }.map { permissionString($0 & 0o777, kind: kind) }
            return DirectoryEntry(name: name, path: RemotePath.join(dir, name), kind: kind,
                                  size: kind == .directory ? nil : size, modified: modified, permissions: perms)
        }
    }

    static func parseMLSDTime(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMddHHmmss"
        return f.date(from: String(s.prefix(14)))
    }

    public static func list(_ text: String, in dir: String) -> [DirectoryEntry] {
        text.split(whereSeparator: \.isNewline).compactMap { parseUnix(String($0), dir) ?? parseWindows(String($0), dir) }
    }

    static func parseUnix(_ line: String, _ dir: String) -> DirectoryEntry? {
        // drwxr-xr-x  2 owner group  4096 Jan  1 12:00 name
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 9, let t = parts[0].first, "-dlbcps".contains(t), parts[0].count >= 10 else { return nil }
        guard let size = Int64(parts[4]) else { return nil }
        // The name starts after the 8th field; keep its internal spaces.
        var idx = line.startIndex
        var field = 0
        var inSpace = true
        for i in line.indices {
            let sp = line[i] == " "
            if inSpace && !sp { field += 1; if field == 9 { idx = i; break } }
            inSpace = sp
        }
        guard field == 9 else { return nil }
        var name = String(line[idx...])
        var target: String?
        let kind: EntryKind = t == "d" ? .directory : t == "l" ? .symlink : t == "-" ? .file : .other
        if kind == .symlink, let r = name.range(of: " -> ") {
            target = String(name[r.upperBound...])
            name = String(name[..<r.lowerBound])
        }
        guard RemotePath.isSafeName(name) else { return nil }
        let date = parseLsDate(month: String(parts[5]), day: String(parts[6]), yearOrTime: String(parts[7]))
        return DirectoryEntry(name: name, path: RemotePath.join(dir, name), kind: kind, size: kind == .directory ? nil : size,
                              modified: date, permissions: String(parts[0].prefix(10)), linkTarget: target)
    }

    static func parseLsDate(month: String, day: String, yearOrTime: String) -> Date? {
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        guard let m = months.firstIndex(of: month.lowercased().prefix(3).description), let d = Int(day) else { return nil }
        var c = DateComponents()
        c.month = m + 1
        c.day = d
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        if yearOrTime.contains(":") {
            let hm = yearOrTime.split(separator: ":")
            guard hm.count == 2, let h = Int(hm[0]), let mi = Int(hm[1]), (0..<24).contains(h), (0..<60).contains(mi) else { return nil }
            c.hour = h; c.minute = mi
            let now = Date()
            c.year = cal.component(.year, from: now)
            if let dt = cal.date(from: c), dt > now.addingTimeInterval(86400 * 2) { c.year! -= 1 }
        } else {
            c.year = Int(yearOrTime)
        }
        return cal.date(from: c)
    }

    static func parseWindows(_ line: String, _ dir: String) -> DirectoryEntry? {
        // 01-15-24  10:30AM       <DIR>          name   |   01-15-24  10:30AM   1234 name
        let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
        guard parts.count == 4, parts[0].count == 8, parts[0].contains("-") else { return nil }
        // IIS pads columns; the name starts at the first non-space.
        let name = String(parts[3].drop { $0 == " " })
        guard RemotePath.isSafeName(name) else { return nil }
        let isDir = parts[2] == "<DIR>"
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd-yy hh:mma"
        return DirectoryEntry(name: name, path: RemotePath.join(dir, name), kind: isDir ? .directory : .file,
                              size: isDir ? nil : Int64(parts[2]), modified: f.date(from: "\(parts[0]) \(parts[1])"))
    }
}

/// curl's headers declare some options as a C enum in one macOS SDK and as plain integer
/// macros in the next (CURLUSESSL_* became `Int` with the macOS 27.3 SDK), so the same
/// source builds against both.
@inline(__always) func curlConstant<T: BinaryInteger>(_ v: T) -> Int { Int(v) }
@inline(__always) func curlConstant<T: RawRepresentable>(_ v: T) -> Int where T.RawValue: BinaryInteger { Int(v.rawValue) }
