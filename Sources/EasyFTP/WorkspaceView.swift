import EasyFTPCore
import SwiftUI

struct MainWindow: View {
    @Environment(AppModel.self) private var app
    @AppStorage(Pref.appearance) private var appearance = AppearanceMode.system.rawValue
    @AppStorage(Pref.tintStrength) private var tintStrength = 0.5
    @Environment(\.openWindow) private var openWindow
    private var dazzled: Bool { appearance == AppearanceMode.dazzle.rawValue }
    @AppStorage(Pref.showSplash) private var showSplashPref = true
    @State private var splash = !SplashState.shown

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
            if dazzled {
                AuroraBackground()
            } else if let ws = app.selected, ws.color != .none {
                LinearGradient(colors: [ws.color.color.opacity(0.16 * tintStrength), .clear], startPoint: .top, endPoint: .center)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
        }
        .overlay { if dazzled { SparkleBurst(trigger: app.celebrations) } }
        .overlay(alignment: .top) { BannerView().padding(.top, 44) }
        .overlay {
            if splash && showSplashPref {
                SplashView { splash = false }
                    .ignoresSafeArea()
                    .transition(.opacity)
                    .zIndex(10)
            }
        }
        .onAppear { SplashState.shown = true }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 860, minHeight: 520)
        .preferredColorScheme(AppearanceMode(rawValue: appearance)?.colorScheme)
        .environment(\.dazzled, dazzled)
        .tint(dazzled ? Dazzle.accent : nil)
        .onAppear { AppearanceSync.apply() }
        .onChange(of: appearance) { _, _ in AppearanceSync.apply() }
        .sheet(item: Binding(get: { app.hostKeyPrompts.first }, set: { _ in })) { p in
            HostKeySheet(prompt: p) { app.hostKeyPrompts.removeAll { $0.id == p.id } }.interactiveDismissDisabled().buttonStyle(.house)
        }
        .sheet(item: Binding(get: { app.hostKeyPrompts.isEmpty ? app.secretPrompts.first : nil }, set: { _ in })) { p in
            SecretSheet(prompt: p) { app.secretPrompts.removeAll { $0.id == p.id } }.interactiveDismissDisabled().buttonStyle(.house)
        }
        .sheet(item: Binding(get: { app.hostKeyPrompts.isEmpty && app.secretPrompts.isEmpty ? app.awsSignIns.first : nil }, set: { _ in })) { r in
            AWSSignInSheet(request: r).interactiveDismissDisabled().buttonStyle(.house)
        }
        .sheet(item: Binding(get: { app.hostKeyPrompts.isEmpty && app.secretPrompts.isEmpty && app.awsSignIns.isEmpty ? app.conflictPrompts.first : nil }, set: { _ in })) { p in
            ConflictSheet(prompt: p) { app.conflictPrompts.removeAll { $0.id == p.id } }.interactiveDismissDisabled().buttonStyle(.house)
        }
        .sheet(isPresented: $app.showingPermissions) { PermissionsSheet().buttonStyle(.house) }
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
                    VStack(spacing: 0) {
                        PaneView(ws: ws, pane: ws.local)
                        PaneActionBar(ws: ws, side: .local)
                    }
                    .frame(width: left)
                    .simultaneousGesture(TapGesture().onEnded { ws.focused = .local })
                    divider(total: total, left: left)
                    VStack(spacing: 0) {
                        PaneView(ws: ws, pane: ws.remote)
                        PaneActionBar(ws: ws, side: .remote)
                    }
                    .frame(maxWidth: .infinity)
                    .simultaneousGesture(TapGesture().onEnded { ws.focused = .remote })
                }
            }
            if app.queueOpen {
                QueueView(filterProfile: nil).frame(height: 210).transition(.move(edge: .bottom))
            }
        }
        .sheet(item: Binding(get: { ws.mirrorReview }, set: { ws.mirrorReview = $0 })) { r in
            MirrorReviewSheet(ws: ws, review: r).buttonStyle(.house)
        }
        .sheet(item: Binding(get: { ws.sshSheet }, set: { ws.sshSheet = $0 })) { s in
            Group {
                switch s {
                case .commands: CommandsSheet(ws: ws)
                case .tunnels: TunnelsSheet(ws: ws)
                }
            }
            .buttonStyle(.house)
        }
    }

    private func divider(total: CGFloat, left: CGFloat) -> some View {
        SplitGrip(dragging: dragStart != nil)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { v in
                if dragStart == nil { dragStart = left }
                let nl = max(Self.minPane, min(total - Self.minPane, (dragStart ?? left) + v.translation.width))
                ws.splitFraction = nl / total
            }.onEnded { _ in dragStart = nil; app.saveTabs() })
            .simultaneousGesture(TapGesture(count: 2).onEnded { withAnimation(.snappy) { ws.splitFraction = 0.5 }; app.saveTabs() })
            .help("Drag to resize the panes. Double-click to split them evenly.")
            .accessibilityLabel("Pane divider")
            .accessibilityHint("Drag to resize the Mac and host panes")
    }
}

