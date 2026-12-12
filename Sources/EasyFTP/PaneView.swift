import AppKit
import EasyFTPCore
import QuickLook
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

/// One file browser pane: heading, navigation bar, the file table and a status line. The host
/// pane shows the connection card in the same space when it is not connected.
struct PaneView: View {
    /// Looked up once: the first `Host.current()` call can block on the network.
    static let computerName = Host.current().localizedName ?? ""

    @Environment(AppModel.self) private var app
    let ws: Workspace
    @Bindable var pane: PaneModel
    @AppStorage(Pref.density) private var density = RowDensity.regular.rawValue
    @AppStorage(Pref.fontScale) private var fontScale = 1.0
    @AppStorage(Pref.showPermissions) private var showPermissions = true
    @AppStorage(Pref.showKind) private var showKind = true
    @AppStorage(Pref.confirmDelete) private var confirmDelete = true
    @AppStorage(Pref.monoSizes) private var monoSizes = true
    @AppStorage(Pref.accent) private var accent = AccentChoice.workspace.rawValue
    @Environment(\.dazzled) private var dazzled
    @State private var pathText = ""
    @FocusState private var pathFocused: Bool
    @FocusState private var tableFocused: Bool
    @State private var sortOrder: [KeyPathComparator<DirectoryEntry>] = [KeyPathComparator(\.name)]
    @State private var columns = TableColumnCustomization<DirectoryEntry>()
    @State private var quickLookURL: URL?
    @State private var quickLookURLs: [URL] = []
    @State private var nameSheet: NameSheet?
    @State private var permissionsFor: PermissionsTarget?
    @State private var dropTargeted = false
    @State private var width: CGFloat = 600
    @State private var renamingFavorite: FavoriteFolder?
    @State private var hoveredFavorite: UUID?
    @State private var hoverShown = false
    @AppStorage(Pref.doubleClickTransfers) private var doubleClickTransfers = false
    @FocusState private var gridFocused: Bool

    struct PermissionsTarget: Identifiable {
        let id = UUID()
        let entries: [DirectoryEntry]
    }

    struct NameSheet: Identifiable {
        enum Mode { case newFolder, rename(DirectoryEntry) }
        let id = UUID()
        let mode: Mode
        var text: String
    }

