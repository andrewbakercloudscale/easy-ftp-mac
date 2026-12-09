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

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About CloudScale Easy FTP") { openWindow(id: "about") }
            Button("Check for Updates…") { app.checkForUpdates(userInitiated: true); openWindow(id: "about") }
        }
        CommandGroup(replacing: .newItem) {
            Button("New Tab") { app.newTab() }.keyboardShortcut("t")
            Button("New Host…") { app.editingIsNew = true; app.editingProfile = HostProfile(color: .blue) }.keyboardShortcut("n")
            Menu("Connect To") {
                if app.profileList.isEmpty { Text("No saved hosts") }
                ForEach(app.profileList) { p in
                    Button(p.displayName) { if let ws = app.selected, !ws.state.isConnected { app.connectConfirmed(p, in: ws) } else if app.confirmProduction(p) { app.newTab(profile: p) } }
                }
            }
            Divider()
            Button("Close Tab") { if let ws = app.selected { app.requestClose(ws) } }.keyboardShortcut("w")
            Button("Reopen Closed Tab") { app.reopenClosed() }.keyboardShortcut("t", modifiers: [.command, .shift]).disabled(app.closedTabs.isEmpty)
            Button("Duplicate Tab") { if let ws = app.selected { app.duplicate(ws) } }
            Button("Rename Tab…") { app.renamingTab = app.selected?.id }
        }
        CommandGroup(before: .toolbar) {
            ForEach(ViewMode.allCases) { m in
                Button(m.title) { app.selected?.focusedPane.viewMode = m }
                    .keyboardShortcut(KeyEquivalent(m.shortcut), modifiers: [.command, .control])
            }
            Divider()
        }
        CommandMenu("Go") {
            Button("Go to Path…") { if let ws = app.selected { NotificationCenter.default.post(name: .focusPath, object: ws.id) } }.keyboardShortcut("l")
            Button("Refresh") { app.selected?.focusedPane.reload() }.keyboardShortcut("r")
            Button("Back") { app.selected?.focusedPane.goBack() }.keyboardShortcut("[")
            Button("Forward") { app.selected?.focusedPane.goForward() }.keyboardShortcut("]")
            Button("Enclosing Folder") { app.selected?.focusedPane.goUp() }.keyboardShortcut(.upArrow)
            Divider()
            Button("Focus Mac Pane") { app.selected?.focused = .local }.keyboardShortcut("1", modifiers: [.command, .option])
            Button("Focus Host Pane") { app.selected?.focused = .remote }.keyboardShortcut("2", modifiers: [.command, .option])
        }
        CommandMenu("Transfer") {
            Button("Upload Selection to Host") { if let ws = app.selected { app.upload(ws) } }.keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            Button("Download Selection to Mac") { if let ws = app.selected { app.download(ws) } }.keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            Divider()
            Button(app.queueOpen ? "Hide Queue" : "Show Queue") { app.queueOpen.toggle() }.keyboardShortcut("j")
            Button("Retry Failed Transfers") { Task { await TransferQueue.shared.retryAllFailed() } }
            Button("Cancel All Transfers") { Task { await TransferQueue.shared.cancelAll() } }
            Divider()
            Button("Disconnect") { app.selected?.disconnect() }.disabled(!(app.selected?.state.isConnected ?? false))
            Button("Reconnect") { if let ws = app.selected { ws.reconnect(app: app) } }.disabled(app.selected?.profile == nil)
        }
        CommandGroup(after: .windowArrangement) {
            Divider()
            Button("Next Tab") { app.selectTab(offset: 1) }.keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Previous Tab") { app.selectTab(offset: -1) }.keyboardShortcut("[", modifiers: [.command, .shift])
            ForEach(0..<9, id: \.self) { i in
                Button("Tab \(i + 1)") { app.selectTab(index: i) }.keyboardShortcut(KeyEquivalent(Character("\(i + 1)")))
            }
            Divider()
            Button("Log") { openWindow(id: "logs") }.keyboardShortcut("l", modifiers: [.command, .option])
        }
        CommandGroup(replacing: .help) {
            Button("Show Log") { openWindow(id: "logs") }
            Button("Share Diagnostic Logs…") { Diagnostics.share(includeSensitive: false, from: nil) }
            Button("Email Diagnostic Logs…") { Diagnostics.emailSupport(includeSensitive: false) }
            Divider()
            Button("Release Notes") { NSWorkspace.shared.open(Updater.releasesPage) }
            Button("Reveal Log Folder") { NSWorkspace.shared.open(Log.directory) }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    nonisolated(unsafe) static var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            Task { await TransferQueue.shared.interruptAll(reason: "the Mac went to sleep") }
            Task { await ConnectionPool.shared.drain() }
            Log.shared.notice("app", "Mac going to sleep: transfers interrupted, connections closed")
        }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Log.shared.notice("app", "Mac woke up; interrupted transfers wait for you to retry")
            Task { @MainActor in
                AppDelegate.model?.show(.info, "Transfers were interrupted by sleep", "Review them in the queue and press Retry Failed when ready.", seconds: 12)
            }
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
        let active = model.jobs.filter { !$0.state.isTerminal }.count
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
        let active = model.jobs.filter { !$0.state.isTerminal }.count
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
