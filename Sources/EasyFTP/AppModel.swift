import AppKit
import EasyFTPCore
import SwiftUI

struct HostKeyPrompt: Identifiable {
    let id = UUID()
    let key: HostKeyInfo
    let verdict: TrustStore.Verdict
    let label: String
    let reply: (Bool) -> Void
}

struct SecretPrompt: Identifiable {
    enum Kind { case password(user: String, endpoint: String), passphrase(keyPath: String) }
    let id = UUID()
    let kind: Kind
    let label: String
    let retry: Bool
    let reply: (SecretAnswer?) -> Void
}

struct ConflictPrompt: Identifiable {
    let id = UUID()
    let info: ConflictInfo
    let reply: (ConflictDecision, Bool) -> Void
}

struct Banner: Identifiable, Equatable {
    enum Style { case info, warning, error, success }
    let id = UUID()
    let style: Style
    let title: String
    let detail: String?
    var showLogs = false
    static func == (a: Banner, b: Banner) -> Bool { a.id == b.id }
}

/// Bridges the core's async questions to SwiftUI sheets, one at a time per kind.
final class UIPrompter: ConnectionPrompter, ConflictResolver, @unchecked Sendable {
    weak var app: AppModel?

    func approveLogin(label: String, endpoint: String) async -> Bool {
        await TouchIDGate.shared.approveLogin(label: label, endpoint: endpoint)
    }

    func approveHostKey(_ key: HostKeyInfo, verdict: TrustStore.Verdict, label: String) async -> Bool {
        await withCheckedContinuation { cont in
            Task { @MainActor in
                guard let app = self.app else { cont.resume(returning: false); return }
                app.enqueue(hostKey: HostKeyPrompt(key: key, verdict: verdict, label: label) { cont.resume(returning: $0) })
            }
        }
    }

    func askPassword(label: String, user: String, endpoint: String, retry: Bool) async -> SecretAnswer? {
        await withCheckedContinuation { cont in
            Task { @MainActor in
                guard let app = self.app else { cont.resume(returning: nil); return }
                app.enqueue(secret: SecretPrompt(kind: .password(user: user, endpoint: endpoint), label: label, retry: retry) { cont.resume(returning: $0) })
            }
        }
    }

    func askPassphrase(keyPath: String, retry: Bool) async -> SecretAnswer? {
        await withCheckedContinuation { cont in
            Task { @MainActor in
                guard let app = self.app else { cont.resume(returning: nil); return }
                app.enqueue(secret: SecretPrompt(kind: .passphrase(keyPath: keyPath), label: (keyPath as NSString).lastPathComponent, retry: retry) { cont.resume(returning: $0) })
            }
        }
    }

    func showAWSSignIn(_ request: AWSSignInRequest) async {
        await MainActor.run {
            guard let app = self.app else { return }
            app.awsSignIns.append(request)
            NSWorkspace.shared.open(request.url)
        }
    }

    func endAWSSignIn(_ id: UUID) async {
        await MainActor.run { self.app?.awsSignIns.removeAll { $0.id == id } }
    }

    func resolve(_ c: ConflictInfo) async -> (ConflictDecision, applyToBatch: Bool) {
        await withCheckedContinuation { cont in
            Task { @MainActor in
                guard let app = self.app else { cont.resume(returning: (.skip, false)); return }
                app.enqueue(conflict: ConflictPrompt(info: c) { d, all in cont.resume(returning: (d, all)) })
            }
        }
    }
}

@MainActor
@Observable
final class AppModel {
    let profiles = ProfileStore()
    var profileList: [HostProfile] = []
    var workspaces: [Workspace] = []
    var selectedID: UUID?
    var closedTabs: [Workspace.Saved] = []
    var jobs: [TransferJob] = []
    var batches: [UUID: TransferBatch] = [:]
    var queueOpen = UserDefaults.standard.bool(forKey: Pref.queueOpen) { didSet { UserDefaults.standard.set(queueOpen, forKey: Pref.queueOpen) } }