    private var isRemote: Bool { pane.side == .remote }
    private var compact: Bool { width < 430 }
    private var tint: Color { isRemote ? (AccentChoice(rawValue: accent) ?? .workspace).color(workspace: ws.color) : .accentColor }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if isRemote && !ws.state.isConnected {
                ConnectionCard(ws: ws)
            } else {
                navBar
                Divider()
                if !favorites.isEmpty {
                    favoritesBar
                    Divider()
                }
                if isRemote && !ws.capabilities.contains(.list) {
                    ManualPathView(ws: ws)
                } else {
                    browser
                }
                Divider()
                statusLine
            }
        }
        .background(GeometryReader { g in Color.clear.onAppear { width = g.size.width }.onChange(of: g.size.width) { _, w in width = w } })
        .onChange(of: pane.path) { _, _ in
            pathText = pane.path
            ws.linkedMove(from: pane.side)
        }
        .onAppear { pathText = pane.path; applyColumnVisibility() }
        .onChange(of: compact) { _, _ in applyColumnVisibility() }
        .onChange(of: showKind) { _, _ in applyColumnVisibility() }
        .onChange(of: showPermissions) { _, _ in applyColumnVisibility() }
        .onChange(of: pathFocused) { _, f in if f { ws.focused = pane.side } }
        .onChange(of: tableFocused) { _, f in if f { ws.focused = pane.side } }
        .onChange(of: gridFocused) { _, f in if f { ws.focused = pane.side } }
        .onChange(of: pane.lastLoaded) { _, _ in pane.cacheColumn(pane.path, pane.entries) }
        .quickLookPreview($quickLookURL, in: quickLookURLs)
        .sheet(item: $nameSheet) { sheet in nameSheetView(sheet).buttonStyle(.house) }
        .sheet(item: $permissionsFor) { t in
            HostPermissionsSheet(entries: t.entries, host: "\(ws.profile?.displayName ?? "Host"): \(pane.path)") { mode in
                permissionsFor = nil
                applyPermissions(mode, to: t.entries)
            } onCancel: { permissionsFor = nil }
            .buttonStyle(.house)
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusPath)) { n in
            if (n.object as? UUID) == ws.id && ws.focused == pane.side { pathFocused = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: .deleteSelection)) { n in
            if (n.object as? UUID) == ws.id && ws.focused == pane.side && !pathFocused { delete(pane.selectedEntries) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .paneCommand)) { n in
            guard (n.object as? UUID) == ws.id, ws.focused == pane.side, let cmd = n.userInfo?["command"] as? String else { return }
            switch cmd {
            case "newFolder":
                if !(isRemote && !ws.capabilities.contains(.mkdir)) && !(isRemote && !ws.state.isConnected) {
                    nameSheet = NameSheet(mode: .newFolder, text: "untitled folder")
                }
            case "rename":
                let sel = pane.selectedEntries
                if sel.count == 1, let e = sel.first, !(isRemote && !ws.capabilities.contains(.rename)) {
                    nameSheet = NameSheet(mode: .rename(e), text: e.name)
                }
            default: break
            }
        }
        .sheet(item: $renamingFavorite) { f in
            NameEntrySheet(title: "Rename Favourite", actionTitle: "Rename",
                           location: f.path, text: f.name) { name in
                renamingFavorite = nil
                guard let name, let id = ws.profile?.id else { return }
                app.updateFavorites(of: id) { $0.renameFavorite(f.id, to: name) }
            }
            .buttonStyle(.house)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(isRemote ? "Host files" : "Mac files")
    }

    // MARK: header

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: isRemote ? "server.rack" : "laptopcomputer")
                .foregroundStyle(isRemote ? tint : .secondary)
            Text(isRemote ? "HOST" : "MAC")
                .font(.system(size: 11, weight: .bold, design: .rounded)).tracking(1.2)
                .foregroundStyle(isRemote ? tint : .secondary)
            if isRemote, let p = ws.profile {
                Text(p.displayName).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                if let env = p.environmentLabel, !env.isEmpty { EnvironmentBadge(text: env) }
                ProtocolPill(text: ws.connection?.protocolDescription.isEmpty == false ? ws.connection!.protocolDescription : p.protocolKind.name)
                if p.protocolKind == .ftp { UnencryptedBadge() }
            } else if !isRemote {
                // "This Mac", not the computer's network name: screenshots and screen shares
                // should not show it. The name is one hover away.
                Text("This Mac").font(.system(size: 12, weight: .semibold)).lineLimit(1).foregroundStyle(.secondary)
                    .help(PaneView.computerName)
            }
            Spacer(minLength: 4)
            if isRemote && ws.state.isConnected {
                if !compact {
                    if ws.profile?.protocolKind.isSSH == true { SSHToolsMenu(ws: ws) }
                    MirrorMenu(ws: ws)
                    FolderSyncToggle(ws: ws, tint: tint)
                }
                Button { ws.disconnect() } label: { Image(systemName: "eject") }
                    .buttonStyle(.navIcon).help("Disconnect").accessibilityLabel("Disconnect")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(isRemote ? tint.opacity(0.10) : Color.primary.opacity(0.03))
        .overlay(alignment: .bottom) { if isRemote { Rectangle().fill(tint.opacity(0.7)).frame(height: 2) } }
    }

    // MARK: navigation bar

    private var navBar: some View {
        HStack(spacing: 4) {
            Group {
                Button { pane.goBack() } label: { Image(systemName: "chevron.left") }.disabled(pane.back.isEmpty).help("Back").accessibilityLabel("Back")
                Button { pane.goForward() } label: { Image(systemName: "chevron.right") }.disabled(pane.forward.isEmpty).help("Forward").accessibilityLabel("Forward")
                Button { pane.goUp() } label: { Image(systemName: "arrow.up") }.help("Enclosing folder").accessibilityLabel("Up one folder")
                Button { pane.reload() } label: { Image(systemName: "arrow.clockwise") }.help("Refresh (⌘R)").accessibilityLabel("Refresh")
            }
            .buttonStyle(.navIcon)

            TextField("Path", text: $pathText, prompt: Text(""))
                .housePlaceholder("Path", show: pathText.isEmpty, inset: 8)
                .textFieldStyle(.house)
                .font(.system(size: 11 * fontScale, design: .monospaced))
                .focused($pathFocused)
                .onSubmit { navigateTyped() }
                .accessibilityLabel(isRemote ? "Host path" : "Mac path")
            if ws.profile != nil {
                Button { app.toggleFavorite(in: ws, side: pane.side) } label: {
                    Image(systemName: isFavorite ? "star.fill" : "star")
                        .foregroundStyle(isFavorite ? Color.yellow : Color.primary)
                }
                .buttonStyle(.navIcon)
                .help(isFavorite ? "Remove this folder from \(ws.profile?.displayName ?? "this host")'s favourites (⌘D)"
                                 : "Add this folder to \(ws.profile?.displayName ?? "this host")'s favourites (⌘D)")
                .accessibilityLabel(isFavorite ? "Remove from favourites" : "Add to favourites")
            }
            if !compact {
                TextField("Filter", text: $pane.filter, prompt: Text(""))
                .housePlaceholder("Filter", show: pane.filter.isEmpty, inset: 8)
                    .textFieldStyle(.house)
                    .frame(width: 110)
                    .accessibilityLabel("Filter files")
            }
            viewModeMenu
            Menu {
                Button { nameSheet = NameSheet(mode: .newFolder, text: "untitled folder") } label: { Label("New Folder…", systemImage: "folder.badge.plus") }
                    .disabled(isRemote && !ws.capabilities.contains(.mkdir))
                if ws.profile != nil {
                    Button { app.toggleFavorite(in: ws, side: pane.side) } label: {
                        Label(isFavorite ? "Remove from Favourites" : "Add to Favourites", systemImage: isFavorite ? "star.slash" : "star")
                    }
                }
                Divider()
                Toggle(isOn: $pane.showHidden) { Label("Show Hidden Files", systemImage: "eye") }
                Toggle(isOn: $pane.foldersFirst) { Label("Folders First", systemImage: "folder") }
                Toggle(isOn: $doubleClickTransfers) {
                    Label(isRemote ? "Double-Click Downloads Files" : "Double-Click Uploads Files", systemImage: "cursorarrow.click.2")
                }
                Divider()
                if !isRemote { Button { chooseFolder() } label: { Label("Choose Folder…", systemImage: "folder.badge.questionmark") } }
                if !isRemote { Button { pane.go(NSHomeDirectory()) } label: { Label("Go Home", systemImage: "house") } }
                if isRemote, let c = ws.connection { Button { pane.go(c.homePath) } label: { Label("Go to Home Folder", systemImage: "house") } }
                Button { copyToPasteboard(pane.path) } label: { Label("Copy Folder Path", systemImage: "doc.on.doc") }
            } label: { menuLabel("ellipsis.circle") }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().navChip().accessibilityLabel("More")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }

    // MARK: favourites (per session, like a browser's bookmarks bar)

    private var favSide: FavoriteFolder.Side { isRemote ? .remote : .local }
    private var favorites: [FavoriteFolder] { ws.profile?.favorites(on: favSide) ?? [] }
    private var isFavorite: Bool { ws.profile?.isFavorite(pane.path, on: favSide) ?? false }

    private var favoritesBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Image(systemName: "star.fill").font(.system(size: 10)).foregroundStyle(.yellow)
                    .accessibilityHidden(true)
                ForEach(Array(favorites.enumerated()), id: \.element.id) { i, f in
                    favoriteChip(f, index: i)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
        .background(Color.secondary.opacity(0.05))
        // Hovering a favourite shows its full path after a short pause, like a browser bookmark.
        .task(id: hoveredFavorite) {
            hoverShown = false
            guard hoveredFavorite != nil else { return }
            try? await Task.sleep(for: .milliseconds(450))
            if !Task.isCancelled { hoverShown = true }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Favourite folders")
    }

    private func favoriteChip(_ f: FavoriteFolder, index: Int) -> some View {
        let current = f.path == pane.path
        return Button { pane.go(f.path) } label: {
            HStack(spacing: 4) {
                Image(systemName: f.path == "/" ? "externaldrive" : "folder.fill")
                    .font(.system(size: 10))
                Text(f.name).font(.system(size: 11 * fontScale, weight: current ? .semibold : .regular))
                    .fixedSize()
            }
            .foregroundStyle(current ? Color.white : Color.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(current ? tint : Color(nsColor: .controlBackgroundColor)))
            .overlay(Capsule().strokeBorder(current ? Color.clear : Color.secondary.opacity(0.3), lineWidth: 0.5))
            .contentShape(Capsule())
            .help(f.path)
        }
        .buttonStyle(.plain)
        .onHover { inside in hoveredFavorite = inside ? f.id : (hoveredFavorite == f.id ? nil : hoveredFavorite) }
        .popover(isPresented: Binding(get: { hoveredFavorite == f.id && hoverShown },
                                      set: { if !$0 { hoverShown = false } }), arrowEdge: .bottom) {
            Text(f.path)
                .font(.system(size: 11, design: .monospaced))
                .fixedSize()
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
        }
        .contextMenu {
            Button { pane.go(f.path) } label: { Label("Open", systemImage: "folder") }
            Button { renamingFavorite = f } label: { Label("Rename…", systemImage: "pencil") }
            Divider()
            Button { moveFavorite(f, by: -1) } label: { Label("Move Left", systemImage: "arrow.left") }
                .disabled(index == 0)
            Button { moveFavorite(f, by: 1) } label: { Label("Move Right", systemImage: "arrow.right") }
                .disabled(index == favorites.count - 1)
            Divider()
            Button { copyToPasteboard(f.path) } label: { Label("Copy Path", systemImage: "doc.on.doc") }
            Button(role: .destructive) {
                if let id = ws.profile?.id { app.updateFavorites(of: id) { $0.removeFavorite(f.id) } }
            } label: { Label("Remove from Favourites", systemImage: "star.slash") }
        }
        .accessibilityLabel("Favourite \(f.name)\(current ? ", current folder" : "")")
    }

    private func moveFavorite(_ f: FavoriteFolder, by offset: Int) {
        guard let id = ws.profile?.id else { return }
        app.updateFavorites(of: id) { $0.moveFavorite(f.id, by: offset) }
    }

    /// A menu's icon plus its chevron, drawn by SwiftUI at full strength (system menu labels are dimmed).
    private func menuLabel(_ symbol: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
        }
        .foregroundStyle(Color.primary)
        .padding(.horizontal, 3)
        .contentShape(Rectangle())
    }

    private var viewModeMenu: some View {
        Menu {
            Picker("View", selection: $pane.viewMode) {
                ForEach(ViewMode.allCases) { m in Text(m.title).tag(m) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            menuLabel(pane.viewMode.symbol)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .fixedSize()
        .navChip()
        .help("View this folder as icons, a list, columns or a gallery (⌃⌘1–4)")
        .accessibilityLabel("View mode")
    }

    private func navigateTyped() {
        let t = pathText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { pathText = pane.path; return }
        if isRemote {
            guard t.hasPrefix("/") else { app.show(.warning, "Use an absolute path", "Host paths start with /."); pathText = pane.path; return }
            pane.go(t)
        } else {
            let expanded = (t as NSString).expandingTildeInPath
            var d: ObjCBool = false
            guard FileManager.default.fileExists(atPath: expanded, isDirectory: &d), d.boolValue else {
                app.show(.warning, "No such folder on this Mac", expanded); pathText = pane.path; return
            }
            pane.go(expanded)
        }
        tableFocused = true
    }

    private func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.directoryURL = URL(fileURLWithPath: pane.path)
        if p.runModal() == .OK, let u = p.url { pane.go(u.path) }
    }

    // MARK: table

    private var table: some View {
        Table(of: DirectoryEntry.self, selection: $pane.selection, sortOrder: $sortOrder, columnCustomization: $columns) {
            TableColumn("Name", value: \.name) { e in
                HStack(spacing: 6) {
                    Image(systemName: Icons.symbol(for: e)).foregroundStyle(Icons.tint(for: e)).frame(width: 16)
                    Text(e.name).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(e.isHidden ? .secondary : .primary)
                    if e.kind == .symlink { Text("alias").font(.caption2).foregroundStyle(.purple) }
                }
                .padding(.vertical, (RowDensity(rawValue: density) ?? .regular).padding)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(e.kindDescription) \(e.name)\(e.size.map { ", \(ByteFormat.string($0))" } ?? "")")
            }
            .width(min: 140, ideal: 220)
            .customizationID("name")
            .disabledCustomizationBehavior(.visibility)

            TableColumn("Size", value: \.sortSize) { e in
                Text(e.isDirectory ? "—" : ByteFormat.string(e.size))
                    .font(monoSizes ? .system(size: 11 * fontScale, design: .monospaced) : .system(size: 12 * fontScale))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 60, ideal: 80, max: 120)
            .customizationID("size")

            TableColumn("Modified", value: \.sortDate) { e in
                Text(e.modified.map { dateFormatter.string(from: $0) } ?? "—").foregroundStyle(.secondary).lineLimit(1)
            }
            .width(min: 90, ideal: 140, max: 200)
            .customizationID("modified")

            TableColumn("Kind", value: \.kindDescription) { e in
                Text(e.kindDescription).foregroundStyle(.secondary).lineLimit(1)
            }
            .width(min: 50, ideal: 70, max: 140)
            .customizationID("kind")

            TableColumn("Permissions", value: \.sortPerms) { e in
                Text(e.permissions ?? "—").font(.system(size: 11 * fontScale, design: .monospaced)).foregroundStyle(.secondary)
            }
            .width(min: 80, ideal: 95, max: 120)
            .customizationID("permissions")
        } rows: {
            ForEach(pane.displayed) { e in
                if isRemote {
                    TableRow(e)
                        .itemProvider { remoteProvider(for: e) }
                        .dropDestination(for: URL.self) { urls in
                            guard e.isDirectory || e.targetIsDirectory else { return }
                            app.upload(ws, paths: urls.map(\.path), to: e.path)
                        }
                } else {
                    TableRow(e)
                        .itemProvider { NSItemProvider(contentsOf: URL(fileURLWithPath: e.path)) }
                        .dropDestination(for: RemoteItemsPayload.self) { payloads in
                            guard e.isDirectory || e.targetIsDirectory else { return }
                            receiveRemote(payloads, into: e.path)
                        }
                }
            }
        }
        .font(.system(size: 12 * fontScale))
        .scrollContentBackground(dazzled ? .hidden : .automatic)
        .background(dazzled ? Dazzle.glass : .clear)
        .focused($tableFocused)
        .onChange(of: sortOrder) { _, new in applySort(new) }
        .contextMenu(forSelectionType: String.self) { ids in
            contextMenu(ids)
        } primaryAction: { ids in
            open(ids)
        }
        .onKeyPress(.space) {
            quickLook(); return .handled
        }
        .onDeleteCommand { delete(pane.selectedEntries) }
        .onCopyCommand { copyProviders() }
    }

    /// The folder's contents in the pane's chosen view, with the drop target and status overlays.
    private var browser: some View {
        Group {
            switch pane.viewMode {
            case .list: table
            case .icons: iconGrid
            case .columns: columnBrowser
            case .gallery: gallery
            }
        }
        .modifier(PaneDropModifier(isRemote: isRemote, targeted: $dropTargeted, onURLs: { urls in
            app.upload(ws, paths: urls.map(\.path))
        }, onRemote: { payloads in
            receiveRemote(payloads, into: pane.path)
        }))
        .overlay {
            if pane.loading && pane.entries.isEmpty {
                ProgressView().controlSize(.small)
            } else if let e = pane.error {
                Color(nsColor: .textBackgroundColor)
                    .overlay { ErrorPlaceholder(error: e) { pane.reload() } }
            } else if pane.displayed.isEmpty && !pane.loading && pane.viewMode != .columns {
                Text(pane.filter.isEmpty ? "Empty folder" : "No matches").foregroundStyle(.tertiary)
            }
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 6).strokeBorder(tint, lineWidth: 3).padding(2)
                    .overlay(alignment: .bottom) {
                        Text(isRemote ? "Upload to \(RemotePath.name(pane.path))" : "Download to \((pane.path as NSString).lastPathComponent)")
                            .font(.callout.weight(.semibold)).padding(8).background(.regularMaterial, in: Capsule()).padding(10)
                    }
                    .allowsHitTesting(false)
            }
        }
    }

    private func applyColumnVisibility() {
        columns[visibility: "kind"] = (compact || !showKind) ? .hidden : .visible
        columns[visibility: "permissions"] = (compact || !showPermissions) ? .hidden : .visible
        columns[visibility: "modified"] = width < 330 ? .hidden : .visible
    }

    private func applySort(_ order: [KeyPathComparator<DirectoryEntry>]) {
        guard let first = order.first else { return }
        let asc = first.order == .forward
        switch first.keyPath {
        case \DirectoryEntry.name: pane.sortKey = .name
        case \DirectoryEntry.sortSize: pane.sortKey = .size
        case \DirectoryEntry.sortDate: pane.sortKey = .modified
        case \DirectoryEntry.kindDescription: pane.sortKey = .kind
        case \DirectoryEntry.sortPerms: pane.sortKey = .permissions
        default: break
        }
        pane.ascending = asc
    }

    private func remoteProvider(for e: DirectoryEntry) -> NSItemProvider {
        let p = NSItemProvider()
        let entries = pane.selection.contains(e.id) ? pane.selectedEntries : [e]
        let payload = RemoteItemsPayload(workspace: ws.id, profile: ws.profile?.id ?? UUID(), entries: entries)
        if let data = try? JSONEncoder().encode(payload) {
            p.registerDataRepresentation(forTypeIdentifier: UTType.easyFTPRemote.identifier, visibility: .ownProcess) { done in
                done(data, nil); return nil
            }
        }
        p.suggestedName = e.name
        // Outside Easy FTP (Finder, the Desktop, other apps) the item arrives as a file:
        // it is downloaded through the queue when dropped, then handed over.
        if e.kind == .file || e.kind == .directory, ws.state.isConnected {
            let type = e.isDirectory ? UTType.folder : (UTType(filenameExtension: (e.name as NSString).pathExtension) ?? .data)
            let w = ws, a = app
            p.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { done in
                let progress = Progress(totalUnitCount: 1)
                Task { @MainActor in
                    do {
                        let url = try await DragOut.fetch(e, from: w, app: a)
                        done(url, false, nil)
                    } catch { done(nil, false, error) }
                    progress.completedUnitCount = 1
                }
                return progress
            }
        }
        return p
    }

    private func receiveRemote(_ payloads: [RemoteItemsPayload], into dir: String) {
        // Only entries from this tab's own host: the Mac pane always pairs with the current host.
        var entries: [DirectoryEntry] = []
        var seen = Set<String>()
        for p in payloads where p.workspace == ws.id {
            for e in p.entries where seen.insert(e.path).inserted { entries.append(e) }
        }
        guard !entries.isEmpty else {
            if !payloads.isEmpty { app.show(.warning, "Drag from this tab's host pane", "Copies between two different hosts are not supported in this version.") }
            return
        }
        app.download(ws, entries: entries, to: dir)
    }

    // MARK: actions

    private func open(_ ids: Set<String>) {
        let items = pane.displayed.filter { ids.contains($0.id) }
        // By default a double-click never starts a transfer. With the "Double-click uploads /
        // downloads" option on, double-clicking files copies them to the folder open on the
        // other side; folders still open, so browsing works the same.
        if doubleClickTransfers {
            let files = items.filter { !($0.isDirectory || $0.targetIsDirectory) }
            if !files.isEmpty && files.count == items.count {
                guard ws.state.isConnected else {
                    app.show(.info, "Not connected", "Connect to a host to \(isRemote ? "download" : "upload") by double-click.")
                    return
                }
                if isRemote { app.download(ws, entries: files) } else { app.upload(ws, paths: files.map(\.path)) }
                return
            }
        }
        guard items.count == 1, let e = items.first else {
            if !items.isEmpty && !isRemote { quickLook() }
            return
        }
        if e.isDirectory || e.targetIsDirectory {
            pane.go(e.path)
        } else if isRemote {
            preview(e)
        } else {
            quickLook()
        }
    }

    private func quickLook() {
        let sel = pane.selectedEntries.filter { !$0.isDirectory }
        guard !sel.isEmpty else { return }
        if isRemote { if let e = sel.first { preview(e) }; return }
        quickLookURLs = sel.map { URL(fileURLWithPath: $0.path) }
        quickLookURL = quickLookURLs.first
    }

    /// Downloads a remote file to a private cache, read-only, and opens Quick Look on it.
    private func preview(_ e: DirectoryEntry) {
        guard let c = ws.connection else { return }
        if let s = e.size, s > 200 * 1024 * 1024 {
            app.show(.info, "Too large to preview", "Download \(e.name) to open it."); return
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("EasyFTP-Preview", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let local = dir.appendingPathComponent("\(UUID().uuidString.prefix(6))-\(e.name)")
        app.show(.info, "Fetching preview…", e.name, seconds: 2)
        let path = e.path
        Task {
            do {
                try await c.run { b, tok in
                    FileManager.default.createFile(atPath: local.path, contents: nil)
                    guard let h = FileHandle(forWritingAtPath: local.path) else { throw FTPError.local("Could not create the preview file.") }
                    defer { try? h.close() }
                    try b.read(path, offset: 0, cancel: tok) { try h.write(contentsOf: $0) }
                }
                try? FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: local.path)
                quickLookURLs = [local]
                quickLookURL = local
                Log.shared.info("browse", "Previewed remote file", ["file": .sensitive(path)])
            } catch { app.report(error, "Preview failed") }
        }
    }

    private func applyPermissions(_ mode: UnixMode, to items: [DirectoryEntry]) {
        guard let c = ws.connection else { return }
        let paths = items.map(\.path)
        Task {
            do {
                try await c.run { b, _ in for p in paths { try b.setPermissions(p, mode: mode.bits) } }
                pane.flash("Permissions set to \(mode.octal) (\(mode.symbolic)) on \(paths.count == 1 ? RemotePath.name(paths[0]) : "\(paths.count) items").",
                           seconds: 4, warning: false)
            } catch { app.report(error, "Could not change permissions") }
            pane.reload()
        }
    }

    private func delete(_ items: [DirectoryEntry]) {
        guard !items.isEmpty else { return }
        if isRemote {
            guard ws.capabilities.contains(.remove), let c = ws.connection, let p = ws.profile else { return }
            let folders = items.filter(\.isDirectory).count
            let a = NSAlert()
            a.alertStyle = .critical
            a.messageText = "Permanently delete \(items.count == 1 ? "“\(items[0].name)”" : "\(items.count) items") on \(p.displayName)?"
            a.informativeText = "Host: \(p.displayName) (\(c.target.endpoint))\n" + items.prefix(8).map { "• " + $0.path }.joined(separator: "\n")
                + (items.count > 8 ? "\n…and \(items.count - 8) more" : "")
                + (folders > 0 ? "\n\nFolders are deleted with everything inside them." : "")
                + "\n\nThe server has no Bin. Keep the box below ticked to copy everything to this Mac's Bin first."
            a.addButton(withTitle: "Delete")
            a.addButton(withTitle: "Cancel")
            a.buttons.first?.hasDestructiveAction = true
            let backup = NSButton(checkboxWithTitle: "Download a copy to the Bin first", target: nil, action: nil)
            backup.state = UserDefaults.standard.bool(forKey: Pref.remoteDeleteToBin) ? .on : .off
            a.accessoryView = backup
            // Always confirmed on the host, whatever the preference: there is no Trash there.
            guard a.runModal() == .alertFirstButtonReturn else { return }
            let keepCopy = backup.state == .on
            Task { await deleteRemote(items, connection: c, profile: p, keepCopy: keepCopy) }
        } else {
            if confirmDelete {
                let a = NSAlert()
                a.messageText = "Move \(items.count == 1 ? "“\(items[0].name)”" : "\(items.count) items") to the Trash?"
                a.addButton(withTitle: "Move to Trash")
                a.addButton(withTitle: "Cancel")
                guard a.runModal() == .alertFirstButtonReturn else { return }
            }
            // Moving many items, or items on a slow disk, must not stall the window.
            let paths = items.map { ($0.path, $0.name) }
            Task {
                let failures: [(String, Error)] = await Task.detached(priority: .userInitiated) {
                    var bad: [(String, Error)] = []
                    for (path, name) in paths {
                        do { try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil) } catch { bad.append((name, error)) }
                    }
                    return bad
                }.value
                for (name, error) in failures { app.report(error, "Could not move \(name) to the Trash") }
                pane.reload()
            }
        }
    }

    private func copyProviders() -> [NSItemProvider] {
        let sel = pane.selectedEntries
        if isRemote {
            guard let first = sel.first else { return [] }
            return [remoteProvider(for: first)]
        }
        return sel.compactMap { NSItemProvider(contentsOf: URL(fileURLWithPath: $0.path)) }
    }

    @ViewBuilder
    private func contextMenu(_ ids: Set<String>) -> some View {
        let items = pane.displayed.filter { ids.contains($0.id) }
        if items.isEmpty {
            Button { nameSheet = NameSheet(mode: .newFolder, text: "untitled folder") } label: { Label("New Folder…", systemImage: "folder.badge.plus") }
                .disabled(isRemote && !ws.capabilities.contains(.mkdir))
            Button { pane.reload() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
            if ws.profile != nil {
                Button { app.toggleFavorite(in: ws, side: pane.side) } label: {
                    Label(isFavorite ? "Remove Folder from Favourites" : "Add Folder to Favourites", systemImage: isFavorite ? "star.slash" : "star")
                }
            }
            if isRemote { Button { pasteFromPasteboard() } label: { Label("Paste from Mac (Upload)", systemImage: "doc.on.clipboard") } }
        } else {
            if items.count == 1, let e = items.first, e.isDirectory || e.targetIsDirectory {
                Button { pane.go(e.path) } label: { Label("Open", systemImage: "folder") }
                if ws.profile != nil {
                    let fav = ws.profile?.isFavorite(e.path, on: favSide) ?? false
                    Button {
                        if let id = ws.profile?.id {
                            app.updateFavorites(of: id) { $0.toggleFavorite(e.path, on: favSide) }
                        }
                    } label: { Label(fav ? "Remove from Favourites" : "Add to Favourites", systemImage: fav ? "star.slash" : "star") }
                }
            }
            if isRemote {
                Button { app.download(ws, entries: items) } label: {
                    Label("Download to Mac  →  \((ws.local.path as NSString).lastPathComponent)", systemImage: "arrow.down.circle")
                }
                .disabled(!ws.state.isConnected)
                if items.count == 1, let e = items.first, !e.isDirectory {
                    Button { preview(e) } label: { Label("Preview (read-only copy)", systemImage: "eye") }
                    if !e.targetIsDirectory {
                        Button { RemoteEditor.shared.edit(e, in: ws, app: app) } label: { Label("Edit (uploads on save)", systemImage: "square.and.pencil") }
                            .disabled(!ws.state.isConnected || !ws.capabilities.contains(.write))
                        Menu {
                            ForEach(RemoteEditor.editors(for: e.name), id: \.self) { appURL in
                                Button { RemoteEditor.shared.edit(e, in: ws, app: app, with: appURL) } label: {
                                    Label { Text(FileManager.default.displayName(atPath: appURL.path).replacingOccurrences(of: ".app", with: "")) } icon: {
                                        Image(nsImage: NSWorkspace.shared.icon(forFile: appURL.path))
                                    }
                                }
                            }
                        } label: { Label("Edit With", systemImage: "app.badge") }
                            .disabled(!ws.state.isConnected || !ws.capabilities.contains(.write))
                    }
                }
            } else {
                Button { app.upload(ws, paths: items.map(\.path)) } label: {
                    Label("Upload to Host  →  \(RemotePath.name(ws.remote.path))", systemImage: "arrow.up.circle")
                }
                .disabled(!ws.state.isConnected)
                Button { quickLook() } label: { Label("Quick Look", systemImage: "eye") }
                Button { NSWorkspace.shared.activateFileViewerSelecting(items.map { URL(fileURLWithPath: $0.path) }) } label: {
                    Label("Reveal in Finder", systemImage: "magnifyingglass")
                }
            }
            Divider()
            if items.count == 1, let e = items.first {
                Button { nameSheet = NameSheet(mode: .rename(e), text: e.name) } label: { Label("Rename…", systemImage: "pencil") }
                    .disabled(isRemote && !ws.capabilities.contains(.rename))
            }
            if isRemote {
                Button { permissionsFor = PermissionsTarget(entries: items) } label: { Label("Permissions…", systemImage: "lock.shield") }
                    .disabled(!ws.state.isConnected || !ws.capabilities.contains(.chmod))
            }
            Button(role: .destructive) { delete(items) } label: {
                Label(isRemote ? "Delete…  (⌃⌫)" : "Move to Trash  (⌃⌫)", systemImage: "trash")
            }
            .disabled(isRemote && !ws.capabilities.contains(.remove))
            Divider()
            Button { copyToPasteboard(items.map(\.path).joined(separator: "\n")) } label: {
                Label("Copy Path\(items.count > 1 ? "s" : "")", systemImage: "doc.on.doc")
            }
            Button { copyToPasteboard(details(items)) } label: { Label("Copy File Details (as Text)", systemImage: "list.bullet.rectangle") }
        }
    }

    /// Deletes on the host, first copying everything to the macOS Bin when asked. Nothing is
    /// deleted unless the copy is complete; a copy over the size limit asks before going without.
    private func deleteRemote(_ items: [DirectoryEntry], connection c: RemoteConnection, profile p: HostProfile, keepCopy: Bool) async {
        var binURL: NSURL?
        if keepCopy {
            let limit = Int64(max(1, UserDefaults.standard.integer(forKey: Pref.remoteDeleteBackupMB))) * 1_000_000
            app.show(.info, "Copying to the Bin before deleting…", "\(items.count) item\(items.count == 1 ? "" : "s") from \(p.displayName)", seconds: 60)
            var staging: URL?
            do {
                let dir = try RemoteBackup.makeStagingFolder(host: p.displayName)
                staging = dir
                let summary = try await c.run { b, tok -> RemoteBackup.Summary in
                    var s = RemoteBackup.Summary()
                    for e in items { try RemoteBackup.copy(e, backend: b, cancel: tok, into: dir, maxBytes: limit, summary: &s) }
                    return s
                }
                try FileManager.default.trashItem(at: dir, resultingItemURL: &binURL)
                staging = nil
                Log.shared.notice("browse", "Copied to the Bin before deleting",
                                  ["files": .plain(String(summary.files)), "bytes": .plain(String(summary.bytes)),
                                   "linksSkipped": .plain(String(summary.skippedLinks)), "host": .sensitive(p.displayName)])
            } catch {
                if let staging { try? FileManager.default.removeItem(at: staging) }
                app.banner = nil
                if case FTPError.unsupported(let why) = error.asFTPError, why.contains("larger than") {
                    let a = NSAlert()
                    a.alertStyle = .warning
                    a.messageText = "Too large to copy to the Bin"
                    a.informativeText = "\(why)\n\nDelete on \(p.displayName) without a copy? This cannot be undone."
                    a.addButton(withTitle: "Delete Without Copy")
                    a.addButton(withTitle: "Cancel")
                    a.buttons.first?.hasDestructiveAction = true
                    guard a.runModal() == .alertFirstButtonReturn else { return }
                } else {
                    app.report(error, "Nothing was deleted: the copy to the Bin failed")
                    return
                }
            }
        }
        do {
            try await c.run { b, tok in for e in items { try RemoteOps.delete(e, backend: b, cancel: tok, depth: 0) } }
            Log.shared.notice("browse", "Deleted on host", ["count": .plain(String(items.count)), "host": .sensitive(p.displayName),
                                                            "copyInBin": .plain(String(binURL != nil))])
            if binURL != nil {
                app.show(.success, "Deleted on \(p.displayName)", "A copy is in the Bin, in “\((binURL as URL?)?.lastPathComponent ?? "Deleted from \(p.displayName)")”.")
            } else {
                app.banner = nil
            }
        } catch { app.report(error, "Delete failed") }
        pane.reload()
    }

    private func pasteFromPasteboard() {
        let urls = (NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !urls.isEmpty { app.upload(ws, paths: urls.map(\.path)) }
    }

    /// Easy FTP 1's "Copy file details (as text)": a tab-separated table for pasting anywhere.
    private func details(_ items: [DirectoryEntry]) -> String {
        (["Name\tSize\tModified\tKind\tPermissions"] + items.map {
            "\($0.name)\t\($0.size.map(String.init) ?? "")\t\($0.modified.map { ISO8601DateFormatter().string(from: $0) } ?? "")\t\($0.kindDescription)\t\($0.permissions ?? "")"
        }).joined(separator: "\n")
    }

    // MARK: name sheet (new folder / rename)

    private func nameSheetView(_ sheet: NameSheet) -> some View {
        NameEntrySheet(title: { if case .rename(let e) = sheet.mode { return "Rename “\(e.name)”" } else { return "New Folder" } }(),
                       actionTitle: { if case .rename = sheet.mode { return "Rename" } else { return "Create" } }(),
                       location: isRemote ? "\(ws.profile?.displayName ?? "Host"): \(pane.path)" : pane.path,
                       text: sheet.text) { name in
            nameSheet = nil
            guard let name else { return }
            commitName(sheet.mode, name)
        }
    }

    private func commitName(_ mode: NameSheet.Mode, _ name: String) {
        guard RemotePath.isSafeName(name) else { app.show(.warning, "That name is not allowed", "Names cannot contain / or line breaks, or be . or .."); return }
        if isRemote {
            guard let c = ws.connection else { return }
            let dir = pane.path
            Task {
                do {
                    switch mode {
                    case .newFolder:
                        let p = RemotePath.join(dir, RemotePath.serverName(name))
                        try await c.run { b, _ in try b.mkdir(p) }
                    case .rename(let e):
                        let to = RemotePath.join(dir, RemotePath.serverName(name))
                        try await c.run { b, _ in
                            if try b.exists(to) != nil { throw FTPError.alreadyExists("\(name) already exists here.") }
                            try b.rename(e.path, to)
                        }
                    }
                } catch { app.report(error, "Could not \(caseName(mode))") }
                pane.reload()
            }
        } else {
            do {
                switch mode {
                case .newFolder:
                    try FileManager.default.createDirectory(atPath: (pane.path as NSString).appendingPathComponent(name), withIntermediateDirectories: false)
                case .rename(let e):
                    let to = (pane.path as NSString).appendingPathComponent(name)
                    guard !FileManager.default.fileExists(atPath: to) else { throw FTPError.alreadyExists("\(name) already exists here.") }
                    try FileManager.default.moveItem(atPath: e.path, toPath: to)
                }
            } catch { app.report(error, "Could not \(caseName(mode))") }
            pane.reload()
        }
    }

    private func caseName(_ m: NameSheet.Mode) -> String { if case .rename = m { return "rename" }; return "create the folder" }

    // MARK: status line

    @ViewBuilder
    private var statusLine: some View {
        if let n = pane.notice {
            // Messages live in the pane's status bar, never over the files.
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: pane.noticeIsWarning ? "exclamationmark.triangle.fill" : "arrow.triangle.2.circlepath")
                    .foregroundStyle(pane.noticeIsWarning ? Color.orange : Color.teal)
                Text(n)
                    .foregroundStyle(Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button { pane.notice = nil } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                    .buttonStyle(.plain).foregroundStyle(Color.primary).help("Dismiss")
            }
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 10).padding(.vertical, 5)
            .frame(minHeight: 22)
            .background((pane.noticeIsWarning ? Color.orange : Color.teal).opacity(0.16))
            .transition(.opacity)
            .accessibilityElement(children: .combine)
        } else {
            summaryLine
        }
    }

    private var summaryLine: some View {
        HStack(spacing: 6) {
            if pane.loading { ProgressView().controlSize(.mini) }
            Text(pane.summary).lineLimit(1)
            Spacer()
            if isRemote, let caps = ws.connection?.capabilities, !caps.contains(.resume) {
                Text("no resume").help("This connection cannot resume interrupted transfers.").foregroundStyle(.tertiary)
            }
        }
        .font(.system(size: 10.5))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .frame(height: 22)
    }
}

