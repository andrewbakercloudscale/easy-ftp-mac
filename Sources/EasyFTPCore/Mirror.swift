import Foundation

/// Which way a mirror copies: the source side wins, the destination is made to match it.
public enum MirrorDirection: String, Sendable, Codable {
    case toHost, toMac

    public var title: String { self == .toHost ? "Mac → Host" : "Host → Mac" }
}

/// One file or folder found while scanning a side.
public struct MirrorNode: Sendable, Equatable {
    public var kind: EntryKind
    public var size: Int64?
    public var modified: Date?
    /// The relative path as this side spells it. Scans key nodes by the NFC form, so "ü"
    /// from macOS (decomposed) matches "ü" on Linux (composed); operations use this.
    public var rel: String?

    public init(kind: EntryKind, size: Int64? = nil, modified: Date? = nil, rel: String? = nil) {
        self.kind = kind
        self.size = size
        self.modified = modified
        self.rel = rel
    }
}

/// A change the mirror would make, by path relative to the two mirrored folders.
public struct MirrorItem: Sendable, Identifiable, Hashable {
    public var id: String { rel }
    /// Relative path, "/"-separated, no leading slash (NFC, for matching and display).
    public let rel: String
    /// The same path as each side spells it (or will, for something new).
    public let localRel: String
    public let remoteRel: String
    public let kind: EntryKind
    /// File size, or for a folder the bytes of every file inside it.
    public let bytes: Int64
    /// 1 for a file; for a folder, the files inside it.
    public let files: Int
    public let sourceModified: Date?
    public let destModified: Date?
    public let destSize: Int64?

    public var name: String { (rel as NSString).lastPathComponent }
}

public struct MirrorPlan: Sendable {
    public var direction: MirrorDirection
    public var localRoot: String
    public var remoteRoot: String
    /// Every folder missing on the destination, parents before children.
    public var newFolders: [MirrorItem] = []
    public var newFiles: [MirrorItem] = []
    /// Files on both sides that differ; the destination copy would be replaced.
    public var updated: [MirrorItem] = []
    /// Only on the destination, top-most only: a folder stands for everything inside it.
    public var deleted: [MirrorItem] = []
    public var unchanged = 0
    /// What was left alone and why: links, unsafe names, a file on one side and a folder on the other.
    public var skipped: [String] = []
    public var sourceFiles = 0
    public var destFiles = 0

    public var isEmpty: Bool { newFolders.isEmpty && newFiles.isEmpty && updated.isEmpty && deleted.isEmpty }
    public var deletedFiles: Int { deleted.reduce(0) { $0 + $1.files } }
    public var newBytes: Int64 { newFiles.reduce(0) { $0 + $1.bytes } }
    public var updatedBytes: Int64 { updated.reduce(0) { $0 + $1.bytes } }
    public var deletedBytes: Int64 { deleted.reduce(0) { $0 + $1.bytes } }

    /// Deletes this large always ask, even when set to run without asking: more than 50 files,
    /// or more than a tenth of what is on the destination.
    public var deletesAreLarge: Bool {
        let n = deletedFiles + deleted.filter { $0.kind == .directory && $0.files == 0 }.count
        return n > 50 || (destFiles > 0 && Double(deletedFiles) / Double(destFiles) > 0.10)
    }

    /// An empty source with a full destination looks like the wrong folder or a missing disk:
    /// the mirror refuses to delete anything then.
    public var sourceLooksMissing: Bool { sourceFiles == 0 && newFolders.isEmpty && destFiles > 0 }
}

public enum Mirror {
    public static let maxEntries = 200_000
    public static let maxDepth = 64
    public static let defaultExcludes = ".DS_Store, ._*, .git, .svn, .Trash, *.easyftp-*.part"

