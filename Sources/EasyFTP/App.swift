import AppKit
import EasyFTPCore
import SwiftUI

@main
struct EasyFTPApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var app: AppModel

    init() {
        Pref.registerDefaults()
        Log.shared.minimumLevel = LogLevel(rawValue: UserDefaults.standard.integer(forKey: Pref.logLevel)) ?? .debug
        CrashReporter.install()
        SSHLibrary.initialize()
        CurlLibrary.initialize()
        let crashed = CrashReporter.previousRunCrashed()
        Log.shared.notice("app", "Launched", ["version": .plain(Updater.currentVersion), "build": .plain(Updater.currentBuild),
                                               "macOS": .plain(ProcessInfo.processInfo.operatingSystemVersionString), "previousRunCrashed": .plain(String(crashed))])
        let model = AppModel()
        model.previousSessionCrashed = crashed
        _app = State(initialValue: model)
        AppDelegate.model = model
    }

    var body: some Scene {
        Window("CloudScale Easy FTP", id: "main") {
            MainWindow()
                .buttonStyle(.house)
                .environment(app)
                .onAppear {
                    app.autoCheckUpdatesIfDue()
                    if app.previousSessionCrashed {
                        app.show(.warning, "Easy FTP quit unexpectedly last time", "The log has the details. Share it from Help → Share Diagnostic Logs.", logs: true, seconds: 20)
                    }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 760)
        .commands { AppCommands(app: app) }

        Window("Easy FTP Log", id: "logs") {
            LogView().buttonStyle(.house)
        }
        .defaultSize(width: 980, height: 560)

        Window("About CloudScale Easy FTP", id: "about") {
            AboutView().buttonStyle(.house).environment(app)
        }
        .windowResizability(.contentSize)

        Settings {
            SettingsView().buttonStyle(.house).environment(app)
        }
    }
}

struct AppCommands: Commands {
    let app: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    /// Read so the menus rebuild when a shortcut changes.
    private var keys = ShortcutStore.shared

    private func paneCommand(_ c: String) {
        if let ws = app.selected { NotificationCenter.default.post(name: .paneCommand, object: ws.id, userInfo: ["command": c]) }
    }