// MARK: - Icons, columns and gallery views

extension PaneView {
    fileprivate var iconSize: CGFloat { 48 * fontScale }

    /// Finder's icon view: a grid of large icons (real thumbnails on the Mac side).
    var iconGrid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104 * fontScale, maximum: 140 * fontScale), spacing: 6, alignment: .top)],
                      alignment: .leading, spacing: 8) {
                ForEach(pane.displayed) { e in
                    VStack(spacing: 4) {
                        EntryIcon(entry: e, isRemote: isRemote, size: iconSize)
                            .frame(width: iconSize + 12, height: iconSize + 8)
                            .background(RoundedRectangle(cornerRadius: 6).fill(pane.selection.contains(e.id) ? Color.primary.opacity(0.10) : .clear))
                        // Like Finder: long names wrap after - _ . rather than mid-word.
                        Text(e.name.replacingOccurrences(of: "-", with: "-\u{200B}").replacingOccurrences(of: "_", with: "_\u{200B}"))
                            .font(.system(size: 11 * fontScale))
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(pane.selection.contains(e.id) ? Color.white : (e.isHidden ? .secondary : .primary))
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 4).fill(pane.selection.contains(e.id) ? tint : .clear))
                            .frame(maxWidth: 100 * fontScale)
                    }
                    .frame(maxWidth: .infinity, alignment: .top)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .modifier(ItemBehaviour(pane: pane, entry: e, open: { open([e.id]) },
                                            provider: { itemProvider(e) }, menuIDs: { menuIDs(e) },
                                            menu: { contextMenu($0) }, folderDrop: folderDropHandlers(e)))
                }
            }
            .padding(12)
        }
        .paneSurface(dazzled, normal: Color(nsColor: .textBackgroundColor))
        .contentShape(Rectangle())
        .onTapGesture { pane.selection = [] }
        .contextMenu { contextMenu([]) }
        .modifier(GridKeys(pane: pane, focused: $gridFocused, step: 1, rowStep: max(1, Int((width - 24) / (110 * fontScale))),
                           open: { open(pane.selection) }, quickLook: quickLook, delete: { delete(pane.selectedEntries) }))
    }

    /// Finder's column view: the folders above the current one, each in its own column, the
    /// current folder last, then a preview of the selected file.
    var columnBrowser: some View {
        let chain = ancestorChain
        return ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(Array(chain.enumerated()), id: \.element) { i, dir in
                        let next = i + 1 < chain.count ? chain[i + 1] : nil
                        column(dir: dir, highlighted: next, isCurrent: next == nil)
                            .frame(width: 210 * fontScale)
                        Divider()
                    }
                    if let e = singleSelectedFile {
                        EntryPreview(entry: e, isRemote: isRemote, compact: true)
                            .frame(width: 260 * fontScale)
                            .id("preview")
                    }
                    Color.clear.frame(width: 1).id("end")
                }
            }
            .paneSurface(dazzled, normal: Color(nsColor: .textBackgroundColor))
            .onAppear { proxy.scrollTo("end", anchor: .trailing) }
            .onChange(of: pane.path) { _, _ in withAnimation { proxy.scrollTo("end", anchor: .trailing) } }
            .onChange(of: pane.selection) { _, _ in withAnimation { proxy.scrollTo("end", anchor: .trailing) } }
        }
        .modifier(GridKeys(pane: pane, focused: $gridFocused, step: 1, rowStep: 1, vertical: true,
                           open: { open(pane.selection) }, quickLook: quickLook, delete: { delete(pane.selectedEntries) },
                           left: { pane.goUp() }))
    }

    /// Finder's gallery view: a large preview of the selection above a strip of every item.
    var gallery: some View {
        VStack(spacing: 0) {
            Group {
                if let e = pane.selectedEntries.first ?? pane.displayed.first {
                    EntryPreview(entry: e, isRemote: isRemote, compact: false)
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 6) {
                        ForEach(pane.displayed) { e in
                            VStack(spacing: 3) {
                                EntryIcon(entry: e, isRemote: isRemote, size: 44 * fontScale)
                                    .frame(width: 60 * fontScale, height: 52 * fontScale)
                                Text(e.name).font(.system(size: 10 * fontScale)).lineLimit(1).truncationMode(.middle)
                                    .frame(width: 70 * fontScale)
                            }
                            .padding(4)
                            .background(RoundedRectangle(cornerRadius: 6).fill(pane.selection.contains(e.id) ? tint.opacity(0.25) : .clear))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(pane.selection.contains(e.id) ? tint : .clear, lineWidth: 2))
                            .contentShape(Rectangle())
                            .id(e.id)
                            .modifier(ItemBehaviour(pane: pane, entry: e, open: { open([e.id]) },
                                                    provider: { itemProvider(e) }, menuIDs: { menuIDs(e) },
                                                    menu: { contextMenu($0) }, folderDrop: folderDropHandlers(e)))
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 8)
                }
                .frame(height: 96 * fontScale)
                .onChange(of: pane.selection) { _, sel in if let id = sel.first { withAnimation { proxy.scrollTo(id, anchor: .center) } } }
            }
        }
        .paneSurface(dazzled, normal: Color(nsColor: .textBackgroundColor))
        .modifier(GridKeys(pane: pane, focused: $gridFocused, step: 1, rowStep: 1,
                           open: { open(pane.selection) }, quickLook: quickLook, delete: { delete(pane.selectedEntries) }))
    }

    // MARK: helpers

    private var singleSelectedFile: DirectoryEntry? {
        let sel = pane.selectedEntries
        guard sel.count == 1, let e = sel.first, !(e.isDirectory || e.targetIsDirectory) else { return nil }
        return e
    }

    /// The current folder and up to four above it, root first.
    private var ancestorChain: [String] {
        var chain = [pane.path]
        var p = pane.path
        while chain.count < 5 {
            let parent = pane.parentPath(of: p)
            if parent == p { break }
            chain.insert(parent, at: 0)
            p = parent
        }
        return chain
    }

    @ViewBuilder
    private func column(dir: String, highlighted: String?, isCurrent: Bool) -> some View {
        let items: [DirectoryEntry]? = isCurrent ? pane.displayed : pane.columnLists[dir]
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let items {
                    ForEach(items) { e in
                        let on = isCurrent ? pane.selection.contains(e.id) : e.path == highlighted
                        HStack(spacing: 6) {
                            EntryIcon(entry: e, isRemote: isRemote, size: 16 * fontScale).frame(width: 18 * fontScale)
                            Text(e.name).lineLimit(1).truncationMode(.middle)
                                .foregroundStyle(on && isCurrent ? Color.white : (e.isHidden ? .secondary : .primary))
                            Spacer(minLength: 2)
                            if e.isDirectory || e.targetIsDirectory {
                                Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(on && isCurrent ? Color.white : .secondary)
                            }
                        }
                        .font(.system(size: 12 * fontScale))
                        .padding(.horizontal, 8)
                        .padding(.vertical, (RowDensity(rawValue: density) ?? .regular).padding + 2)
                        .background(RoundedRectangle(cornerRadius: 5)
                            .fill(on ? (isCurrent ? tint : Color.primary.opacity(0.12)) : .clear))
                        .padding(.horizontal, 4)
                        .contentShape(Rectangle())
                        .modifier(ItemBehaviour(pane: pane, entry: e,
                                                open: { open([e.id]) },
                                                provider: { itemProvider(e) }, menuIDs: { menuIDs(e) },
                                                menu: { contextMenu($0) }, folderDrop: folderDropHandlers(e),
                                                click: isCurrent ? nil : { columnClick(e, in: dir) }))
                    }
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.top, 20)
                }
            }
            .padding(.vertical, 4)
        }
        .task(id: dir) {
            guard !isCurrent, pane.columnLists[dir] == nil, let lister = pane.lister else { return }
            pane.cacheColumn(dir, (try? await lister(dir)) ?? [])
        }
    }

    /// A click in a column above the current folder: a folder opens, a file opens its folder and is selected.
    private func columnClick(_ e: DirectoryEntry, in dir: String) {
        if e.isDirectory || e.targetIsDirectory {
            pane.go(e.path)
        } else {
            pane.go(dir)
            pane.selection = [e.id]
        }
    }

    private func menuIDs(_ e: DirectoryEntry) -> Set<String> {
        pane.selection.contains(e.id) ? pane.selection : [e.id]
    }

    private func itemProvider(_ e: DirectoryEntry) -> NSItemProvider {
        isRemote ? remoteProvider(for: e) : (NSItemProvider(contentsOf: URL(fileURLWithPath: e.path)) ?? NSItemProvider())
    }

    private func folderDropHandlers(_ e: DirectoryEntry) -> FolderDrop? {
        guard e.isDirectory || e.targetIsDirectory else { return nil }
        if isRemote {
            return FolderDrop(onURLs: { urls in app.upload(ws, paths: urls.map(\.path), to: e.path) }, onRemote: nil)
        }
        return FolderDrop(onURLs: nil, onRemote: { payloads in receiveRemote(payloads, into: e.path) })
    }
}