/// The line between the two panes, with a grab handle in the middle so it reads as something
/// you can drag. The hit area is wider than what is drawn.
struct SplitGrip: View {
    var dragging: Bool
    @State private var hovering = false

    var body: some View {
        let active = hovering || dragging
        ZStack {
            Rectangle()
                .fill(active ? Color.accentColor.opacity(0.7) : Color.secondary.opacity(0.25))
                .frame(width: active ? 2 : 1)
            RoundedRectangle(cornerRadius: 4)
                .fill(active ? Color.accentColor : Color(nsColor: .controlBackgroundColor))
                .overlay(RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(active ? Color.accentColor : Color.secondary.opacity(0.45), lineWidth: 1))
                .overlay(VStack(spacing: 3) {
                    ForEach(0..<3, id: \.self) { _ in
                        Circle().fill(active ? Color.white : Color.secondary).frame(width: 3, height: 3)
                    }
                })
                .frame(width: 10, height: 44)
                .shadow(color: .black.opacity(0.15), radius: 1, y: 1)
        }
        .frame(width: 11)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { inside in
            hovering = inside
            if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
        }
        .animation(.easeOut(duration: 0.12), value: active)
    }
}

/// Under each pane, the button that sends that pane's selection to the other side: Upload under
/// the Mac, Download under the host. The host side also carries the queue summary.
struct PaneActionBar: View {
    @Environment(AppModel.self) private var app
    let ws: Workspace
    let side: Side

    var body: some View {
        @Bindable var app = app
        HStack(spacing: 10) {
            if side == .local {
                Button { app.upload(ws) } label: {
                    Label("Upload to host", systemImage: "arrow.right.circle.fill")
                }
                .disabled(!ws.state.isConnected || ws.local.selection.isEmpty)
                .help("Copy the selected Mac files to \(ws.profile?.displayName ?? "the host"): \(ws.remote.path)")
                Spacer(minLength: 0)
            } else {
                Button { app.download(ws) } label: {
                    Label("Download to Mac", systemImage: "arrow.left.circle.fill")
                }
                .disabled(!ws.state.isConnected || ws.remote.selection.isEmpty)
                .help("Copy the selected host files to \(ws.local.path)")
                Spacer(minLength: 8)
                Button { withAnimation(.snappy) { app.queueOpen.toggle() } } label: {
                    HStack(spacing: 8) {
                        if app.runningCount > 0 { ProgressView().controlSize(.mini) }
                        Text("Transfers: \(app.runningCount) running · \(app.pendingCount) waiting · \(app.completedCount) done")
                            .monospacedDigit()
                            .fixedSize()
                        if app.failedCount > 0 {
                            Text("\(app.failedCount) need attention").foregroundStyle(.orange).fontWeight(.semibold).fixedSize()
                        }
                        Image(systemName: app.queueOpen ? "chevron.down" : "chevron.up")
                    }
                    .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Transfers: \(app.runningCount) running, \(app.pendingCount) waiting, \(app.completedCount) done. \(app.queueOpen ? "Hide" : "Show") queue")
            }
        }
        .controlSize(.regular)
        .frame(height: 30)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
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
                Button { app.banner = nil } label: { Image(systemName: "xmark") }.buttonStyle(.navIcon)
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
