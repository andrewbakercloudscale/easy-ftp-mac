import CryptoKit
import Foundation
import os

/// One value attached to a log line. `sensitive` values (user names, hosts, paths) are written
/// to the local log in full so the owner can debug, and replaced by stable tokens in any export
/// unless the user chooses to include them. Secrets (passwords, passphrases, prompt replies)
/// are never logged at all: there is no case for them.
public enum LogValue: Sendable, Codable, Equatable {
    case plain(String)
    case sensitive(String)

    // On disk: a plain value is a string; a sensitive one is {"s": "..."}.
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { self = .plain(s); return }
        let o = try c.decode([String: String].self)
        self = .sensitive(o["s"] ?? "")
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .plain(let s): try c.encode(s)
        case .sensitive(let s): try c.encode(["s": s])
        }
    }

    public var raw: String {
        switch self {
        case .plain(let s), .sensitive(let s): return s
        }
    }
}

public enum LogLevel: Int, Sendable, Codable, Comparable, CaseIterable, Identifiable {
    case debug = 0, info, notice, warning, error, fault
    public static func < (a: LogLevel, b: LogLevel) -> Bool { a.rawValue < b.rawValue }
    public var id: Int { rawValue }
    public var name: String {
        switch self {
        case .debug: return "DEBUG"
        case .info: return "INFO"
        case .notice: return "NOTICE"
        case .warning: return "WARN"
        case .error: return "ERROR"
        case .fault: return "FAULT"
        }
    }
    /// For pickers: "Info and above".
    public var title: String {
        switch self {
        case .debug: return "Everything (debug)"
        case .info: return "Info and above"
        case .notice: return "Notices and above"
        case .warning: return "Warnings and errors"
        case .error: return "Errors only"
        case .fault: return "Faults only"
        }
    }
    var osType: OSLogType {
        switch self {
        case .debug: return .debug
        case .info, .notice: return .info
        case .warning: return .default
        case .error: return .error
        case .fault: return .fault
        }
    }
}

public struct LogEntry: Sendable, Codable, Identifiable, Equatable {
    public let id: UInt64
    public let date: Date
    public let level: LogLevel
    public let category: String
    public let message: String
    public let fields: [String: LogValue]

    /// One line for the local log file: everything, in full.
    public var line: String {
        let f = fields.keys.sorted().map { "\($0)=\(Log.quote(fields[$0]!.raw))" }.joined(separator: " ")
        return "\(Log.stamp(date)) \(level.name.padding(toLength: 6, withPad: " ", startingAt: 0)) [\(category)] \(message)\(f.isEmpty ? "" : " " + f)"
    }

    /// One line for an export: sensitive values become tokens unless `include` is set.
    public func exportLine(redactor: Redactor) -> String {
        let f = fields.keys.sorted().map { key -> String in
            let v = fields[key]!
            switch v {
            case .plain(let s): return "\(key)=\(Log.quote(redactor.scrub(s)))"
            case .sensitive(let s): return "\(key)=\(Log.quote(redactor.token(s, kind: key)))"
            }
        }.joined(separator: " ")
        return "\(Log.stamp(date)) \(level.name.padding(toLength: 6, withPad: " ", startingAt: 0)) [\(category)] \(redactor.scrub(message))\(f.isEmpty ? "" : " " + f)"
    }
}

/// Replaces sensitive values in an export with tokens that stay the same within one export
/// (so "host#a1f2 failed 3 times" still reads) but cannot be reversed without the salt,
/// which is thrown away. Also scrubs the user's home folder and any value it has already
/// tokenised out of free text.
public final class Redactor: @unchecked Sendable {
    private let salt = SymmetricKey(size: .bits256)
    private var known: [String: String] = [:]
    /// One pattern matching every known value, longest first; rebuilt only when a value is added.
    private var pattern: NSRegularExpression?
    private var patternDirty = false
    private let include: Bool
    private let home = NSHomeDirectory()

    public init(includeSensitive: Bool = false) { self.include = includeSensitive }