struct FolderDrop {
    let onURLs: (([URL]) -> Void)?
    let onRemote: (([RemoteItemsPayload]) -> Void)?
}

/// Click, double-click, drag, drop and context menu for one item in the icon, column and gallery views.
struct ItemBehaviour<Menu: View>: ViewModifier {
    let pane: PaneModel
    let entry: DirectoryEntry
    let open: () -> Void
    let provider: () -> NSItemProvider
    let menuIDs: () -> Set<String>
    @ViewBuilder let menu: (Set<String>) -> Menu
    let folderDrop: FolderDrop?
    var click: (() -> Void)? = nil
    @State private var targeted = false

    func body(content: Content) -> some View {
        let base = content
            .onTapGesture {
                if NSApp.currentEvent?.clickCount == 2 { open() } else if let click { click() } else { pane.click(entry) }
            }
            .onDrag(provider)
            .contextMenu { menu(menuIDs()) }
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: targeted ? 2 : 0).allowsHitTesting(false))
        if let d = folderDrop, let f = d.onURLs {
            base.dropDestination(for: URL.self) { urls, _ in
                let files = urls.filter(\.isFileURL); guard !files.isEmpty else { return false }
                f(files); return true
            } isTargeted: { targeted = $0 }
        } else if let d = folderDrop, let f = d.onRemote {
            base.dropDestination(for: RemoteItemsPayload.self) { p, _ in f(p); return !p.isEmpty } isTargeted: { targeted = $0 }
        } else {
            base
        }
    }
}

