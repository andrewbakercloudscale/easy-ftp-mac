import EasyFTPCore
import SwiftUI
import UniformTypeIdentifiers

/// A compact, Ghostty-style tab strip in the title bar. Each tab is a whole Mac ↔ host
/// workspace: colour marker, short name, environment label, connection and transfer state.
struct TabStrip: View {
    @Environment(AppModel.self) private var app
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dazzled) private var dazzled
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: 78) // traffic lights
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(app.workspaces) { ws in
                        TabItem(ws: ws, selected: ws.id == app.selected?.id)
                    }
                }
                .padding(.vertical, 5)
            }
            UpdatePill()
            Button { app.newTab() } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.navIcon)
            .help("New tab (⌘T)")
            .accessibilityLabel("New tab")
            .padding(.leading, 6)
            Button { openSettings() } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.navIcon)
            .help("Settings (⌘,)")
            .accessibilityLabel("Settings")
            .padding(.leading, 4)
            .padding(.trailing, 6)
        }
        .frame(height: 36)
        .background(WindowDragArea())
        .background(scheme == .dark ? Color.black.opacity(0.35) : Color.black.opacity(0.06))
        .overlay(alignment: .bottom) {
            if dazzled {
                // A neon seam under the tabs.
                LinearGradient(colors: Dazzle.rainbow, startPoint: .leading, endPoint: .trailing)
                    .frame(height: 2)
                    .shadow(color: Dazzle.accent.opacity(0.8), radius: 4)
                    .allowsHitTesting(false)
            } else {
                Divider()
            }
        }
    }
}

struct TabItem: View {
    @Environment(AppModel.self) private var app
    let ws: Workspace
    let selected: Bool
    @Environment(\.dazzled) private var dazzled
    @State private var hover = false
    @State private var renaming = false
    @State private var newName = ""

    private var jobs: Int { ws.profile.map { p in app.jobs.filter { $0.profile.id == p.id && !$0.state.isTerminal }.count } ?? 0 }

    var body: some View {
        HStack(spacing: 6) {
            Capsule().fill(ws.color == .none ? Color.secondary.opacity(0.4) : ws.color.color).frame(width: 4, height: 16)
            stateIcon
            if renaming {
                TextField("Name", text: $newName, onCommit: commitRename)
                    .textFieldStyle(.plain).frame(width: 120).onExitCommand { renaming = false }
            } else {
                Text(ws.title).font(.system(size: 12, weight: selected ? .semibold : .regular)).lineLimit(1)
            }
            if let env = ws.profile?.environmentLabel, !env.isEmpty { EnvironmentBadge(text: env, compact: true) }
            if let p = ws.protocolLabel { Text(p).font(.system(size: 9, weight: .medium, design: .monospaced)).foregroundStyle(.secondary) }
            if jobs > 0 {
                HStack(spacing: 2) {
                    Image(systemName: "arrow.up.arrow.down").font(.system(size: 9, weight: .bold))
                    Text("\(jobs)").font(.system(size: 10, weight: .semibold)).monospacedDigit()
                }
                .foregroundStyle(.white).padding(.horizontal, 5).padding(.vertical, 1)
                .background(Capsule().fill(Color.accentColor))
                .accessibilityLabel("\(jobs) transfers active")
            }
            Button { app.requestClose(ws) } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Color.primary).frame(width: 14, height: 14)
            }
            .buttonStyle(.plain)
            .opacity(hover || selected ? 1 : 0)
            .accessibilityLabel("Close tab \(ws.title)")
        }
        .padding(.horizontal, 9)
        .frame(height: 26)
        .frame(minWidth: 110, maxWidth: 260)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(selected ? (dazzled ? Dazzle.glass : Color(nsColor: .windowBackgroundColor)) : Color.primary.opacity(hover ? 0.07 : 0))
                .shadow(color: dazzled && selected ? Dazzle.accent.opacity(0.6) : .black.opacity(selected ? 0.15 : 0), radius: dazzled ? 6 : 1, y: 0.5)
        )
        .overlay { if dazzled && selected { RainbowStroke(cornerRadius: 7, lineWidth: 1.2) } }
        .overlay(alignment: .top) {
            if selected && ws.color != .none { RoundedRectangle(cornerRadius: 1).fill(ws.color.color).frame(height: 2).padding(.horizontal, 8) }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { startRename() }
        .onTapGesture { app.selectedID = ws.id }
        .onHover { hover = $0 }
        .draggable(ws.id.uuidString) { Text(ws.title).padding(6).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6)) }
        .dropDestination(for: String.self) { items, _ in
            guard let s = items.first, let id = UUID(uuidString: s) else { return false }
            app.move(id, before: ws.id)
            return true
        }
        .contextMenu {
            Button { startRename() } label: { Label("Rename Tab…", systemImage: "pencil") }
            Button { app.duplicate(ws) } label: { Label("Duplicate Tab", systemImage: "plus.square.on.square") }
            Divider()
            Button { app.move(ws.id, by: -1) } label: { Label("Move Left", systemImage: "arrow.left") }
            Button { app.move(ws.id, by: 1) } label: { Label("Move Right", systemImage: "arrow.right") }
            Divider()
            if ws.state.isConnected { Button { ws.disconnect() } label: { Label("Disconnect", systemImage: "eject") } }
            else if ws.profile != nil { Button { ws.reconnect(app: app) } label: { Label("Reconnect", systemImage: "arrow.clockwise") } }
            Button { app.requestClose(ws) } label: { Label("Close Tab", systemImage: "xmark") }
            Button { app.closeOthers(ws) } label: { Label("Close Other Tabs", systemImage: "xmark.square") }.disabled(app.workspaces.count < 2)
        }
        .onChange(of: app.renamingTab) { _, id in if id == ws.id { startRename(); app.renamingTab = nil } }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Tab \(ws.title), \(stateText)\(ws.profile?.environmentLabel.map { ", \($0)" } ?? "")")
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }

    @ViewBuilder private var stateIcon: some View {
        switch ws.state {
        case .connected: Circle().fill(Color.green).frame(width: 7, height: 7)
        case .connecting: ProgressView().controlSize(.mini).frame(width: 10, height: 10)
        case .failed: Image(systemName: "exclamationmark.circle.fill").font(.system(size: 10)).foregroundStyle(.orange)
        case .disconnected: Circle().strokeBorder(Color.secondary, lineWidth: 1).frame(width: 7, height: 7)
        }
    }

    private var stateText: String {
        switch ws.state {
        case .connected: return "connected"
        case .connecting: return "connecting"
        case .failed: return "connection failed"
        case .disconnected: return "not connected"
        }
    }

    private func startRename() { newName = ws.title; renaming = true }

    private func commitRename() {
        let t = newName.trimmingCharacters(in: .whitespaces)
        ws.customTitle = t.isEmpty ? nil : t
        renaming = false
        app.saveTabs()
    }
}

/// Always visible on the main window when a newer version is out: one click opens About,
/// where it installs.
struct UpdatePill: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if case .available(let r) = app.updateStatus {
            Button { openWindow(id: "about") } label: {
                Label("Update to \(r.version)", systemImage: "arrow.down.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.housePrimary)
            .controlSize(.small)
            .help("Easy FTP \(r.version) is available. Click to see what's new and install.")
            .padding(.leading, 6)
        }
    }
}