    public func token(_ value: String, kind: String) -> String {
        if include || value.isEmpty { return value }
        if let t = known[value] { return t }
        let mac = HMAC<SHA256>.authenticationCode(for: Data(value.utf8), using: salt)
        let hex = mac.prefix(3).map { String(format: "%02x", $0) }.joined()
        let t = "<\(kind)#\(hex)>"
        known[value] = t
        patternDirty = true
        return t
    }

    public func scrub(_ text: String) -> String {
        if include { return text }
        let out = text.replacingOccurrences(of: home, with: "~")
        if patternDirty {
            patternDirty = false
            // Longest first, so "/home/pi/x" is replaced before "/home/pi".
            let values = known.keys.filter { $0.count >= 3 }.sorted { $0.count > $1.count }
            pattern = values.isEmpty ? nil
                : try? NSRegularExpression(pattern: values.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|"))
        }
        guard let pattern else { return out }
        // One pass over the text, however many values are known.
        let ns = out as NSString
        var result = ""
        var last = 0
        for m in pattern.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            result += known[ns.substring(with: m.range)] ?? ns.substring(with: m.range)
            last = m.range.location + m.range.length
        }
        if last == 0 { return out }
        return result + ns.substring(from: last)
    }
}

/// The app's log: os.Logger for Console.app, a rotating text file for sharing, and an in-memory
/// ring the Log window reads. Thread safe; never blocks the caller on disk.
public final class Log: @unchecked Sendable {
    public static let shared = Log()