/// Keyboard handling for the non-table views: arrows move, Return opens, Space previews.
struct GridKeys: ViewModifier {
    let pane: PaneModel
    var focused: FocusState<Bool>.Binding
    let step: Int
    let rowStep: Int
    var vertical = false
    let open: () -> Void
    let quickLook: () -> Void
    let delete: () -> Void
    var left: (() -> Void)? = nil

    func body(content: Content) -> some View {
        content
            .focusable()
            .focusEffectDisabled()
            .focused(focused)
            .onKeyPress(.leftArrow) { if let left { left() } else { pane.moveSelection(-step) }; return .handled }
            .onKeyPress(.rightArrow) {
                if vertical, let e = pane.selectedEntries.first, e.isDirectory || e.targetIsDirectory { open() } else if !vertical { pane.moveSelection(step) }
                return .handled
            }
            .onKeyPress(.upArrow) { pane.moveSelection(vertical ? -1 : -rowStep); return .handled }
            .onKeyPress(.downArrow) { pane.moveSelection(vertical ? 1 : rowStep); return .handled }
            .onKeyPress(.return) { open(); return .handled }
            .onKeyPress(.space) { quickLook(); return .handled }
            .onDeleteCommand(perform: delete)
    }
}

/// An item's icon: a Quick Look thumbnail or Finder icon for Mac files, a symbol for host files.
struct EntryIcon: View {
    let entry: DirectoryEntry
    let isRemote: Bool
    let size: CGFloat
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: Icons.symbol(for: entry))
                    .resizable().aspectRatio(contentMode: .fit)
                    .fontWeight(.light)
                    .foregroundStyle(Icons.tint(for: entry))
                    .padding(size > 30 ? size * 0.1 : 0)
            }
        }
        .frame(width: size, height: size)
        .task(id: "\(entry.path)#\(Int(size))") {
            guard !isRemote else { return }
            image = Thumbnails.shared.icon(for: entry.path, size: size)
            if let thumb = await Thumbnails.shared.thumbnail(for: entry.path, size: size) { image = thumb }
        }
    }
}