    var hostKeyPrompts: [HostKeyPrompt] = []
    var secretPrompts: [SecretPrompt] = []
    var conflictPrompts: [ConflictPrompt] = []
    /// AWS IAM Identity Center sign-ins waiting for approval in the browser.
    var awsSignIns: [AWSSignInRequest] = []
    var banner: Banner?
    var editingProfile: HostProfile?
    var editingIsNew = false
    var renamingTab: UUID?
    var showingPermissions = false
    var updateStatus: Updater.Status?
    @ObservationIgnored private var updateTimer: Timer?
    @ObservationIgnored nonisolated(unsafe) static weak var current: AppModel?
    var updateBusy = false
    var updateProgress: Double = 0
    var previousSessionCrashed = false

    /// Bumped when a batch this session watched finishes cleanly; the Be Dazzled theme
    /// celebrates it with a sparkle burst.
    var celebrations = 0
    var queueCounts = TransferQueue.QueueCounts()
    /// Unfinished transfers per host profile.
    var activeByProfile: [UUID: Int] = [:]

    @ObservationIgnored let prompter = UIPrompter()
    @ObservationIgnored private var bannerTask: Task<Void, Never>?

    init() {
        profileList = profiles.all
        AppModel.current = self
        prompter.app = self
        let p = prompter
        // Off the main thread: first use of the queue reads its saved record from disk.
        Task.detached(priority: .userInitiated) {
            await TransferQueue.shared.configure(prompter: p, resolver: p) { snap in
                Task { @MainActor in AppModel.current?.apply(snap) }
            }
            await TransferQueue.shared.setLimits(perHost: UserDefaults.standard.integer(forKey: Pref.perHost),
                                                 global: UserDefaults.standard.integer(forKey: Pref.globalLimit))
            await TransferQueue.shared.setTemporaryUploadNames(UserDefaults.standard.bool(forKey: Pref.temporaryUploadNames))
            await TransferQueue.shared.setVerifyChecksums(UserDefaults.standard.bool(forKey: Pref.verifyChecksums))
        }
        restoreTabs()
        if workspaces.isEmpty { newTab() }
        Task.detached(priority: .background) { @MainActor in
            RemoteEditor.shared.cleanUp()
            DragOut.cleanUp()
        }
    }

    /// The queue sends what changed (counts, newly finished files and batches) with each
    /// snapshot, so nothing here walks the whole job list.
    private func apply(_ snap: TransferQueue.Snapshot) {
        refreshPanesAfter(snap.landed)
        celebrations += snap.finishedBatches.values.filter { $0 }.count
        jobs = snap.jobs
        batches = snap.batches
        if queueCounts != snap.counts { queueCounts = snap.counts }
        if activeByProfile != snap.activeByProfile { activeByProfile = snap.activeByProfile }
    }

    /// Reloads a pane whose folder just received a file, so finished transfers show up
    /// without pressing Refresh.
    private func refreshPanesAfter(_ landed: [TransferJob]) {
        guard !landed.isEmpty else { return }
        for ws in workspaces {
            guard let pid = ws.profile?.id else { continue }
            let mine = landed.filter { $0.profile.id == pid }
            if mine.contains(where: { $0.direction == .upload && RemotePath.parent($0.remotePath) == ws.remote.path }) { scheduleReload(ws.remote) }
            if mine.contains(where: { $0.direction == .download && ($0.localPath as NSString).deletingLastPathComponent == ws.local.path }) { scheduleReload(ws.local) }
        }
    }

