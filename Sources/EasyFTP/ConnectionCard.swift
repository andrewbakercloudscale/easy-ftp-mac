import AppKit
import EasyFTPCore
import SwiftUI

/// Shown in the host pane when it is not connected: saved and recent hosts, a quick connect,
/// and the reason the last attempt failed. The Mac pane stays visible beside it.
struct ConnectionCard: View {
    @Environment(AppModel.self) private var app
    let ws: Workspace
    @State private var search = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                status
                if !app.profileList.isEmpty {
                    HStack {
                        Text("Saved hosts").font(.headline)
                        Spacer()
                        TextField("Search", text: $search).textFieldStyle(.roundedBorder).frame(maxWidth: 160)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 10)], spacing: 10) {
                        ForEach(filtered) { p in ProfileTile(profile: p, ws: ws) }
                    }
                } else {
                    emptyState
                }
                HStack {
                    Button { app.editingIsNew = true; app.editingProfile = HostProfile(label: "", color: .blue) } label: {
                        Label("New Host…", systemImage: "plus")
                    }
                    .controlSize(.large)
                    Menu {
                        let aliases = SSHConfig().aliases
                        if aliases.isEmpty { Text("No Host entries in ~/.ssh/config") }
                        ForEach(aliases, id: \.self) { a in
                            Button(a) {
                                app.editingIsNew = true
                                app.editingProfile = HostProfile(label: a, protocolKind: .sftp, auth: .publicKey, color: .teal, sshAlias: a)
                            }
                        }
                    } label: { Label("From SSH Config", systemImage: "terminal") }
                    .controlSize(.large)
                    .fixedSize()
                }
            }
            .padding(20)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private var filtered: [HostProfile] {
        let all = app.profileList.sorted { ($0.lastUsed ?? .distantPast) > ($1.lastUsed ?? .distantPast) }
        guard !search.isEmpty else { return all }
        return all.filter { $0.displayName.localizedCaseInsensitiveContains(search) || $0.host.localizedCaseInsensitiveContains(search) }
    }

    @ViewBuilder private var status: some View {
        switch ws.state {
        case .connecting(let msg):
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(msg)
                Spacer()
                Button("Cancel") { ws.cancelConnect() }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
        case .failed(let e):
            VStack(alignment: .leading, spacing: 6) {
                Label(e.title, systemImage: e.isSecurity ? "lock.trianglebadge.exclamationmark" : "exclamationmark.triangle.fill")
                    .font(.headline).foregroundStyle(e.isSecurity ? .red : .orange)
                Text(e.detail).font(.callout).textSelection(.enabled)
                if let s = e.suggestion { Text(s).font(.caption).foregroundStyle(.secondary) }
                HStack {
                    if ws.profile != nil, !isBlockingSecurity(e) { Button("Try Again") { ws.reconnect(app: app) }.keyboardShortcut(.defaultAction).buttonStyle(.housePrimary) }
                    if let p = ws.profile { Button("Edit Host…") { app.editingIsNew = false; app.editingProfile = p } }
                    Button("Show Log") { NotificationCenter.default.post(name: .openLogs, object: nil) }
                }
                .padding(.top, 4)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill((e.isSecurity ? Color.red : Color.orange).opacity(0.08)))
            .accessibilityElement(children: .contain)
        case .disconnected:
            VStack(alignment: .leading, spacing: 4) {
                Text("Not connected").font(.title3.weight(.semibold))
                Text(ws.profile.map { "Last used: \($0.displayName). Easy FTP never reconnects on its own after a restart." } ?? "Choose a host to browse it here, beside your Mac.")
                    .font(.callout).foregroundStyle(.secondary)
                if let p = ws.profile {
                    Button { ws.connect(app.profiles.profile(p.id) ?? p, app: app) } label: { Label("Connect to \(p.displayName)", systemImage: "bolt.horizontal.fill") }
                        .controlSize(.large).padding(.top, 6).keyboardShortcut(.defaultAction).buttonStyle(.housePrimary)
                }
            }
        case .connected:
            EmptyView()
        }
    }

    private func isBlockingSecurity(_ e: FTPError) -> Bool { if case .hostKeyChanged = e { return true }; return false }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No saved hosts yet").font(.headline)
            Text("Add an SFTP, SCP or FTPS host, or import one from your ~/.ssh/config. Passwords go in your Keychain, never in Easy FTP's files.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}

struct ProfileTile: View {
    @Environment(AppModel.self) private var app
    let profile: HostProfile
    let ws: Workspace
    @State private var hover = false

    var body: some View {
        Button { ws.connect(profile, app: app) } label: {
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 3).fill(profile.color.color).frame(width: 5)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(profile.displayName).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        if let e = profile.environmentLabel, !e.isEmpty { EnvironmentBadge(text: e, compact: true) }
                    }
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    HStack(spacing: 4) {
                        ProtocolPill(text: profile.protocolKind.short)
                        if profile.sshAlias?.isEmpty == false { ProtocolPill(text: "alias") }
                        if profile.protocolKind == .ftp { Image(systemName: "lock.open.fill").font(.caption2).foregroundStyle(.yellow) }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(hover ? 0.08 : 0.04)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(profile.color.color.opacity(hover ? 0.6 : 0.2)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .contextMenu {
            Button("Connect") { ws.connect(profile, app: app) }
            Button("Connect in New Tab") { app.newTab(profile: profile) }
            Button("Edit…") { app.editingIsNew = false; app.editingProfile = profile }
            Button("Duplicate") { var c = profile; c.id = UUID(); c.label += " copy"; c.lastUsed = nil; app.save(c) }
            Divider()
            Button("Delete…", role: .destructive) {
                let a = NSAlert()
                a.messageText = "Delete “\(profile.displayName)”?"
                a.informativeText = "Its saved password or passphrase is removed from your Keychain too. Files on the host are not touched."
                a.addButton(withTitle: "Delete"); a.addButton(withTitle: "Cancel")
                if a.runModal() == .alertFirstButtonReturn { app.delete(profile) }
            }
        }
        .accessibilityLabel("Connect to \(profile.displayName), \(profile.protocolKind.name)\(profile.environmentLabel.map { ", \($0)" } ?? "")")
    }

    private var subtitle: String {
        if let a = profile.sshAlias, !a.isEmpty { return "ssh alias \(a)" }
        let user = profile.username.isEmpty ? "" : "\(profile.username)@"
        return "\(user)\(profile.host):\(profile.port)"
    }
}

/// SCP-only servers have no listing: copy to and from typed absolute paths, with this tab's
/// transfer history, instead of an invented directory view.
struct ManualPathView: View {
    @Environment(AppModel.self) private var app
    let ws: Workspace
    @State private var remoteFile = ""
    @State private var remoteDir = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Label("SCP-only server: no folder listing", systemImage: "info.circle").font(.headline)
                Text("This server has no SFTP, so Easy FTP cannot show its files and will not guess them. Copy single files using absolute paths. Uploads overwrite directly (no safe replace).")
                    .font(.callout).foregroundStyle(.secondary)
                GroupBox("Upload selected Mac files to folder") {
                    HStack {
                        TextField("/absolute/remote/folder", text: $remoteDir).textFieldStyle(.roundedBorder).font(.body.monospaced())
                        Button("Upload") {
                            guard RemotePath.isSafePath(remoteDir) else { app.show(.warning, "Enter an absolute folder path"); return }
                            app.upload(ws, to: remoteDir)
                        }.disabled(ws.local.selection.isEmpty)
                    }.padding(4)
                }
                GroupBox("Download a remote file to the Mac folder") {
                    HStack {
                        TextField("/absolute/remote/file", text: $remoteFile).textFieldStyle(.roundedBorder).font(.body.monospaced())
                        Button("Download") {
                            guard RemotePath.isSafePath(remoteFile), RemotePath.isSafeName(RemotePath.name(remoteFile)) else { app.show(.warning, "Enter an absolute file path"); return }
                            let e = DirectoryEntry(name: RemotePath.name(remoteFile), path: remoteFile, kind: .file)
                            app.download(ws, entries: [e])
                        }
                    }.padding(4)
                }
                Text("Recent transfers on this host").font(.headline)
                let history = app.jobs.filter { $0.profile.id == ws.profile?.id }.suffix(20).reversed()
                if history.isEmpty { Text("None yet").foregroundStyle(.tertiary) }
                ForEach(Array(history)) { j in
                    HStack {
                        Image(systemName: j.direction == .upload ? "arrow.up" : "arrow.down")
                        Text(j.direction == .upload ? j.remotePath : j.remotePath).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(j.state.label).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(20)
        }
        .onAppear { if remoteDir.isEmpty { remoteDir = ws.remote.path } }
    }
}

extension Notification.Name {
    static let openLogs = Notification.Name("easyftp.openLogs")
}