/// Finder icons and Quick Look thumbnails for Mac files, cached.
@MainActor
final class Thumbnails {
    static let shared = Thumbnails()
    private let cache = NSCache<NSString, NSImage>()

    private static let previewable: Set<String> = ["jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "tif", "tiff", "bmp",
                                                   "pdf", "mov", "mp4", "m4v", "svg", "psd", "raw", "dng", "cr2", "nef", "key", "pages", "numbers"]

    /// The Finder icon, at once.
    func icon(for path: String, size: CGFloat) -> NSImage {
        let key = "icon:\(path)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let icon = NSWorkspace.shared.icon(forFile: path)
        cache.setObject(icon, forKey: key)
        return icon
    }

    /// A content thumbnail for pictures, films and documents that have one; nil for everything
    /// else, which keeps its Finder icon as Finder does.
    func thumbnail(for path: String, size: CGFloat) async -> NSImage? {
        guard size >= 32, Self.previewable.contains((path as NSString).pathExtension.lowercased()) else { return nil }
        let key = "thumb:\(path)#\(Int(size))" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let req = QLThumbnailGenerator.Request(fileAt: URL(fileURLWithPath: path), size: CGSize(width: size, height: size),
                                               scale: scale, representationTypes: .thumbnail)
        guard let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req) else { return nil }
        cache.setObject(rep.nsImage, forKey: key)
        return rep.nsImage
    }
}

