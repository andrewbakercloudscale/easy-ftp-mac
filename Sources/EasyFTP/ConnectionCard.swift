import AppKit
import EasyFTPCore
import SwiftUI

/// Shown in the host pane when it is not connected: saved and recent hosts, a quick connect,
/// and the reason the last attempt failed. The Mac pane stays visible beside it.
struct ConnectionCard: View {
    @Environment(AppModel.self) private var app
    let ws: Workspace
    @State private var search = ""
    /// A tile click only chooses a host; connecting is always a second, deliberate step
    /// (the Connect button, Return or a double-click), and a production host asks first.
    @State private var chosen: UUID?
    @AppStorage("hostSort") private var sort: HostSort = .recent

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                status
                if !app.profileList.isEmpty {
                    HStack {
                        Text("Saved hosts").font(.headline)
                        Spacer()
                        Picker("Sort", selection: $sort) {
                            ForEach(HostSort.allCases) { Text($0.title).tag($0) }
                        }
                        .labelsHidden().controlSize(.large).fixedSize().help("Sort saved hosts")
                        TextField("Search hosts", text: $search, prompt: Text(""))
                .housePlaceholder("Search hosts", show: search.isEmpty, inset: 8).textFieldStyle(.house).frame(maxWidth: 180)
                    }
                    ForEach(groups, id: \.tag) { g in
                        if sort.byTag {
                            HStack(spacing: 6) {
                                if g.tag.isEmpty { Text("No tag").font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
                                else { EnvironmentBadge(text: g.tag, compact: true) }
                                Text("\(g.hosts.count)").font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.top, 4)
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 10)], spacing: 10) {
                            ForEach(g.hosts) { p in ProfileTile(profile: p, ws: ws, chosen: $chosen) }
                        }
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
                    Spacer(minLength: 0)
                    PermissionsButton()
                }
            }
            .padding(20)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private var filtered: [HostProfile] {
        let all = app.profileList.sorted(by: sort.within)
        guard !search.isEmpty else { return all }
        return all.filter {
            $0.displayName.localizedCaseInsensitiveContains(search) || $0.host.localizedCaseInsensitiveContains(search)
                || ($0.environmentLabel ?? "").localizedCaseInsensitiveContains(search) || ($0.sshAlias ?? "").localizedCaseInsensitiveContains(search)
        }
    }

    /// One group of everything, or one per tag (untagged last) when sorting by tag.
    private var groups: [(tag: String, hosts: [HostProfile])] {
        let list = filtered
        guard sort.byTag else { return [("", list)] }
        let byTag = Dictionary(grouping: list) { ($0.environmentLabel ?? "").uppercased() }
        let tags = byTag.keys.sorted { a, b in
            if a.isEmpty != b.isEmpty { return !a.isEmpty }
            return NaturalSort.less(a, b)
        }
        return tags.map { ($0, byTag[$0] ?? []) }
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
                Text(target == nil ? "Choose a saved host below, then press Connect. Nothing connects on a single click." :
                        "Easy FTP never connects on its own. Press Connect, Return, or double-click a host.")
                    .font(.callout).foregroundStyle(.secondary)
                // Always laid out, so choosing a tile never moves the tiles under the
                // pointer (that turned a double-click into two clicks on different views).
                Button { if let p = target { app.connectConfirmed(p, in: ws) } } label: {
                    Label(target.map { "Connect to \($0.displayName)" } ?? "Connect", systemImage: "bolt.horizontal.fill")
                }
                .controlSize(.large).padding(.top, 6).keyboardShortcut(.defaultAction).buttonStyle(.housePrimary)
                .disabled(target == nil)
            }
        case .connected:
            EmptyView()
        }
    }

    /// The chosen tile, else the host this tab used last.
    private var target: HostProfile? {
        if let id = chosen, let p = app.profiles.profile(id) { return p }
        return ws.profile.flatMap { app.profiles.profile($0.id) ?? $0 }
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

/// Saved-host order. Clicking a tile only chooses it, so a recent-first order no longer
/// moves a tile from under the pointer between clicks.
enum HostSort: String, CaseIterable, Identifiable {
    case recent, name, tagRecent, tagName
    var id: String { rawValue }
    var title: String {
        switch self {
        case .recent: "Recently connected"
        case .name: "Name"
        case .tagRecent: "Tag, then recent"
        case .tagName: "Tag, then name"
        }
    }
    var byTag: Bool { self == .tagRecent || self == .tagName }
    func within(_ a: HostProfile, _ b: HostProfile) -> Bool {
        if self == .recent || self == .tagRecent {
            let x = a.lastUsed ?? .distantPast, y = b.lastUsed ?? .distantPast
            if x != y { return x > y }
        }
        return NaturalSort.less(a.displayName, b.displayName)
    }
}

struct ProfileTile: View {
    @Environment(AppModel.self) private var app
    let profile: HostProfile
    let ws: Workspace
    @Binding var chosen: UUID?
    @State private var hover = false

    private var isChosen: Bool { chosen == profile.id }

    var body: some View {
        Button {
            if NSApp.currentEvent?.clickCount == 2 { app.connectConfirmed(profile, in: ws) } else { chosen = profile.id }
        } label: {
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
            .background(RoundedRectangle(cornerRadius: 10).fill(isChosen ? Color.accentColor.opacity(0.14) : Color.primary.opacity(hover ? 0.08 : 0.04)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(isChosen ? Color.accentColor : profile.color.color.opacity(hover ? 0.6 : 0.2), lineWidth: isChosen ? 2 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .contextMenu {
            Button { app.connectConfirmed(profile, in: ws) } label: { Label("Connect", systemImage: "bolt.horizontal") }
            Button { if app.confirmProduction(profile) { app.newTab(profile: profile) } } label: { Label("Connect in New Tab", systemImage: "plus.square.on.square") }
            Button { app.editingIsNew = false; app.editingProfile = profile } label: { Label("Edit…", systemImage: "pencil") }
            Button { var c = profile; c.id = UUID(); c.label += " copy"; c.lastUsed = nil; app.save(c) } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
            Divider()
            Button(role: .destructive) {
                let a = NSAlert()
                a.messageText = "Delete “\(profile.displayName)”?"
                a.informativeText = "Its saved password or passphrase is removed from your Keychain too. Files on the host are not touched."
                a.addButton(withTitle: "Delete"); a.addButton(withTitle: "Cancel")
                if a.runModal() == .alertFirstButtonReturn { app.delete(profile) }
            } label: { Label("Delete…", systemImage: "trash") }
        }
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .accessibilityHint("Click to choose, double-click to connect")
        .accessibilityLabel("\(profile.displayName), \(profile.protocolKind.name)\(profile.environmentLabel.map { ", \($0)" } ?? "")")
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
                        TextField("/absolute/remote/folder", text: $remoteDir, prompt: Text(""))
                .housePlaceholder("/absolute/remote/folder", show: remoteDir.isEmpty, inset: 8).textFieldStyle(.house).font(.body.monospaced())
                        Button("Upload") {
                            guard RemotePath.isSafePath(remoteDir) else { app.show(.warning, "Enter an absolute folder path"); return }
                            app.upload(ws, to: remoteDir)
                        }.disabled(ws.local.selection.isEmpty)
                    }.padding(4)
                }
                GroupBox("Download a remote file to the Mac folder") {
                    HStack {
                        TextField("/absolute/remote/file", text: $remoteFile, prompt: Text(""))
                .housePlaceholder("/absolute/remote/file", show: remoteFile.isEmpty, inset: 8).textFieldStyle(.house).font(.body.monospaced())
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
