import EasyFTPCore
import Foundation
import SwiftUI

enum ConnectionState: Equatable {
    case disconnected
    case connecting(String)
    case connected
    case failed(FTPError)

    var isConnected: Bool { self == .connected }
    var isBusy: Bool { if case .connecting = self { return true }; return false }
}

/// A tab: a Mac pane and a host pane, always both. Its browse connection belongs to it alone.
@MainActor
@Observable
final class Workspace: Identifiable {
    let id: UUID
    var customTitle: String?
    var profile: HostProfile?
    var local: PaneModel
    var remote: PaneModel
    var state: ConnectionState = .disconnected
    var focused: Side = .local
    /// Folder Sync, for this tab only: below the two base folders, whatever folder one side
    /// opens, the other side opens the same relative folder. (Easy FTP 1's directory sync.)
    var folderSync = false
    /// A mirror waiting for review.
    var mirrorReview: MirrorReview?
    /// The SSH commands or tunnels sheet, when open.
    var sshSheet: SSHSheet?
    /// A saved command chosen from the SSH menu, run as soon as the commands sheet opens.
    @ObservationIgnored var pendingCommand: SavedCommand?
    /// The pair of folders Folder Sync measures from: where both sides were when it was turned on.
    private(set) var syncBaseLocal: String?
    private(set) var syncBaseRemote: String?
    /// Set by a restored tab: its own Folder Sync choice wins over the host's default.
    @ObservationIgnored var folderSyncChosen: Bool?
    var splitFraction: CGFloat = 0.5
    @ObservationIgnored var connection: RemoteConnection?
    @ObservationIgnored private var syncTask: Task<Void, Never>?

    init(id: UUID = UUID(), localPath: String = NSHomeDirectory(), remotePath: String = "/", profile: HostProfile? = nil) {
        self.id = id
        self.profile = profile
        self.local = PaneModel(side: .local, path: localPath)
        self.remote = PaneModel(side: .remote, path: remotePath)
        local.lister = { try await PaneModel.listLocal($0) }
        remote.lister = { [weak self] path in
            guard let self, let c = self.connection, c.isOpen else { throw FTPError.connectionLost("Not connected.") }
            guard c.capabilities.contains(.list) else { throw FTPError.unsupported("This SCP-only server cannot list folders. Type a path to copy to or from.") }
            return try await c.run { b, tok in try b.list(path, cancel: tok) }
        }
        local.reload()
    }

    var title: String { customTitle ?? profile?.displayName ?? "New Tab" }
    var color: WorkspaceColor { profile?.color ?? .none }
    var protocolLabel: String? { profile.map { $0.protocolKind.short } }
    var capabilities: Capabilities { connection?.capabilities ?? [] }

    var focusedPane: PaneModel { focused == .local ? local : remote }

    // MARK: connection

    func connect(_ p: HostProfile, app: AppModel) {
        disconnect()
        profile = p
        folderSync = folderSyncChosen ?? p.linkedNavigation
        if let ls = p.localStart, !ls.isEmpty, FileManager.default.fileExists(atPath: ls) { local.go(ls) }
        state = .connecting("Connecting to \(p.displayName)…")
        let target: ConnectionTarget
        do { target = try ConnectionTarget.from(p) } catch {
            state = .failed(error.asFTPError); return
        }
        let conn = RemoteConnection(target: target)
        connection = conn
        app.profiles.touch(p.id)
        Task {
            do {
                try await conn.connect(prompter: app.prompter)
                guard self.connection === conn else { conn.close(); return }
                self.state = .connected
                let start = (p.remoteStart?.isEmpty == false ? p.remoteStart! : conn.homePath)
                self.remote.back = []
                self.remote.forward = []
                if conn.capabilities.contains(.list) { self.remote.go(start, recordHistory: false) } else { self.remote.path = start }
                // A restored tab keeps its base pair when the host still starts inside it.
                if !(self.folderSyncChosen == true && self.syncBaseRemote.map { Self.relative(start, base: $0, remote: true) != nil } == true) {
                    self.syncBaseLocal = self.local.path
                    self.syncBaseRemote = start
                }
                app.noteRecent(p)
                // Sign-in was just approved, so tunnels marked to start with the host need no second Touch ID.
                for t in (p.tunnels ?? []) where t.startOnConnect {
                    Task { await TunnelManager.shared.start(t, profile: p, prompter: app.prompter, approved: true) }
                }
            } catch {
                guard self.connection === conn else { return }
                self.connection = nil
                self.state = .failed(error.asFTPError)
            }
        }
    }