    public static let subsystem = "consulting.cloudscale.easyftp"
    public static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/CloudScale Easy FTP", isDirectory: true)
    }
    public static var file: URL { directory.appendingPathComponent("easyftp.jsonl") }

    public static let maxFileBytes = 5 * 1024 * 1024
    public static let keepFiles = 5
    public static let ringSize = 5000

    private let queue = DispatchQueue(label: "easyftp.log")
    private let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()
    private var ring: [LogEntry] = []
    private var nextID: UInt64 = 1
    private var handle: FileHandle?
    private var loggers: [String: Logger] = [:]
    private var observers: [UUID: @Sendable (LogEntry) -> Void] = [:]
    public var minimumLevel: LogLevel = .debug

    private init() {
        queue.sync { openFile() }
    }

    // MARK: logging

    public func log(_ level: LogLevel, _ category: String, _ message: String, _ fields: [String: LogValue] = [:]) {
        guard level >= minimumLevel else { return }
        let date = Date()
        queue.async { [self] in
            let e = LogEntry(id: nextID, date: date, level: level, category: category, message: message, fields: fields)
            nextID += 1
            ring.append(e)
            if ring.count > Log.ringSize { ring.removeFirst(ring.count - Log.ringSize) }
            logger(category).log(level: level.osType, "\(e.line, privacy: .private)")
            if let d = try? encoder.encode(e), var line = String(data: d, encoding: .utf8) { line += "\n"; write(line) }
            for o in observers.values { o(e) }
        }
    }

    public func debug(_ c: String, _ m: String, _ f: [String: LogValue] = [:]) { log(.debug, c, m, f) }
    public func info(_ c: String, _ m: String, _ f: [String: LogValue] = [:]) { log(.info, c, m, f) }
    public func notice(_ c: String, _ m: String, _ f: [String: LogValue] = [:]) { log(.notice, c, m, f) }
    public func warning(_ c: String, _ m: String, _ f: [String: LogValue] = [:]) { log(.warning, c, m, f) }
    public func error(_ c: String, _ m: String, _ f: [String: LogValue] = [:]) { log(.error, c, m, f) }
    public func fault(_ c: String, _ m: String, _ f: [String: LogValue] = [:]) { log(.fault, c, m, f) }

    /// Logs an error with its full chain: type, description, and the structured details the
    /// app's own errors carry.
    public func error(_ c: String, _ m: String, error: Error, _ f: [String: LogValue] = [:]) {
        var fields = f
        fields["error"] = .plain(String(describing: type(of: error)))
        fields["reason"] = .plain(error.localizedDescription)
        if let e = error as? FTPError { fields.merge(e.logFields) { a, _ in a } }
        let ns = error as NSError
        if ns.domain != "EasyFTPCore.FTPError" { fields["domain"] = .plain("\(ns.domain)#\(ns.code)") }
        log(.error, c, m, fields)
    }

    /// Waits until everything logged so far is on disk.
    public func flush() {
        queue.sync { try? handle?.synchronize() }
    }

    public func snapshot() -> [LogEntry] { queue.sync { ring } }

    @discardableResult
    public func observe(_ f: @escaping @Sendable (LogEntry) -> Void) -> UUID {
        let id = UUID()
        queue.async { self.observers[id] = f }
        return id
    }

    public func removeObserver(_ id: UUID) { queue.async { self.observers[id] = nil } }

    /// Writes synchronously, for crash handlers: no queue, no allocation-heavy work.
    public func emergency(_ text: String) {
        let safe = text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n")
        let line = "{\"id\":0,\"date\":\"\(Log.stamp(Date()).prefix(19))Z\",\"level\":5,\"category\":\"crash\",\"message\":\"\(safe)\",\"fields\":{}}\n"
        if let d = line.data(using: .utf8) {
            let fd = Darwin.open(Log.file.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
            if fd >= 0 { _ = d.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, d.count) }; Darwin.close(fd) }
        }
    }

    // MARK: files

    /// Reads entries back from the log files, oldest first: what an export is built from, so
    /// the sensitive markers survive a restart.
    public func readAll() -> [LogEntry] {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        var out: [LogEntry] = []
        for f in files().reversed() {
            guard let text = try? String(contentsOf: f, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                if let e = try? d.decode(LogEntry.self, from: Data(line.utf8)) { out.append(e) }
            }
        }
        return out
    }

    /// The log files, newest first.
    public func files() -> [URL] {
        queue.sync { try? handle?.synchronize() }
        var out = [Log.file]
        for i in 1...Log.keepFiles {
            let u = Log.directory.appendingPathComponent("easyftp.\(i).jsonl")
            if FileManager.default.fileExists(atPath: u.path) { out.append(u) }
        }
        return out.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func openFile() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Log.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if !fm.fileExists(atPath: Log.file.path) {
            fm.createFile(atPath: Log.file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        handle = try? FileHandle(forWritingTo: Log.file)
        _ = try? handle?.seekToEnd()
    }

    private func write(_ s: String) {
        guard let d = s.data(using: .utf8) else { return }
        if handle == nil { openFile() }
        do {
            try handle?.write(contentsOf: d)
            if let size = try handle?.offset(), size > UInt64(Log.maxFileBytes) { rotate() }
        } catch {
            // The disk is full or the folder vanished: reopen once, then give up on the file
            // (os.Logger still has the line).
            handle = nil
            openFile()
        }
    }

    private func rotate() {
        try? handle?.close()
        handle = nil
        let fm = FileManager.default
        let dir = Log.directory
        try? fm.removeItem(at: dir.appendingPathComponent("easyftp.\(Log.keepFiles).jsonl"))
        for i in stride(from: Log.keepFiles - 1, through: 1, by: -1) {
            try? fm.moveItem(at: dir.appendingPathComponent("easyftp.\(i).jsonl"), to: dir.appendingPathComponent("easyftp.\(i + 1).jsonl"))
        }
        try? fm.moveItem(at: Log.file, to: dir.appendingPathComponent("easyftp.1.jsonl"))
        openFile()
    }

    private func logger(_ category: String) -> Logger {
        if let l = loggers[category] { return l }
        let l = Logger(subsystem: Log.subsystem, category: category)
        loggers[category] = l
        return l
    }

    // MARK: formatting

    nonisolated(unsafe) private static let stampFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let stampLock = NSLock()

    static func stamp(_ d: Date) -> String {
        stampLock.lock(); defer { stampLock.unlock() }
        return stampFormatter.string(from: d)
    }

    static func quote(_ s: String) -> String {
        if s.isEmpty { return "\"\"" }
        if s.rangeOfCharacter(from: CharacterSet(charactersIn: " \"=\n\t")) == nil { return s }
        return "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n") + "\""
    }
}

public extension LogValue {
    static func host(_ s: String) -> LogValue { .sensitive(s) }
    static func user(_ s: String) -> LogValue { .sensitive(s) }
    static func path(_ s: String) -> LogValue { .sensitive(s) }
}
