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
    var linkedNavigation = false
    var splitFraction: CGFloat = 0.5
    @ObservationIgnored var connection: RemoteConnection?
    @ObservationIgnored private var linkBaseLocal: String?
    @ObservationIgnored private var linkBaseRemote: String?
    @ObservationIgnored private var suppressLink = false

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
        linkedNavigation = p.linkedNavigation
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
                self.linkBaseLocal = self.local.path
                self.linkBaseRemote = start
                app.noteRecent(p)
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

    /// Easy FTP 1's directory synchronisation: moving into a sub-folder on one side moves the
    /// other side to the same relative folder, when it exists.
    func linkedMove(from side: Side) {
        guard linkedNavigation, state.isConnected, !suppressLink, let bl = linkBaseLocal, let br = linkBaseRemote else { return }
        suppressLink = true
        defer { suppressLink = false }
        if side == .remote {
            guard remote.path.hasPrefix(br) else { return }
            let rel = String(remote.path.dropFirst(br.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let target = rel.isEmpty ? bl : (bl as NSString).appendingPathComponent(rel)
            var d: ObjCBool = false
            if FileManager.default.fileExists(atPath: target, isDirectory: &d), d.boolValue, target != local.path { local.go(target) }
        } else {
            guard local.path.hasPrefix(bl) else { return }
            let rel = String(local.path.dropFirst(bl.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let target = rel.isEmpty ? br : RemotePath.join(br, rel)
            if target != remote.path { remote.go(target) }
        }
    }

    func resetLinkBase() {
        linkBaseLocal = local.path
        linkBaseRemote = remote.path
    }

    // MARK: saved state

    struct Saved: Codable {
        var id: UUID
        var customTitle: String?
        var profileID: UUID?
        var localPath: String
        var remotePath: String
        var split: Double?
    }

    var saved: Saved {
        Saved(id: id, customTitle: customTitle, profileID: profile?.id, localPath: local.path, remotePath: remote.path, split: Double(splitFraction))
    }
}
