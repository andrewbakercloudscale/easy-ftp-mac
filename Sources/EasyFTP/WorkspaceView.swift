import EasyFTPCore
import SwiftUI

struct MainWindow: View {
    @Environment(AppModel.self) private var app
    @AppStorage(Pref.appearance) private var appearance = AppearanceMode.system.rawValue
    @AppStorage(Pref.tintStrength) private var tintStrength = 0.5
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var app = app
        VStack(spacing: 0) {
            TabStrip()
            if let ws = app.selected {
                WorkspaceView(ws: ws).id(ws.id)
            }
        }
        .background(alignment: .top) {
            // A subtle window tint in the host's colour; local stays neutral.
            if let ws = app.selected, ws.color != .none {
                LinearGradient(colors: [ws.color.color.opacity(0.16 * tintStrength), .clear], startPoint: .top, endPoint: .center)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .top) { BannerView().padding(.top, 44) }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 860, minHeight: 520)
        .preferredColorScheme(AppearanceMode(rawValue: appearance)?.colorScheme)
        .sheet(item: Binding(get: { app.hostKeyPrompts.first }, set: { _ in })) { p in
            HostKeySheet(prompt: p) { app.hostKeyPrompts.removeAll { $0.id == p.id } }.interactiveDismissDisabled().buttonStyle(.house)
        }
        .sheet(item: Binding(get: { app.hostKeyPrompts.isEmpty ? app.secretPrompts.first : nil }, set: { _ in })) { p in
            SecretSheet(prompt: p) { app.secretPrompts.removeAll { $0.id == p.id } }.interactiveDismissDisabled().buttonStyle(.house)
        }
        .sheet(item: Binding(get: { app.hostKeyPrompts.isEmpty && app.secretPrompts.isEmpty ? app.conflictPrompts.first : nil }, set: { _ in })) { p in
            ConflictSheet(prompt: p) { app.conflictPrompts.removeAll { $0.id == p.id } }.interactiveDismissDisabled().buttonStyle(.house)
        }
        .sheet(item: $app.editingProfile) { p in
            ProfileEditor(profile: p, isNew: app.editingIsNew).buttonStyle(.house)
        }
        .onReceive(NotificationCenter.default.publisher(for: .openLogs)) { _ in openWindow(id: "logs") }
    }
}

struct WorkspaceView: View {
    @Environment(AppModel.self) private var app
    let ws: Workspace
    @State private var dragStart: CGFloat?
    static let minPane: CGFloat = 340

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                let total = geo.size.width
                let left = max(Self.minPane, min(total - Self.minPane, total * ws.splitFraction))
                HStack(spacing: 0) {
                    PaneView(ws: ws, pane: ws.local).frame(width: left)
                        .simultaneousGesture(TapGesture().onEnded { ws.focused = .local })
                    divider(total: total, left: left)
                    PaneView(ws: ws, pane: ws.remote).frame(maxWidth: .infinity)
                        .simultaneousGesture(TapGesture().onEnded { ws.focused = .remote })
                }
            }
            ActionBar(ws: ws)
            if app.queueOpen {
                QueueView(filterProfile: nil).frame(height: 210).transition(.move(edge: .bottom))
            }
        }
    }

    private func divider(total: CGFloat, left: CGFloat) -> some View {
        Rectangle()
            .fill(Color.secondary.opacity(0.25))
            .frame(width: 1)
            .overlay(Rectangle().fill(Color.clear).frame(width: 9).contentShape(Rectangle())
                .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                .gesture(DragGesture(minimumDistance: 1).onChanged { v in
                    if dragStart == nil { dragStart = left }
                    let nl = max(Self.minPane, min(total - Self.minPane, (dragStart ?? left) + v.translation.width))
                    ws.splitFraction = nl / total
                }.onEnded { _ in dragStart = nil; app.saveTabs() })
                .onTapGesture(count: 2) { ws.splitFraction = 0.5 })
            .accessibilityLabel("Split divider")
    }
}

/// The two explicit, direction-naming buttons and the queue summary.
struct ActionBar: View {
    @Environment(AppModel.self) private var app
    let ws: Workspace

    var body: some View {
        @Bindable var app = app
        HStack(spacing: 10) {
            Button { app.upload(ws) } label: {
                Label("Upload to host", systemImage: "arrow.right.circle.fill")
            }
            .disabled(!ws.state.isConnected || ws.local.selection.isEmpty)
            .help("Copy the selected Mac files to \(ws.profile?.displayName ?? "the host"): \(ws.remote.path)")
            .keyboardShortcut(.rightArrow, modifiers: [.command, .option])

            Button { app.download(ws) } label: {
                Label("Download to Mac", systemImage: "arrow.left.circle.fill")
            }
            .disabled(!ws.state.isConnected || ws.remote.selection.isEmpty)
            .help("Copy the selected host files to \(ws.local.path)")
            .keyboardShortcut(.leftArrow, modifiers: [.command, .option])

            Spacer()
            Button { withAnimation(.snappy) { app.queueOpen.toggle() } } label: {
                HStack(spacing: 8) {
                    if app.runningCount > 0 { ProgressView().controlSize(.mini) }
                    Text("Transfers: \(app.runningCount) running · \(app.pendingCount) waiting · \(app.completedCount) done")
                        .monospacedDigit()
                    if app.failedCount > 0 {
                        Text("\(app.failedCount) need attention").foregroundStyle(.orange).fontWeight(.semibold)
                    }
                    Image(systemName: app.queueOpen ? "chevron.down" : "chevron.up")
                }
                .font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Transfers: \(app.runningCount) running, \(app.pendingCount) waiting, \(app.completedCount) done. \(app.queueOpen ? "Hide" : "Show") queue")
        }
        .controlSize(.regular)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

struct BannerView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let b = app.banner {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon(b.style)).foregroundStyle(color(b.style)).font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(b.title).font(.callout.weight(.semibold))
                    if let d = b.detail { Text(d).font(.caption).foregroundStyle(.secondary).lineLimit(4).textSelection(.enabled) }
                }
                Spacer(minLength: 8)
                if b.showLogs { Button("Show Log") { openWindow(id: "logs") }.controlSize(.small) }
                Button { app.banner = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
            }
            .padding(12)
            .frame(maxWidth: 560)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(color(b.style).opacity(0.4)))
            .shadow(radius: 8, y: 3)
            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isStaticText)
        }
    }

    private func icon(_ s: Banner.Style) -> String {
        switch s { case .info: return "info.circle.fill"; case .warning: return "exclamationmark.triangle.fill"; case .error: return "xmark.octagon.fill"; case .success: return "checkmark.circle.fill" }
    }
    private func color(_ s: Banner.Style) -> Color {
        switch s { case .info: return .blue; case .warning: return .orange; case .error: return .red; case .success: return .green }
    }
}
