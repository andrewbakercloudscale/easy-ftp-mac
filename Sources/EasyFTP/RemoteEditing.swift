import AppKit
import EasyFTPCore
import Foundation
import UniformTypeIdentifiers

/// Edit a host file in any Mac app: Easy FTP downloads a working copy, opens it, and uploads
/// it again each time it is saved. Before every upload it checks the host copy has not been
/// changed by someone else since it was opened (or last uploaded), and asks if it has.
@MainActor
final class RemoteEditor {
    static let shared = RemoteEditor()

    /// Larger files are refused: an editor is the wrong tool and every save re-uploads it all.
    nonisolated static let maxBytes: Int64 = 50 * 1_000_000

    private struct Session {
        let id = UUID()
        let workspace: UUID
        let profile: HostProfile
        let remotePath: String
        let local: URL
        /// The host copy's date and size when we last knew it matched ours.
        var remoteModified: Date?
        var remoteSize: Int64?
        /// Our copy's date and size when we last uploaded or downloaded it.
        var localStamp: Stamp
        var uploading = false
    }

    struct Stamp: Equatable {
        var modified: Date?
        var size: Int64?
        static func of(_ url: URL) -> Stamp {
            let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return Stamp(modified: v?.contentModificationDate, size: v?.fileSize.map(Int64.init))
        }
    }

    private var sessions: [UUID: Session] = [:]
    private var watcher: Task<Void, Never>?

    static var root: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("consulting.cloudscale.easyftp/Editing", isDirectory: true)
    }

    var count: Int { sessions.count }

    /// Apps offered in "Edit With": those that say they open this kind of file.
    static func editors(for name: String) -> [URL] {
        let ext = (name as NSString).pathExtension
        let type = UTType(filenameExtension: ext) ?? .plainText
        var apps = NSWorkspace.shared.urlsForApplications(toOpen: type)
        if type != .plainText { apps += NSWorkspace.shared.urlsForApplications(toOpen: .plainText) }
        var seen = Set<String>()
        return apps.filter { seen.insert($0.path).inserted }.prefix(14).map { $0 }
    }

    // MARK: starting

    func edit(_ e: DirectoryEntry, in ws: Workspace, app: AppModel, with editor: URL? = nil) {
        guard let p = ws.profile, let c = ws.connection, ws.state.isConnected else { app.show(.warning, "Connect to a host first"); return }
        guard e.kind == .file || (e.kind == .symlink && !e.targetIsDirectory) else { return }
        guard c.capabilities.contains(.read), c.capabilities.contains(.write) else {
            app.show(.warning, "This connection cannot edit files", "Editing needs both download and upload."); return
        }
        if let s = e.size, s > Self.maxBytes {
            app.show(.info, "Too large to edit here", "\(e.name) is \(ByteCountFormatter.string(fromByteCount: s, countStyle: .file)). Download it instead."); return
        }
        // Already open: bring the existing copy forward rather than fetching a second one.
        if let s = sessions.values.first(where: { $0.profile.id == p.id && $0.remotePath == e.path }) {
            open(s.local, with: editor); return
        }
        if Self.isProduction(p) {
            let a = NSAlert()
            a.alertStyle = .warning
            a.messageText = "Edit “\(e.name)” on production host “\(p.displayName)”?"
            a.informativeText = "Every time you save it, Easy FTP uploads it to \(e.path) on this live server."
            a.addButton(withTitle: "Edit")
            a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        let dir = Self.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let local = dir.appendingPathComponent(e.name)
        let path = e.path
        ws.remote.flash("Opening \(e.name) for editing…", seconds: 3, warning: false)
        Task {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let info = try await c.run { b, tok -> DirectoryEntry in
                    let st = try b.stat(path)
                    if let s = st.size, s > Self.maxBytes { throw FTPError.unsupported("\(st.name) is too large to edit here. Download it instead.") }
                    FileManager.default.createFile(atPath: local.path, contents: nil, attributes: [.posixPermissions: 0o600])
                    guard let h = FileHandle(forWritingAtPath: local.path) else { throw FTPError.local("Could not create the working copy.") }
                    defer { try? h.close() }
                    try b.read(path, offset: 0, cancel: tok) { try h.write(contentsOf: $0) }
                    return st
                }
                let s = Session(workspace: ws.id, profile: p, remotePath: path, local: local,
                                remoteModified: info.modified, remoteSize: info.size, localStamp: .of(local))
                sessions[s.id] = s
                Log.shared.info("edit", "Editing remote file", ["file": .sensitive(path), "profile": .sensitive(p.displayName)])
                open(local, with: editor)
                ws.remote.flash("Editing \(e.name): each save uploads it to \(p.displayName).", seconds: 6, warning: false)
                startWatching()
            } catch {
                try? FileManager.default.removeItem(at: dir)
                app.report(error, "Could not open \(e.name) for editing")
            }
        }
    }

    private func open(_ url: URL, with editor: URL?) {
        if let editor {
            NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
        } else if NSWorkspace.shared.urlForApplication(toOpen: url) != nil {
            NSWorkspace.shared.open(url)
        } else if let te = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
            NSWorkspace.shared.open([url], withApplicationAt: te, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    static func isProduction(_ p: HostProfile) -> Bool {
        let label = (p.environmentLabel ?? "").uppercased()
        return label.hasPrefix("PROD") || label == "LIVE" || p.color == .red
    }

    // MARK: watching

    /// Polls rather than using file events: editors save by writing a new file and renaming
    /// it over the old one, which a file-descriptor watch loses track of.
    private func startWatching() {
        guard watcher == nil else { return }
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !self.sessions.isEmpty else { self?.watcher = nil; return }
                self.tick()
            }
        }
    }

    private func tick() {
        for (id, s) in sessions where !s.uploading {
            guard FileManager.default.fileExists(atPath: s.local.path) else { continue } // mid-save rename
            let now = Stamp.of(s.local)
            guard now != s.localStamp else { continue }
            // Wait for a quiet second so a save in progress is not uploaded half-written.
            if let m = now.modified, Date().timeIntervalSince(m) < 0.8 { continue }
            sessions[id]?.uploading = true
            Task { await upload(id, stamp: now) }
        }
    }

    private func upload(_ id: UUID, stamp: Stamp) async {
        guard let s = sessions[id], let app = AppModel.current else { return }
        defer { sessions[id]?.uploading = false }
        let name = RemotePath.name(s.remotePath)
        guard let ws = app.workspaces.first(where: { $0.id == s.workspace }), ws.profile?.id == s.profile.id,
              ws.state.isConnected, let c = ws.connection else {
            // Keep the change: it uploads when this tab is connected to the host again.
            if let ws = app.workspaces.first(where: { $0.id == s.workspace }) {
                ws.remote.flash("\(name) was saved, but this tab is not connected to \(s.profile.displayName). Reconnect to upload it.")
            } else {
                app.show(.warning, "\(name) was saved but not uploaded", "Its tab was closed. Your copy is kept at \(s.local.path).", seconds: 12)
                sessions[id] = nil
            }
            return
        }
        do {
            // Someone else's change on the host since we last synced: ask before replacing it.
            let current = try await c.run { b, _ in try b.exists(s.remotePath) }
            if let cur = current, cur.modified != s.remoteModified || cur.size != s.remoteSize {
                let a = NSAlert()
                a.alertStyle = .warning
                a.messageText = "“\(name)” changed on \(s.profile.displayName) since you opened it"
                a.informativeText = "Uploading your saved copy replaces the newer one on the host (\(s.remotePath))."
                a.addButton(withTitle: "Replace Host Copy")
                a.addButton(withTitle: "Don’t Upload")
                guard a.runModal() == .alertFirstButtonReturn else {
                    sessions[id]?.localStamp = stamp
                    ws.remote.flash("Your edit of \(name) was not uploaded; the host copy was left alone.")
                    return
                }
            }
            let batch = await TransferQueue.shared.enqueueUpload(profile: s.profile, localPaths: [s.local.path],
                                                                 remoteDir: RemotePath.parent(s.remotePath), policy: .replace)
            switch await TransferQueue.shared.wait(for: batch) {
            case .completed:
                let after = try? await c.run { b, _ in try b.stat(s.remotePath) }
                sessions[id]?.localStamp = stamp
                sessions[id]?.remoteModified = after?.modified
                sessions[id]?.remoteSize = after?.size
                ws.remote.flash("Uploaded your edit of \(name) to \(s.profile.displayName).", seconds: 4, warning: false)
                Log.shared.info("edit", "Uploaded edited file", ["file": .sensitive(s.remotePath)])
                if ws.remote.path == RemotePath.parent(s.remotePath) { ws.remote.reload() }
            case .failed(let why):
                ws.remote.flash("Couldn’t upload your edit of \(name): \(why). Save again to retry.")
                sessions[id]?.localStamp = stamp
            case .running:
                break
            }
        } catch {
            ws.remote.flash("Couldn’t upload your edit of \(name): \(error.asFTPError.localizedDescription). Save again to retry.")
            sessions[id]?.localStamp = stamp
        }
    }

    /// Clears working copies left from earlier runs (anything not being edited now and over a day old).
    func cleanUp() {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let live = Set(sessions.values.map { $0.local.deletingLastPathComponent().path })
        for d in dirs where !live.contains(d.path) {
            let m = (try? d.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(m) > 86_400 { try? fm.removeItem(at: d) }
        }
    }
}