/// A large preview of one item with its details: the gallery's main area and the column view's last column.
struct EntryPreview: View {
    let entry: DirectoryEntry
    let isRemote: Bool
    let compact: Bool

    var body: some View {
        GeometryReader { g in
            VStack(spacing: compact ? 10 : 14) {
                Spacer(minLength: 8)
                EntryIcon(entry: entry, isRemote: isRemote,
                          size: max(48, min(compact ? 160 : 320, min(g.size.width - 40, g.size.height - (compact ? 170 : 150)))))
                    .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
                Text(entry.name)
                    .font(.system(size: compact ? 13 : 15, weight: .semibold))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .padding(.horizontal, 16)
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                    row("Kind", entry.kindDescription)
                    if !entry.isDirectory { row("Size", ByteFormat.string(entry.size)) }
                    if let m = entry.modified { row("Modified", dateFormatter.string(from: m)) }
                    if let p = entry.permissions { row("Permissions", p, mono: true) }
                }
                .font(.system(size: 11))
                .padding(.horizontal, 16)
                Spacer(minLength: 8)
            }
            .frame(width: g.size.width, height: g.size.height)
        }
    }

    private func row(_ k: String, _ v: String, mono: Bool = false) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(v).font(mono ? .system(size: 11, design: .monospaced) : nil).lineLimit(1).truncationMode(.middle)
        }
    }
}