    var body: some Commands {
        let _ = keys.overrides
        CommandGroup(replacing: .appInfo) {
            Button("About CloudScale Easy FTP") { openWindow(id: "about") }
            Button("Check for Updates…") { app.checkForUpdates(userInitiated: true); openWindow(id: "about") }.shortcut(.checkUpdates)
            Divider()
            Button("Grant Permissions…") { Permissions.shared.refresh(); app.showingPermissions = true }.shortcut(.permissions)
        }
        CommandGroup(after: .appSettings) {
            Button("Keyboard Shortcuts…") {
                UserDefaults.standard.set("shortcuts", forKey: Pref.settingsTab)
                openSettings()
            }
            .shortcut(.settingsShortcuts)
        }
        CommandGroup(replacing: .newItem) {
            Button("New Tab") { app.newTab() }.shortcut(.newTab)
            Button("New Host…") { app.editingIsNew = true; app.editingProfile = HostProfile(color: .blue) }.shortcut(.newHost)
            Button("Edit Host…") {
                if let p = app.selected?.profile { app.editingIsNew = false; app.editingProfile = p }
            }
            .shortcut(.editHost)
            .disabled(app.selected?.profile == nil)
            Menu("Connect To") {
                if app.profileList.isEmpty { Text("No saved hosts") }
                ForEach(app.profileList) { p in
                    Button(p.displayName) { if let ws = app.selected, !ws.state.isConnected { app.connectConfirmed(p, in: ws) } else if app.confirmProduction(p) { app.newTab(profile: p) } }
                }
            }
            Button("Connect") {
                if let ws = app.selected, let p = ws.profile, !ws.state.isConnected { app.connectConfirmed(p, in: ws) }
            }
            .shortcut(.connect)
            .disabled(app.selected?.profile == nil || (app.selected?.state.isConnected ?? false))
            Button("Disconnect") { app.selected?.disconnect() }
                .shortcut(.disconnect)
                .disabled(!(app.selected?.state.isConnected ?? false))
            Divider()
            Button("Close Tab") { if let ws = app.selected { app.requestClose(ws) } }.shortcut(.closeTab)
            Button("Reopen Closed Tab") { app.reopenClosed() }.shortcut(.reopenTab).disabled(app.closedTabs.isEmpty)
            Button("Duplicate Tab") { if let ws = app.selected { app.duplicate(ws) } }.shortcut(.duplicateTab)
            Button("Rename Tab…") { app.renamingTab = app.selected?.id }.shortcut(.renameTab)
        }
        CommandGroup(before: .toolbar) {
            Button("as Icons") { app.selected?.focusedPane.viewMode = .icons }.shortcut(.viewIcons)
            Button("as List") { app.selected?.focusedPane.viewMode = .list }.shortcut(.viewList)
            Button("as Columns") { app.selected?.focusedPane.viewMode = .columns }.shortcut(.viewColumns)
            Button("as Gallery") { app.selected?.focusedPane.viewMode = .gallery }.shortcut(.viewGallery)
            Divider()
            Button("Show / Hide Hidden Files") { if let p = app.selected?.focusedPane { p.showHidden.toggle() } }.shortcut(.toggleHidden)
            Divider()
        }
        CommandMenu("Go") {
            Button("Go to Path…") { if let ws = app.selected { NotificationCenter.default.post(name: .focusPath, object: ws.id) } }.shortcut(.goToPath)
            Button("Refresh") { app.selected?.focusedPane.reload() }.shortcut(.refresh)
            Button("Back") { app.selected?.focusedPane.goBack() }.shortcut(.back)
            Button("Forward") { app.selected?.focusedPane.goForward() }.shortcut(.forward)
            Button("Enclosing Folder") { app.selected?.focusedPane.goUp() }.shortcut(.enclosingFolder)
            Button("Home Folder") { if let ws = app.selected { app.goHome(in: ws) } }.shortcut(.goHome)
            Divider()
            Button("Focus Mac Pane") { app.selected?.focused = .local }.shortcut(.focusMac)
            Button("Focus Host Pane") { app.selected?.focused = .remote }.shortcut(.focusHost)
            Button("Switch to Other Pane") { if let ws = app.selected { ws.focused = ws.focused == .local ? .remote : .local } }.shortcut(.otherPane)
            Divider()
            Toggle("Folder Sync (This Tab)", isOn: Binding(get: { app.selected?.folderSync ?? false },
                                                         set: { on in if let ws = app.selected, ws.state.isConnected { ws.setFolderSync(on) } }))
                .disabled(!(app.selected?.state.isConnected ?? false))
                .shortcut(.folderSync)
            Divider()
            Button("Mirror Mac → Host…") { if let ws = app.selected { app.mirror(ws, .toHost) } }
                .disabled(!(app.selected?.state.isConnected ?? false))
            Button("Mirror Host → Mac…") { if let ws = app.selected { app.mirror(ws, .toMac) } }
                .disabled(!(app.selected?.state.isConnected ?? false))
            Divider()
            Button("Open Host in Terminal") { if let ws = app.selected { app.openInTerminal(ws) } }
                .shortcut(.openTerminal)
                .disabled(!(app.selected?.profile?.protocolKind.isSSH ?? false))
            Button("Open Mac Folder in Terminal") { if let ws = app.selected { app.openMacFolderInTerminal(ws) } }
                .shortcut(.openMacTerminal)
                .disabled(app.selected == nil)
            Button("Run Command on Host…") { app.selected?.sshSheet = .commands }
                .shortcut(.runCommand)
                .disabled(!(app.selected?.profile.map { $0.protocolKind.isSSH && !$0.scpOnly } ?? false))
            Button("Tunnels…") { app.selected?.sshSheet = .tunnels }
                .shortcut(.tunnels)
                .disabled(!(app.selected?.profile?.protocolKind.isSSH ?? false))
            Divider()
            Button("Add / Remove Favourite") {
                if let ws = app.selected { app.toggleFavorite(in: ws, side: ws.focused) }
            }
            .shortcut(.toggleFavorite)
            .disabled(app.selected?.profile == nil)
            Menu("Favourites") {
                let ws = app.selected
                let side: FavoriteFolder.Side = ws?.focused == .local ? .local : .remote
                let favs = ws?.profile?.favorites(on: side) ?? []
                if favs.isEmpty { Text("None yet: press the star in the path bar") }
                ForEach(Array(favs.prefix(9).enumerated()), id: \.element.id) { i, f in
                    Button(f.name) { if let ws { app.openFavorite(i + 1, in: ws) } }
                        .shortcut([.favorite1, .favorite2, .favorite3, .favorite4, .favorite5, .favorite6, .favorite7, .favorite8, .favorite9][i])
                }
            }
        }
        CommandMenu("Transfer") {
            Button("Upload Selection to Host") { if let ws = app.selected { app.upload(ws) } }.shortcut(.upload)
            Button("Download Selection to Mac") { if let ws = app.selected { app.download(ws) } }.shortcut(.download)
            Divider()
            Button("New Folder…") { paneCommand("newFolder") }.shortcut(.newFolder)
            Button("Rename…") { paneCommand("rename") }.shortcut(.rename)
            Button("Copy Path") { if let ws = app.selected { app.copyPaths(in: ws) } }.shortcut(.copyPath)
            Button("Delete Selection…") {
                if let ws = app.selected { NotificationCenter.default.post(name: .deleteSelection, object: ws.id) }
            }
            .shortcut(.deleteSelection)
            Divider()
            Button(app.queueOpen ? "Hide Queue" : "Show Queue") { app.queueOpen.toggle() }.shortcut(.toggleQueue)
            Button("Retry Failed Transfers") { Task { await TransferQueue.shared.retryAllFailed() } }.shortcut(.retryFailed)
            Button("Cancel All Transfers") { Task { await TransferQueue.shared.cancelAll() } }.shortcut(.cancelAll)
        }
        CommandGroup(after: .windowArrangement) {
            Divider()
            Button("Next Tab") { app.selectTab(offset: 1) }.shortcut(.nextTab)
            Button("Previous Tab") { app.selectTab(offset: -1) }.shortcut(.previousTab)
            ForEach(0..<9, id: \.self) { i in
                Button("Tab \(i + 1)") { app.selectTab(index: i) }
                    .shortcut([.tab1, .tab2, .tab3, .tab4, .tab5, .tab6, .tab7, .tab8, .tab9][i])
            }
            Divider()
            Button("Log") { openWindow(id: "logs") }.shortcut(.showLog)
        }
        CommandGroup(replacing: .help) {
            Button("Show Log") { openWindow(id: "logs") }
            Button("Share Diagnostic Logs…") { Diagnostics.share(includeSensitive: false, from: nil) }.shortcut(.shareLogs)
            Button("Email Diagnostic Logs…") { Diagnostics.emailSupport(includeSensitive: false) }
            Divider()
            Button("Keyboard Shortcuts") {
                UserDefaults.standard.set("shortcuts", forKey: Pref.settingsTab)
                openSettings()
            }
            Button("Release Notes") { NSWorkspace.shared.open(Updater.releasesPage) }
            if ShareApp.available {
                Button("Share Easy FTP with a Friend…") { ShareApp.show() }
            }
            Button("Reveal Log Folder") { NSWorkspace.shared.open(Log.directory) }
            Divider()
            Button("About CloudScale Easy FTP") { openWindow(id: "about") }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    nonisolated(unsafe) static var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppearanceSync.apply()
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            Task { await TransferQueue.shared.interruptAll(reason: "the Mac went to sleep") }
            Task { await ConnectionPool.shared.drain() }
            Log.shared.notice("app", "Mac going to sleep: transfers interrupted, connections closed")
            Task { @MainActor in TouchIDGate.shared.forgetApprovals() }
        }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Log.shared.notice("app", "Mac woke up; interrupted transfers wait for you to retry")
            Task { @MainActor in
                AppDelegate.model?.show(.info, "Transfers were interrupted by sleep", "Review them in the queue and press Retry Failed when ready.", seconds: 12)
            }
        }
        DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { _ in
            Task { @MainActor in TouchIDGate.shared.forgetApprovals() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.adoptMainWindow() }
    }