/// Dragging host items out to Finder: each is downloaded through the queue (so it shows
/// progress and follows the usual checks) into a private staging folder, then handed to the
/// receiving app, which copies it to where it was dropped.
@MainActor
enum DragOut {
    static var root: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("consulting.cloudscale.easyftp/Drags", isDirectory: true)
    }

    static func isStaged(_ path: String) -> Bool {
        path.hasPrefix(root.path + "/") || path.hasPrefix(root.resolvingSymlinksInPath().path + "/")
    }

    static func fetch(_ e: DirectoryEntry, from ws: Workspace, app: AppModel) async throws -> URL {
        guard let p = ws.profile, ws.state.isConnected else { throw FTPError.connectionLost("Not connected.") }
        guard RemotePath.isSafeName(e.name) else { throw FTPError.invalidPath(e.name) }
        let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        Log.shared.info("transfer", "Dragged out of the host pane", ["item": .sensitive(e.path)])
        let batch = await TransferQueue.shared.enqueueDownload(profile: p, entries: [e], localDir: dir, policy: .replace)
        app.queueOpen = true
        switch await TransferQueue.shared.wait(for: batch) {
        case .completed:
            return dir.appendingPathComponent(e.name, isDirectory: e.isDirectory)
        case .failed(let why):
            try? FileManager.default.removeItem(at: dir)
            throw FTPError.local("Could not download \(e.name): \(why)")
        case .running:
            throw FTPError.cancelled
        }
    }

    /// Staging folders are only needed until the receiving app has copied them.
    static func cleanUp() {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for d in dirs {
            let m = (try? d.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(m) > 3_600 { try? fm.removeItem(at: d) }
        }
    }
}