/// Whole-pane drop target: Finder files onto the host pane upload; host items onto the Mac pane download.
struct PaneDropModifier: ViewModifier {
    let isRemote: Bool
    @Binding var targeted: Bool
    let onURLs: ([URL]) -> Void
    let onRemote: ([RemoteItemsPayload]) -> Void

    func body(content: Content) -> some View {
        if isRemote {
            content.dropDestination(for: URL.self) { urls, _ in
                let files = urls.filter(\.isFileURL)
                guard !files.isEmpty else { return false }
                onURLs(files); return true
            } isTargeted: { targeted = $0 }
        } else {
            content.dropDestination(for: RemoteItemsPayload.self) { p, _ in
                onRemote(p); return !p.isEmpty
            } isTargeted: { targeted = $0 }
        }
    }
}

struct ErrorPlaceholder: View {
    let error: FTPError
    let retry: () -> Void
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle").font(.title2).foregroundStyle(.orange)
            Text(error.title).font(.headline)
            Text(error.detail).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 320)
            if let s = error.suggestion { Text(s).font(.caption2).foregroundStyle(.tertiary).multilineTextAlignment(.center).frame(maxWidth: 320) }
            Button("Try Again", action: retry)
        }
        .padding()
    }
}

struct NameEntrySheet: View {
    let title: String
    let actionTitle: String
    let location: String
    @State var text: String
    let done: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            Text(location).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
            TextField("Name", text: $text, prompt: Text(""))
                .housePlaceholder("Name", show: text.isEmpty, inset: 8).textFieldStyle(.house).frame(width: 340).onSubmit { done(text) }
            HStack {
                Spacer()
                Button("Cancel") { done(nil) }.keyboardShortcut(.cancelAction)
                Button(actionTitle) { done(text) }.keyboardShortcut(.defaultAction).buttonStyle(.housePrimary).disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
    }
}

/// Remote operations that are not transfers.
enum RemoteOps {
    /// Deletes a file, or a folder and everything in it, depth-limited and never following links.
    static func delete(_ e: DirectoryEntry, backend b: RemoteBackend, cancel: CancelToken, depth: Int) throws {
        try cancel.check()
        guard depth < 64 else { throw FTPError.unsupported("The folder is nested too deeply to delete safely.") }
        guard e.path != "/" && !e.path.isEmpty else { throw FTPError.invalidPath("Refusing to delete /.") }
        if e.kind == .directory {
            for child in try b.list(e.path, cancel: cancel) { try delete(child, backend: b, cancel: cancel, depth: depth + 1) }
            try b.remove(e.path, isDirectory: true)
        } else {
            try b.remove(e.path, isDirectory: false)
        }
    }
}

func copyToPasteboard(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}

extension Notification.Name {
    static let focusPath = Notification.Name("easyftp.focusPath")
    /// Delete the focused pane's selection (⌃⌫); object is the workspace id.
    static let deleteSelection = Notification.Name("easyftp.deleteSelection")
    /// A pane action that needs the pane's own sheets (newFolder, rename); object is the workspace id.
    static let paneCommand = Notification.Name("easyftp.paneCommand")
}

/// The Folder Sync switch in the host pane header: a labelled chip, filled when on.
struct FolderSyncToggle: View {
    let ws: Workspace
    let tint: Color

    var body: some View {
        Button { ws.setFolderSync(!ws.folderSync) } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.triangle.2.circlepath")
                Text("Folder Sync")
            }
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(ws.folderSync ? Color.white : Color.primary)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(RoundedRectangle(cornerRadius: 6).fill(ws.folderSync ? tint : Color.primary.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(ws.folderSync ? Color.clear : Color.primary.opacity(0.25), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel("Folder Sync")
        .accessibilityValue(ws.folderSync ? "On" : "Off")
    }

    private var help: String {
        guard ws.folderSync, let l = ws.syncBaseLocal, let r = ws.syncBaseRemote else {
            return "Folder Sync (this tab): open a folder on one side and the other side opens the same folder, below the two folders open now."
        }
        return "Folder Sync is on for this tab.\nBase on this Mac: \(l)\nBase on the host: \(r)\nClick to turn it off."
    }
}