    public static func patterns(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Shell-style match of a single name (not a path) against the exclusion patterns.
    public static func isExcluded(_ name: String, _ patterns: [String]) -> Bool {
        patterns.contains { fnmatch($0, name, 0) == 0 }
    }

    // MARK: scanning

    /// Everything under a folder on this Mac, by relative path. Links are never followed.
    public static func scanLocal(_ root: URL, excludes: [String], cancel: CancelToken) throws -> (nodes: [String: MirrorNode], skipped: [String]) {
        var nodes: [String: MirrorNode] = [:]
        var skipped: [String] = []
        let fm = FileManager.default
        func walk(_ dir: URL, _ rel: String, _ depth: Int) throws {
            try cancel.check()
            guard depth < maxDepth else { skipped.append("\(rel): nested too deeply"); return }
            let names: [String]
            do { names = try fm.contentsOfDirectory(atPath: dir.path) } catch { throw error.asFTPError }
            for name in names.sorted() where !isExcluded(name, excludes) {
                let r = rel.isEmpty ? name : rel + "/" + name
                let key = r.precomposedStringWithCanonicalMapping
                guard RemotePath.isSafeName(name) else { skipped.append("\(r): name cannot be copied"); continue }
                let url = dir.appendingPathComponent(name)
                guard let a = try? fm.attributesOfItem(atPath: url.path) else { skipped.append("\(r): unreadable"); continue }
                switch a[.type] as? FileAttributeType {
                case .typeDirectory?:
                    nodes[key] = MirrorNode(kind: .directory, modified: a[.modificationDate] as? Date, rel: r)
                    try walk(url, r, depth + 1)
                case .typeRegular?:
                    nodes[key] = MirrorNode(kind: .file, size: (a[.size] as? NSNumber)?.int64Value, modified: a[.modificationDate] as? Date, rel: r)
                case .typeSymbolicLink?:
                    skipped.append("\(r): link, not followed")
                default:
                    skipped.append("\(r): not a regular file")
                }
                if nodes.count > maxEntries { throw FTPError.unsupported("More than \(maxEntries) items: mirror a smaller folder.") }
            }
        }
        try walk(root, "", 0)
        return (nodes, skipped)
    }

    /// Everything under a folder on the host. Links are never followed.
    public static func scanRemote(_ root: String, backend b: RemoteBackend, excludes: [String], cancel: CancelToken) throws -> (nodes: [String: MirrorNode], skipped: [String]) {
        var nodes: [String: MirrorNode] = [:]
        var skipped: [String] = []
        func walk(_ dir: String, _ rel: String, _ depth: Int) throws {
            try cancel.check()
            guard depth < maxDepth else { skipped.append("\(rel): nested too deeply"); return }
            for e in try b.list(dir, cancel: cancel).sorted(by: { $0.name < $1.name }) where !isExcluded(e.name, excludes) {
                let r = rel.isEmpty ? e.name : rel + "/" + e.name
                let key = r.precomposedStringWithCanonicalMapping
                guard RemotePath.isSafeName(e.name) else { skipped.append("\(r): name cannot be copied"); continue }
                switch e.kind {
                case .directory:
                    nodes[key] = MirrorNode(kind: .directory, modified: e.modified, rel: r)
                    try walk(RemotePath.join(dir, e.name), r, depth + 1)
                case .file:
                    nodes[key] = MirrorNode(kind: .file, size: e.size, modified: e.modified, rel: r)
                case .symlink:
                    skipped.append("\(r): link, not followed")
                case .other:
                    skipped.append("\(r): not a regular file")
                }
                if nodes.count > maxEntries { throw FTPError.unsupported("More than \(maxEntries) items: mirror a smaller folder.") }
            }
        }
        try walk(root, "", 0)
        return (nodes, skipped)
    }

    // MARK: comparing

    /// Differs when the sizes differ, or the source is newer. Dates within 2 seconds are equal,
    /// within a minute when either side only keeps minutes (FTP's LIST).
    public static func differs(source s: MirrorNode, dest d: MirrorNode) -> Bool {
        if let a = s.size, let b = d.size, a != b { return true }
        guard let sm = s.modified, let dm = d.modified else { return false }
        let wholeMinutes = Int(sm.timeIntervalSince1970) % 60 == 0 || Int(dm.timeIntervalSince1970) % 60 == 0
        return sm.timeIntervalSince(dm) > (wholeMinutes ? 60 : 2)
    }

    public static func plan(_ direction: MirrorDirection, local: [String: MirrorNode], remote: [String: MirrorNode],
                            localRoot: String, remoteRoot: String, skipped: [String] = []) -> MirrorPlan {
        let src = direction == .toHost ? local : remote
        let dst = direction == .toHost ? remote : local
        var p = MirrorPlan(direction: direction, localRoot: localRoot, remoteRoot: remoteRoot)
        p.skipped = skipped
        p.sourceFiles = src.values.filter { $0.kind == .file }.count
        p.destFiles = dst.values.filter { $0.kind == .file }.count

        // How each side spells a path; something new on the destination keeps its existing
        // parent's spelling and the source's name.
        func spelled(_ key: String, _ side: [String: MirrorNode], other: [String: MirrorNode]) -> String {
            if let r = side[key]?.rel { return r }
            let name = ((other[key]?.rel ?? key) as NSString).lastPathComponent
            guard let slash = key.lastIndex(of: "/") else { return name }
            return spelled(String(key[..<slash]), side, other: other) + "/" + name
        }
        func item(_ key: String, kind: EntryKind, bytes: Int64, files: Int, sm: Date?, dm: Date?, ds: Int64?) -> MirrorItem {
            MirrorItem(rel: key, localRel: spelled(key, local, other: remote), remoteRel: spelled(key, remote, other: local),
                       kind: kind, bytes: bytes, files: files, sourceModified: sm, destModified: dm, destSize: ds)
        }

        for rel in src.keys.sorted() {
            let s = src[rel]!
            guard let d = dst[rel] else {
                let item = item(rel, kind: s.kind, bytes: s.size ?? 0, files: s.kind == .file ? 1 : 0, sm: s.modified, dm: nil, ds: nil)
                if s.kind == .directory { p.newFolders.append(item) } else { p.newFiles.append(item) }
                continue
            }
            if s.kind != d.kind {
                p.skipped.append("\(rel): a \(s.kind == .directory ? "folder" : "file") on one side and a \(d.kind == .directory ? "folder" : "file") on the other")
                continue
            }
            if s.kind == .file {
                if differs(source: s, dest: d) {
                    p.updated.append(item(rel, kind: .file, bytes: s.size ?? 0, files: 1, sm: s.modified, dm: d.modified, ds: d.size))
                } else {
                    p.unchanged += 1
                }
            }
        }
        // Destination-only items: report the top-most, with totals for what is inside.
        let gone = Set(dst.keys.filter { src[$0] == nil })
        var totals: [String: (files: Int, bytes: Int64)] = [:]
        func topmost(_ rel: String) -> String {
            var top = rel
            var cur = rel
            while let slash = cur.lastIndex(of: "/") {
                cur = String(cur[..<slash])
                if gone.contains(cur) { top = cur }
            }
            return top
        }
        for rel in gone {
            let top = topmost(rel)
            var t = totals[top] ?? (0, 0)
            if let n = dst[rel], n.kind == .file { t.files += 1; t.bytes += n.size ?? 0 }
            totals[top] = t
        }
        for top in totals.keys.sorted() {
            let n = dst[top]!
            let t = totals[top]!
            p.deleted.append(item(top, kind: n.kind, bytes: t.bytes, files: t.files, sm: nil, dm: n.modified, ds: n.size))
        }
        return p
    }
}
