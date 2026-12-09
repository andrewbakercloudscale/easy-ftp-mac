import Foundation

/// The part of a mirror plan to carry out.
public struct MirrorSelection: Sendable {
    public var copyNew: Bool
    /// Relative paths of the updated files to replace.
    public var updated: Set<String>
    /// Relative paths of the destination-only items to delete.
    public var deleted: Set<String>

    public init(copyNew: Bool, updated: Set<String>, deleted: Set<String>) {
        self.copyNew = copyNew
        self.updated = updated
        self.deleted = deleted
    }

    public var isEmpty: Bool { !copyNew && updated.isEmpty && deleted.isEmpty }
}

public struct MirrorOutcome: Sendable {
    public var copied = 0
    public var replaced = 0
    public var deleted = 0
    /// Where the copies of replaced and deleted items went (in the Bin), when there were any.
    public var binFolder: URL?
    public var failures: [String] = []
    /// True when deletes were left undone because a copy failed first.
    public var deletesHeld = false
    public init() {}
}

/// Carries out a mirror: back up, copy, then delete.
///
/// 1. Everything that will be replaced or deleted is copied to a staging folder first (from
///    the host when mirroring to it) and that folder goes to the Bin. If the copy is incomplete,
///    nothing is replaced or deleted.
/// 2. New and changed files go through the transfer queue (temporary names, verification).
/// 3. Deletes run last, and only when every copy succeeded.
public enum MirrorRunner {
    public static func run(_ plan: MirrorPlan, _ sel: MirrorSelection, profile: HostProfile, connection conn: RemoteConnection,
                           queue: TransferQueue, backupLimit: Int64,
                           trash: @escaping @Sendable (URL) throws -> URL?,
                           status: @escaping @Sendable (String) -> Void) async throws -> MirrorOutcome {
        var out = MirrorOutcome()
        let localRoot = URL(fileURLWithPath: plan.localRoot)
        let updated = plan.updated.filter { sel.updated.contains($0.rel) }
        let deleted = plan.deleted.filter { sel.deleted.contains($0.rel) }
        let toHost = plan.direction == .toHost
        func remote(_ rel: String) -> String { RemotePath.join(plan.remoteRoot, rel) }
        func local(_ rel: String) -> URL { localRoot.appendingPathComponent(rel) }
        for i in updated + deleted + plan.newFiles + plan.newFolders {
            // Relative paths come from listings already filtered for unsafe names; check again
            // before anything is written or removed.
            guard (i.localRel.split(separator: "/") + i.remoteRel.split(separator: "/")).allSatisfy({ RemotePath.isSafeName(String($0)) }),
                  LocalPath.isInside(local(i.localRel), root: localRoot) else {
                throw FTPError.invalidPath("\(i.rel) is not a safe path; nothing was changed.")
            }
        }
        Log.shared.notice("mirror", "Mirror started", ["direction": .plain(plan.direction.rawValue), "host": .sensitive(profile.displayName),
                                                      "new": .plain(String(sel.copyNew ? plan.newFiles.count : 0)),
                                                      "replace": .plain(String(updated.count)), "delete": .plain(String(deleted.count))])

        // 1. Copies of what will be replaced or deleted.
        var staging: URL?
        if !updated.isEmpty || !deleted.isEmpty {
            status("Copying \(updated.count + deleted.count) item\(updated.count + deleted.count == 1 ? "" : "s") to the Bin first…")
            let dir = try RemoteBackup.makeStagingFolder(host: profile.displayName, prefix: toHost ? "Mirror backup from" : "Mirror backup on Mac for")
            staging = dir
            do {
                if toHost {
                    let items = updated + deleted
                    let root = plan.remoteRoot
                    let summary = try await conn.run { b, tok -> RemoteBackup.Summary in
                        var s = RemoteBackup.Summary()
                        for i in items {
                            let into = dir.appendingPathComponent((i.remoteRel as NSString).deletingLastPathComponent, isDirectory: true)
                            try FileManager.default.createDirectory(at: into, withIntermediateDirectories: true)
                            let entry = DirectoryEntry(name: (i.remoteRel as NSString).lastPathComponent, path: RemotePath.join(root, i.remoteRel), kind: i.kind,
                                                       size: i.kind == .file ? i.destSize : nil)
                            try RemoteBackup.copy(entry, backend: b, cancel: tok, into: into, maxBytes: backupLimit, summary: &s)
                        }
                        return s
                    }
                    Log.shared.notice("mirror", "Host copies saved before replacing or deleting", ["files": .plain(String(summary.files)), "bytes": .plain(String(summary.bytes))])
                    out.binFolder = try trash(dir)
                    staging = nil
                } else {
                    // Replaced Mac files are copied now; deleted ones are moved in at the end.
                    for i in updated {
                        let dest = dir.appendingPathComponent(i.localRel)
                        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try FileManager.default.copyItem(at: local(i.localRel), to: dest)
                    }
                }
            } catch {
                if let s = staging { try? FileManager.default.removeItem(at: s) }
                Log.shared.warning("mirror", "Backup failed; nothing replaced or deleted", ["error": .sensitive(error.localizedDescription)])
                throw error
            }
        }

        // 2. Folders, then files, through the queue.
        let new = sel.copyNew ? plan.newFiles : []
        if sel.copyNew && !plan.newFolders.isEmpty {
            status("Creating \(plan.newFolders.count) folder\(plan.newFolders.count == 1 ? "" : "s")…")
            if toHost {
                let paths = plan.newFolders.map { remote($0.remoteRel) }
                try await conn.run { b, _ in
                    for p in paths { do { try b.mkdir(p) } catch FTPError.alreadyExists {} }
                }
            } else {
                for f in plan.newFolders { try FileManager.default.createDirectory(at: local(f.localRel), withIntermediateDirectories: true) }
            }
        }
        var batches: [UUID] = []
        func parent(_ rel: String) -> String { (rel as NSString).deletingLastPathComponent }
        for (items, policy) in [(new, ConflictPolicy.skip), (updated, ConflictPolicy.replace)] where !items.isEmpty {
            // Grouped by destination folder, as the destination spells it.
            let byDir = Dictionary(grouping: items, by: { parent(toHost ? $0.remoteRel : $0.localRel) })
            for (dir, group) in byDir.sorted(by: { $0.key < $1.key }) {
                if toHost {
                    batches.append(await queue.enqueueUpload(profile: profile, localPaths: group.map { local($0.localRel).path },
                                                             remoteDir: dir.isEmpty ? plan.remoteRoot : remote(dir), policy: policy))
                } else {
                    let entries = group.map { DirectoryEntry(name: ($0.remoteRel as NSString).lastPathComponent, path: remote($0.remoteRel),
                                                             kind: .file, size: $0.bytes, modified: $0.sourceModified) }
                    batches.append(await queue.enqueueDownload(profile: profile, entries: entries,
                                                               localDir: dir.isEmpty ? localRoot : local(dir), policy: policy))
                }
            }
        }
        if !batches.isEmpty { status("Copying \(new.count + updated.count) file\(new.count + updated.count == 1 ? "" : "s")…") }
        for b in batches {
            if case .failed(let why) = await queue.wait(for: b) { out.failures.append(why) }
        }
        if out.failures.isEmpty {
            out.copied = new.count
            out.replaced = updated.count
        }

        // 3. Deletes, last, and only after every copy worked.
        if !deleted.isEmpty {
            if !out.failures.isEmpty {
                out.deletesHeld = true
                Log.shared.warning("mirror", "Deletes held back because a copy failed", ["failures": .plain(String(out.failures.count))])
            } else {
                status("Deleting \(deleted.count) item\(deleted.count == 1 ? "" : "s")…")
                if toHost {
                    let targets = deleted.map { DirectoryEntry(name: ($0.remoteRel as NSString).lastPathComponent, path: remote($0.remoteRel), kind: $0.kind) }
                    try await conn.run { b, tok in for e in targets { try deleteTree(e, backend: b, cancel: tok, depth: 0) } }
                } else if let dir = staging {
                    for i in deleted {
                        let dest = dir.appendingPathComponent(i.localRel)
                        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try FileManager.default.moveItem(at: local(i.localRel), to: dest)
                    }
                }
                out.deleted = deleted.count
            }
        }
        if let dir = staging {
            if (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.isEmpty ?? true {
                try? FileManager.default.removeItem(at: dir)
            } else {
                out.binFolder = try trash(dir)
            }
        }
        Log.shared.notice("mirror", "Mirror finished", ["copied": .plain(String(out.copied)), "replaced": .plain(String(out.replaced)),
                                                       "deleted": .plain(String(out.deleted)), "failures": .plain(String(out.failures.count))])
        return out
    }

    /// Deletes a file, or a folder and everything in it, depth-limited and never following links.
    static func deleteTree(_ e: DirectoryEntry, backend b: RemoteBackend, cancel: CancelToken, depth: Int) throws {
        try cancel.check()
        guard depth < Mirror.maxDepth else { throw FTPError.unsupported("The folder is nested too deeply to delete safely.") }
        guard e.path != "/" && !e.path.isEmpty else { throw FTPError.invalidPath("Refusing to delete /.") }
        if e.kind == .directory {
            for child in try b.list(e.path, cancel: cancel) { try deleteTree(child, backend: b, cancel: cancel, depth: depth + 1) }
            try b.remove(e.path, isDirectory: true)
        } else {
            try b.remove(e.path, isDirectory: false)
        }
    }
}