    @ObservationIgnored private var pendingReloads: Set<ObjectIdentifier> = []
    private func scheduleReload(_ pane: PaneModel) {
        let key = ObjectIdentifier(pane)
        guard !pendingReloads.contains(key) else { return }
        pendingReloads.insert(key)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400)) // one reload for a burst of files
            pendingReloads.remove(key)
            pane.reload()
        }
    }

    var selected: Workspace? { workspaces.first { $0.id == selectedID } ?? workspaces.first }

    // MARK: prompts

    func enqueue(hostKey p: HostKeyPrompt) { hostKeyPrompts.append(p) }
    func enqueue(secret p: SecretPrompt) { secretPrompts.append(p) }
    func enqueue(conflict p: ConflictPrompt) { conflictPrompts.append(p) }

    func show(_ style: Banner.Style, _ title: String, _ detail: String? = nil, logs: Bool = false, seconds: Double = 6) {
        banner = Banner(style: style, title: title, detail: detail, showLogs: logs)
        bannerTask?.cancel()
        let id = banner?.id
        bannerTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if !Task.isCancelled, self.banner?.id == id { self.banner = nil }
        }
    }

    func report(_ e: Error, _ what: String) {
        let f = e.asFTPError
        if case .cancelled = f { return }
        Log.shared.error("ui", what, error: f)
        show(.error, "\(what): \(f.title)", [f.detail, f.suggestion].compactMap { $0 }.joined(separator: "\n"), logs: true, seconds: 10)
    }

    // MARK: profiles

    func reloadProfiles() { profileList = profiles.all }

    func save(_ p: HostProfile) {
        // The editor works on a copy made when it opened; favourites changed since then win.
        var p = p
        if let stored = profiles.profile(p.id) {
            p.favorites = stored.favorites
            p.tunnels = stored.tunnels
            p.commands = stored.commands
        }
        do {
            try profiles.upsert(p)
            reloadProfiles()
            Task { await ConnectionPool.shared.drain(p.id) }
            for ws in workspaces where ws.profile?.id == p.id && !ws.state.isConnected { ws.profile = p }
        } catch { report(error, "Could not save the profile") }
    }

    /// Changes a session's favourite folders. Unlike save(_:), this keeps open connections:
    /// nothing about how to connect has changed.
    func updateFavorites(of id: UUID, _ change: (inout HostProfile) -> Void) {
        guard var p = profiles.profile(id) else { return }
        change(&p)
        do {
            try profiles.upsert(p)
            reloadProfiles()
            for ws in workspaces where ws.profile?.id == id { ws.profile?.favorites = p.favorites }
        } catch { report(error, "Could not save the favourite folders") }
    }

    /// Adds the focused pane's folder to this session's favourites, or removes it (⌘D).
    func toggleFavorite(in ws: Workspace, side: Side) {
        guard let id = ws.profile?.id else {
            show(.info, "Favourites belong to a saved host", "Choose or connect to a saved host first; each one keeps its own favourite folders.")
            return
        }
        let path = (side == .local ? ws.local : ws.remote).path
        var added = false
        var refused = false
        updateFavorites(of: id) { p in
            let fs: FavoriteFolder.Side = side == .local ? .local : .remote
            let was = p.isFavorite(path, on: fs)
            added = p.toggleFavorite(path, on: fs)
            refused = !was && !added
        }
        if refused {
            show(.warning, "Could not add that folder", "A session keeps up to \(HostProfile.maxFavoritesPerSide) favourites per side, and only plain absolute paths.")
        } else {
            Log.shared.info("favorites", added ? "Added favourite" : "Removed favourite", ["side": .plain(side.rawValue), "path": .sensitive(path)])
        }
    }

    /// ⌃1–⌃9: open the focused pane's nth favourite in this session.
    func openFavorite(_ n: Int, in ws: Workspace) {
        let side: FavoriteFolder.Side = ws.focused == .local ? .local : .remote
        let favs = ws.profile?.favorites(on: side) ?? []
        guard n >= 1, n <= favs.count else { return }
        if side == .remote && !ws.state.isConnected { return }
        ws.focusedPane.go(favs[n - 1].path)
    }

    /// ⌥⌘C: the selected items' paths, or the folder's when nothing is selected.
    func copyPaths(in ws: Workspace) {
        let pane = ws.focusedPane
        let paths = pane.selectedEntries.map(\.path)
        copyToPasteboard(paths.isEmpty ? pane.path : paths.joined(separator: "\n"))
    }

    func goHome(in ws: Workspace) {
        if ws.focused == .local { ws.local.go(NSHomeDirectory()) }
        else if let c = ws.connection { ws.remote.go(c.homePath) }
    }

    func delete(_ p: HostProfile) {
        do {
            try profiles.remove(p.id)
            SessionSecrets.shared.forget(p.id)
            reloadProfiles()
        } catch { report(error, "Could not delete the profile") }
    }

    func noteRecent(_ p: HostProfile) { reloadProfiles() }

    var recentProfiles: [HostProfile] {
        profileList.filter { $0.lastUsed != nil }.sorted { ($0.lastUsed ?? .distantPast) > ($1.lastUsed ?? .distantPast) }.prefix(5).map { $0 }
    }

    // MARK: tabs

    @discardableResult
    /// Connects a tab to a host the person picked, asking first when the host is production.
    func connectConfirmed(_ p: HostProfile, in ws: Workspace) {
        let current = profiles.profile(p.id) ?? p
        guard confirmProduction(current) else { return }
        ws.connect(current, app: self)
    }

    /// A host labelled PROD or PRODUCTION (or coloured red) is confirmed before every connect,
    /// so a stray click never opens a session on a live server.
    func confirmProduction(_ p: HostProfile) -> Bool {
        let label = (p.environmentLabel ?? "").uppercased()
        guard label.hasPrefix("PROD") || label == "LIVE" || p.color == .red else { return true }
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "Connect to production host “\(p.displayName)”?"
        a.informativeText = "This host is marked \(label.isEmpty ? "as production" : label). Changes made here affect a live server."
        a.addButton(withTitle: "Connect")
        a.addButton(withTitle: "Cancel")
        let ok = a.runModal() == .alertFirstButtonReturn
        Log.shared.log(ok ? .info : .notice, "connect", ok ? "Production connect confirmed" : "Production connect cancelled", ["profile": .sensitive(p.displayName)])
        return ok
    }

    func newTab(profile: HostProfile? = nil, localPath: String? = nil) -> Workspace {
        let ws = Workspace(localPath: localPath ?? selected?.local.path ?? NSHomeDirectory())
        workspaces.append(ws)
        selectedID = ws.id
        if let profile { ws.connect(profile, app: self) }
        saveTabs()
        return ws
    }

    func duplicate(_ ws: Workspace) {
        let copy = Workspace(localPath: ws.local.path, remotePath: ws.remote.path, profile: ws.profile)
        copy.customTitle = ws.customTitle
        if let i = workspaces.firstIndex(where: { $0.id == ws.id }) { workspaces.insert(copy, at: i + 1) } else { workspaces.append(copy) }
        selectedID = copy.id
        if let p = ws.profile, ws.state.isConnected { copy.connect(p, app: self) }
        saveTabs()
    }

    func activeJobs(for ws: Workspace) -> Int {
        guard let pid = ws.profile?.id else { return 0 }
        // Jobs belong to the host, not the tab; only warn when this is the last tab on that host.
        let others = workspaces.filter { $0.id != ws.id && $0.profile?.id == pid }.count
        return others > 0 ? 0 : jobs.filter { $0.profile.id == pid && !$0.state.isTerminal }.count
    }

    func requestClose(_ ws: Workspace) {
        let n = activeJobs(for: ws)
        if n > 0 {
            let a = NSAlert()
            a.messageText = "Close “\(ws.title)”?"
            a.informativeText = "\(n) transfer\(n == 1 ? " is" : "s are") still queued or running for this host. They keep running after the tab closes; you can watch them in the queue."
            a.addButton(withTitle: "Close Tab")
            a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        close(ws)
    }

    func close(_ ws: Workspace) {
        guard let i = workspaces.firstIndex(where: { $0.id == ws.id }) else { return }
        closedTabs.append(ws.saved)
        if closedTabs.count > 20 { closedTabs.removeFirst() }
        ws.disconnect()
        workspaces.remove(at: i)
        if workspaces.isEmpty { newTab() } else if selectedID == ws.id { selectedID = workspaces[max(0, i - 1)].id }
        saveTabs()
    }

    func closeOthers(_ ws: Workspace) {
        for w in workspaces where w.id != ws.id { close(w) }
    }

    func reopenClosed() {
        guard let s = closedTabs.popLast() else { return }
        let ws = Workspace(id: UUID(), localPath: s.localPath, remotePath: s.remotePath, profile: s.profileID.flatMap { profiles.profile($0) })
        ws.customTitle = s.customTitle
        if let fs = s.folderSync { ws.restoreFolderSync(on: fs, local: s.syncBaseLocal, remote: s.syncBaseRemote) }
        workspaces.append(ws)
        selectedID = ws.id
        saveTabs()
    }

    func move(_ id: UUID, by delta: Int) {
        guard let i = workspaces.firstIndex(where: { $0.id == id }) else { return }
        let j = max(0, min(workspaces.count - 1, i + delta))
        guard i != j else { return }
        workspaces.swapAt(i, j)
        saveTabs()
    }

    func move(_ id: UUID, before target: UUID) {
        guard id != target, let i = workspaces.firstIndex(where: { $0.id == id }) else { return }
        let ws = workspaces.remove(at: i)
        let j = workspaces.firstIndex(where: { $0.id == target }) ?? workspaces.count
        workspaces.insert(ws, at: j)
        saveTabs()
    }

    func selectTab(offset: Int) {
        guard !workspaces.isEmpty, let cur = selected, let i = workspaces.firstIndex(where: { $0.id == cur.id }) else { return }
        selectedID = workspaces[(i + offset + workspaces.count) % workspaces.count].id
    }

    func selectTab(index: Int) {
        guard index < workspaces.count else { return }
        selectedID = workspaces[index].id
    }

    // MARK: persistence (tabs and folders only: never reconnect or replay on launch)

    func saveTabs() {
        do { try JSONStore.save(workspaces.map(\.saved), to: AppPaths.workspaces, schema: 1) } catch {
            Log.shared.error("tabs", "Could not save tabs", error: error)
        }
    }

    private func restoreTabs() {
        guard UserDefaults.standard.bool(forKey: Pref.restoreTabs),
              let saved = JSONStore.load([Workspace.Saved].self, from: AppPaths.workspaces, schema: 1) else { return }
        for s in saved {
            let local = FileManager.default.fileExists(atPath: s.localPath) ? s.localPath : NSHomeDirectory()
            let ws = Workspace(id: s.id, localPath: local, remotePath: s.remotePath, profile: s.profileID.flatMap { profiles.profile($0) })
            ws.customTitle = s.customTitle
            if let f = s.split { ws.splitFraction = CGFloat(min(0.8, max(0.2, f))) }
            if let fs = s.folderSync { ws.restoreFolderSync(on: fs, local: s.syncBaseLocal, remote: s.syncBaseRemote) }
            workspaces.append(ws)
        }
        selectedID = workspaces.first?.id
        Log.shared.info("tabs", "Restored tabs without reconnecting", ["count": .plain(String(workspaces.count))])
    }

    // MARK: transfers

    func upload(_ ws: Workspace, paths: [String]? = nil, to remoteDir: String? = nil) {
        guard let p = ws.profile, ws.state.isConnected, let c = ws.connection else {
            show(.warning, "Connect to a host first", "The right-hand pane is not connected."); return
        }
        // Never re-upload a host item that was dragged back in through its own staging copy.
        let sources = (paths ?? ws.local.selectedEntries.map(\.path)).filter { !DragOut.isStaged($0) }
        guard !sources.isEmpty else { show(.info, "Select files on the Mac side to upload"); return }
        let dest = remoteDir ?? ws.remote.path
        guard c.capabilities.contains(.write) else { show(.warning, "This connection cannot upload"); return }
        var isFolder = false
        for s in sources { var d: ObjCBool = false; if FileManager.default.fileExists(atPath: s, isDirectory: &d), d.boolValue { isFolder = true } }
        if isFolder && !c.capabilities.contains(.mkdir) {
            show(.warning, "Folders cannot be copied to this server", "SCP-only servers accept single files in this version. Select files instead."); return
        }
        if !c.capabilities.contains(.safeCommit) {
            let a = NSAlert()
            a.messageText = "Upload without safe replace?"
            a.informativeText = "\(c.protocolDescription) cannot write to a temporary name and rename it, and cannot check what already exists. Files with the same name in \(dest) on \(p.displayName) will be overwritten directly, and an interrupted upload leaves a partial file."
            a.alertStyle = .warning
            a.addButton(withTitle: "Upload Anyway")
            a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        let policy = ConflictPolicy(rawValue: UserDefaults.standard.string(forKey: Pref.defaultConflict) ?? "ask") ?? .ask
        // Size the whole thing first (off the main thread), then ask about subfolders and size.
        Task {
            if isFolder { show(.info, "Sizing the upload…", seconds: 30) }
            let m = await Task.detached(priority: .userInitiated) { LocalSizer.measure(sources) }.value
            if isFolder { banner = nil }
            var withSubfolders = true
            if m.subfolders > 0 {
                guard let choice = askSubfolders(m, to: "\(p.displayName): \(dest)") else {
                    Log.shared.info("transfer", "Upload cancelled at the subfolder question")
                    return
                }
                withSubfolders = choice
            }
            let bytes = withSubfolders ? m.bytes : m.topLevelBytes
            let files = withSubfolders ? m.files : m.topLevelFiles
            guard confirmLarge(upload: true, bytes: bytes, files: files, unknownFolders: 0, where: "\(p.displayName): \(dest)", freeSpace: nil) else { return }
            await TransferQueue.shared.enqueueUpload(profile: p, localPaths: sources, remoteDir: dest, policy: policy, includeSubfolders: withSubfolders)
            queueOpen = true
        }
    }

    /// For an upload that includes folders with folders inside: shows what each choice copies.
    /// Returns true for the whole tree, false for top level only, nil to cancel.
    func askSubfolders(_ m: LocalSizer.Measure, to dest: String) -> Bool? {
        let a = NSAlert()
        a.messageText = "Upload \(m.selectedFolders == 1 ? "this folder" : "\(m.selectedFolders) folders") with subfolders?"
        let plus = m.truncated ? "+" : ""
        a.informativeText = """
        With subfolders: \(m.files)\(plus) files, \(ByteFormat.string(m.bytes))\(plus), in \(m.subfolders)\(plus) subfolder\(m.subfolders == 1 ? "" : "s").
        Top level only: \(m.topLevelFiles) file\(m.topLevelFiles == 1 ? "" : "s"), \(ByteFormat.string(m.topLevelBytes)) (subfolders are left out).

        To: \(dest)
        """
        a.addButton(withTitle: "Upload with Subfolders")
        a.addButton(withTitle: "Top Level Only")
        a.addButton(withTitle: "Cancel")
        switch a.runModal() {
        case .alertFirstButtonReturn: return true
        case .alertSecondButtonReturn: return false
        default: return nil
        }
    }

    func download(_ ws: Workspace, entries: [DirectoryEntry]? = nil, to localDir: String? = nil) {
        guard let p = ws.profile, ws.state.isConnected, let c = ws.connection else {
            show(.warning, "Connect to a host first"); return
        }
        let list = entries ?? ws.remote.selectedEntries
        guard !list.isEmpty else { show(.info, "Select files on the host side to download"); return }
        if list.contains(where: \.isDirectory) && !c.capabilities.contains(.list) {
            show(.warning, "Folders cannot be copied from this server", "SCP-only servers allow single files in this version."); return
        }
        let dest = URL(fileURLWithPath: localDir ?? ws.local.path, isDirectory: true)
        let files = list.filter { !$0.isDirectory }
        let known = files.reduce(Int64(0)) { $0 + ($1.size ?? 0) }
        let free = (try? dest.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
        guard confirmLarge(upload: false, bytes: known, files: files.count, unknownFolders: list.count - files.count,
                           where: dest.path, freeSpace: free) else { return }
        let policy = ConflictPolicy(rawValue: UserDefaults.standard.string(forKey: Pref.defaultConflict) ?? "ask") ?? .ask
        Task { await TransferQueue.shared.enqueueDownload(profile: p, entries: list, localDir: dest, policy: policy) }
        queueOpen = true
    }

    // MARK: large transfers

    /// Asks before a transfer bigger than the "warn above" size in Settings, or one that will not
    /// fit in the free space on the Mac. Returns false when the user cancels.
    func confirmLarge(upload: Bool, bytes: Int64, files: Int, unknownFolders: Int, where dest: String, freeSpace: Int64?) -> Bool {
        let limitMB = UserDefaults.standard.integer(forKey: Pref.largeTransferMB)
        let tooBig = limitMB > 0 && bytes > Int64(limitMB) * 1_000_000
        let noRoom = freeSpace.map { bytes > $0 } ?? false
        guard tooBig || noRoom else { return true }
        let a = NSAlert()
        a.alertStyle = noRoom ? .critical : .warning
        let verb = upload ? "Upload" : "Download"
        a.messageText = noRoom ? "Not enough space on this Mac" : "\(verb) \(ByteFormat.string(bytes))?"
        var info = "\(files) file\(files == 1 ? "" : "s"), \(ByteFormat.string(bytes))"
        if unknownFolders > 0 { info += ", plus \(unknownFolders) folder\(unknownFolders == 1 ? "" : "s") not yet counted" }
        info += "\nTo: \(dest)"
        if noRoom, let f = freeSpace { info += "\n\nOnly \(ByteFormat.string(f)) is free there." }
        else if limitMB > 0 { info += "\n\nYou asked to be warned above \(ByteFormat.string(Int64(limitMB) * 1_000_000)) (Settings → Transfers)." }
        a.informativeText = info
        a.addButton(withTitle: noRoom ? "\(verb) Anyway" : verb)
        a.addButton(withTitle: "Cancel")
        let ok = a.runModal() == .alertFirstButtonReturn
        Log.shared.info("transfer", ok ? "Large transfer confirmed" : "Large transfer cancelled",
                        ["direction": .plain(upload ? "upload" : "download"), "bytes": .plain(String(bytes)), "noRoom": .plain(String(noRoom))])
        return ok
    }

    var runningCount: Int { queueCounts.running }
    var pendingCount: Int { queueCounts.pending }
    var completedCount: Int { queueCounts.completed }
    var failedCount: Int { queueCounts.failed }

    // MARK: updates

    func checkForUpdates(userInitiated: Bool) {
        guard !updateBusy else { return }
        updateBusy = true
        Task {
            let s = await Updater.check()
            updateBusy = false
            updateStatus = s
            UserDefaults.standard.set(Date(), forKey: Pref.lastUpdateCheck)
            switch s {
            case .available(let r): show(.info, "Easy FTP \(r.version) is available", "Open About or Settings → Updates to install.", seconds: 12)
            case .upToDate where userInitiated: show(.success, "You have the latest version", "Easy FTP \(Updater.currentVersion)")
            case .noReleases where userInitiated: show(.info, "No releases have been published yet")
            case .failed(let m) where userInitiated: show(.error, "Could not check for updates", m, logs: true)
            default: break
            }
        }
    }

    func installUpdate(_ r: Updater.Release) {
        updateBusy = true
        updateProgress = 0.1
        Task {
            do {
                let app = try await Updater.download(r) { p in Task { @MainActor in self.updateProgress = p } }
                if await TransferQueue.shared.hasActiveWork {
                    let a = NSAlert()
                    a.messageText = "Transfers are still running"
                    a.informativeText = "Installing restarts Easy FTP and interrupts them. Interrupted transfers can be retried after the restart."
                    a.addButton(withTitle: "Install and Restart")
                    a.addButton(withTitle: "Later")
                    guard a.runModal() == .alertFirstButtonReturn else { updateBusy = false; return }
                }
                await TransferQueue.shared.save()
                try Updater.installAndRelaunch(app)
                NSApp.terminate(nil)
            } catch {
                updateBusy = false
                report(error, "Update failed")
            }
        }
    }

    func autoCheckUpdatesIfDue() {
        guard UserDefaults.standard.bool(forKey: Pref.autoUpdate) else { return }
        let last = UserDefaults.standard.object(forKey: Pref.lastUpdateCheck) as? Date ?? .distantPast
        if Date().timeIntervalSince(last) > 6 * 3600 { checkForUpdates(userInitiated: false) }
        // Long-running sessions still hear about new versions.
        if updateTimer == nil {
            updateTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { _ in
                Task { @MainActor in
                    guard UserDefaults.standard.bool(forKey: Pref.autoUpdate) else { return }
                    AppModel.current?.checkForUpdates(userInitiated: false)
                }
            }
        }
    }
}