    func reconnect(app: AppModel) {
        guard let p = profile.flatMap({ app.profiles.profile($0.id) }) ?? profile else { return }
        let path = remote.path
        connect(p, app: app)
        // Return to where we were once connected.
        Task {
            for _ in 0..<300 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if state.isConnected { if remote.path != path && capabilities.contains(.list) { remote.go(path, recordHistory: false) }; return }
                if case .failed = state { return }
            }
        }
    }

    func disconnect() {
        connection?.close()
        connection = nil
        state = .disconnected
        remote.clear()
    }

    func cancelConnect() {
        connection?.interrupt()
        connection?.close()
        connection = nil
        state = .disconnected
    }

    /// Folder Sync: the other side follows to the same folder relative to the base pair. When
    /// that folder does not exist there, the other side stays put and says so for a few seconds.
    func linkedMove(from side: Side) {
        guard folderSync, state.isConnected, let bl = syncBaseLocal, let br = syncBaseRemote else { return }
        if side == .remote {
            // Outside the base folder there is nothing to follow.
            guard let rel = Self.relative(remote.path, base: br, remote: true) else { return }
            let target = rel.isEmpty ? bl : (bl as NSString).appendingPathComponent(rel)
            guard target != local.path else { return }
            var d: ObjCBool = false
            if FileManager.default.fileExists(atPath: target, isDirectory: &d), d.boolValue {
                local.go(target)
            } else {
                local.flash("Couldn’t sync folders: \(target) doesn’t exist on this Mac.")
                Log.shared.info("sync", "Folder Sync target missing", ["side": .plain("local"), "path": .sensitive(target)])
            }
        } else {
            guard let rel = Self.relative(local.path, base: bl, remote: false) else { return }
            let target = rel.isEmpty ? br : RemotePath.join(br, rel)
            guard target != remote.path, let conn = connection else { return }
            let source = local.path
            syncTask?.cancel()
            syncTask = Task { [weak self] in
                // Ask the host first, so a missing folder never replaces the listing with an error.
                let kind: EntryKind?
                do { kind = try await conn.run { b, _ in try b.stat(target) }.kind }
                catch let e as FTPError { if case .notFound = e { kind = nil } else { kind = .directory } }  // let go() report other errors
                catch { kind = .directory }
                guard let self, !Task.isCancelled, self.local.path == source, self.folderSync else { return }
                if kind == .directory || kind == .symlink {
                    if target != self.remote.path { self.remote.go(target) }
                } else {
                    self.remote.flash("Couldn’t sync folders: \(target) doesn’t exist on \(self.profile?.displayName ?? "the host").")
                    Log.shared.info("sync", "Folder Sync target missing", ["side": .plain("remote"), "path": .sensitive(target)])
                }
            }
        }
    }

    /// The path of `path` below `base`, "" for the base itself, nil when outside it. Whole path
    /// components only: /site2 is not inside /site.
    static func relative(_ path: String, base: String, remote: Bool) -> String? {
        remote ? FolderSync.relative(RemotePath.normalize(path), base: RemotePath.normalize(base))
               : FolderSync.relative((path as NSString).standardizingPath, base: (base as NSString).standardizingPath)
    }

    /// Turns Folder Sync on or off for this tab. Turning it on takes the two folders open now
    /// as the base pair.
    func setFolderSync(_ on: Bool) {
        folderSync = on
        folderSyncChosen = on
        if on {
            syncBaseLocal = local.path
            syncBaseRemote = remote.path
            remote.flash("Folder Sync on. Mac \((local.path as NSString).abbreviatingWithTildeInPath) ↔ host \(remote.path)", seconds: 3.5, warning: false)
        } else {
            syncTask?.cancel()
        }
    }

    /// For a restored tab.
    func restoreFolderSync(on: Bool, local l: String?, remote r: String?) {
        folderSync = on
        folderSyncChosen = on
        syncBaseLocal = l
        syncBaseRemote = r
    }

    // MARK: saved state

    struct Saved: Codable {
        var id: UUID
        var customTitle: String?
        var profileID: UUID?
        var localPath: String
        var remotePath: String
        var split: Double?
        var folderSync: Bool?
        var syncBaseLocal: String?
        var syncBaseRemote: String?
    }

    var saved: Saved {
        Saved(id: id, customTitle: customTitle, profileID: profile?.id, localPath: local.path, remotePath: remote.path, split: Double(splitFraction),
              folderSync: folderSyncChosen, syncBaseLocal: syncBaseLocal, syncBaseRemote: syncBaseRemote)
    }
}