    /// Takes over the main window's close button so ⌘W closes a tab rather than the window.
    private func adoptMainWindow() {
        for w in NSApp.windows where w.identifier?.rawValue.contains("main") == true || w.title == "CloudScale Easy FTP" {
            w.delegate = self
            w.tabbingMode = .disallowed
            w.titlebarAppearsTransparent = true
            w.minSize = NSSize(width: 860, height: 520)
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let model = AppDelegate.model else { return true }
        let active = model.queueCounts.unfinished
        if active > 0 {
            let a = NSAlert()
            a.messageText = "Close Easy FTP's window?"
            a.informativeText = "\(active) transfer\(active == 1 ? " is" : "s are") still running or queued. Quitting interrupts them; they can be retried next time."
            a.addButton(withTitle: "Close Anyway")
            a.addButton(withTitle: "Cancel")
            return a.runModal() == .alertFirstButtonReturn
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // An open sheet (host editor, permissions) must not block Quit or an update's relaunch.
        for w in NSApp.windows { if let sheet = w.attachedSheet { w.endSheet(sheet) } }
        guard let model = AppDelegate.model else { return .terminateNow }
        let active = model.queueCounts.unfinished
        if active > 0 {
            let a = NSAlert()
            a.messageText = "Quit while \(active) transfer\(active == 1 ? " is" : "s are") running?"
            a.informativeText = "They will be marked interrupted. Partial files are kept aside, never in place of the real file, and you can retry after relaunching."
            a.addButton(withTitle: "Quit")
            a.addButton(withTitle: "Cancel")
            if a.runModal() != .alertFirstButtonReturn { return .terminateCancel }
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { TunnelManager.shared.stopAll() }
        AppDelegate.model?.saveTabs()
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            await TransferQueue.shared.interruptAll(reason: "Easy FTP quit")
            await TransferQueue.shared.save()
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2)
        Log.shared.notice("app", "Quit cleanly")
        Log.shared.flush()
        CrashReporter.cleanExit()
    }
}
