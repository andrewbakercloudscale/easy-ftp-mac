import AppKit
import EasyFTPCore
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @AppStorage(Pref.settingsTab) private var tab = "general"

    var body: some View {
        TabView(selection: $tab) {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }.tag("general")
            AppearanceSettings().tabItem { Label("Appearance", systemImage: "paintpalette") }.tag("appearance")
            TransferSettings().tabItem { Label("Transfers", systemImage: "arrow.up.arrow.down") }.tag("transfers")
            ShortcutSettings().tabItem { Label("Shortcuts", systemImage: "command") }.tag("shortcuts")
            HostsSettings().tabItem { Label("Hosts", systemImage: "server.rack") }.tag("hosts")
            SecuritySettings().tabItem { Label("Security", systemImage: "lock.shield") }.tag("security")
            DiagnosticsSettings().tabItem { Label("Logs & Updates", systemImage: "stethoscope") }.tag("diagnostics")
        }
        .frame(width: 680, height: 560)
    }
}

/// Every command's shortcut, changeable by clicking it and pressing new keys. Developers can
/// also edit shortcuts.json directly (Reveal File) and press Reload.
extension SecuritySettings {
    /// "Require Touch ID to connect". Both turning it on and turning it off need a fingerprint.
    var touchIDBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "touchid").font(.system(size: 22)).foregroundStyle(gate.isEnabled ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Require Touch ID to connect to any server").font(.headline)
                    Text(gate.isEnabled
                         ? "On. Every sign-in asks for your fingerprint (the same host is not asked again for 10 minutes, or until the Mac sleeps or locks). Turning this off needs Touch ID too."
                         : "Every sign-in to any host will need your fingerprint first. Once on, it can only be turned off with Touch ID.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !gate.isAvailable && !gate.isEnabled {
                        Text(gate.unavailableReason).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(get: { gate.isEnabled }, set: { want in
                    busy = true
                    Task { _ = await gate.setEnabled(want); busy = false }
                }))
                .toggleStyle(.switch)
                .labelsHidden()
                .disabled(busy || (!gate.isAvailable && !gate.isEnabled))
                .accessibilityLabel("Require Touch ID to connect")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.2), lineWidth: 0.5))
    }
}

struct ShortcutSettings: View {
    @State private var store = ShortcutStore.shared
    @State private var recording: ShortcutAction?
    @State private var filter = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Search commands", text: $filter, prompt: Text(""))
                .housePlaceholder("Search commands", show: filter.isEmpty, inset: 8).textFieldStyle(.house).frame(maxWidth: 240)
                Spacer()
                Button { store.resetAll() } label: { Label("Reset All", systemImage: "arrow.counterclockwise") }
                Menu {
                    Button { export() } label: { Label("Export All…", systemImage: "square.and.arrow.up") }
                    Button { importFile() } label: { Label("Import…", systemImage: "square.and.arrow.down") }
                    Divider()
                    Button { revealFile() } label: { Label("Reveal shortcuts.json", systemImage: "folder") }
                    Button { store.reload() } label: { Label("Reload from File", systemImage: "arrow.clockwise") }
                } label: { Label("Developer", systemImage: "chevron.left.forwardslash.chevron.right") }
                .fixedSize()
            }
            .padding(12)
            if !store.problems.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(store.problems, id: \.self) { Text($0) }
                }
                .font(.caption).foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.bottom, 6)
            }
            List {
                ForEach(ShortcutAction.Group.allCases, id: \.self) { g in
                    let items = ShortcutAction.allCases.filter { $0.group == g && matches($0) }
                    if !items.isEmpty {
                        Section(g.rawValue) {
                            ForEach(items) { a in row(a) }
                        }
                    }
                }
            }
            Text("Click a shortcut, then press the new keys (with ⌘, ⌃ or ⌥). Esc cancels, ⌫ removes it. Shortcuts live in shortcuts.json in Easy FTP's Application Support folder; only changes are saved there.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(12)
        }
        .background(KeyRecorder(recording: $recording, store: store))
    }

    private func matches(_ a: ShortcutAction) -> Bool {
        filter.isEmpty || a.title.localizedCaseInsensitiveContains(filter) || a.rawValue.localizedCaseInsensitiveContains(filter)
    }

    private func row(_ a: ShortcutAction) -> some View {
        let conflicts = store.conflicts(a)
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(a.title)
                if !conflicts.isEmpty {
                    Text("Also used by \(conflicts.map(\.title).joined(separator: ", "))")
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            Button { recording = recording == a ? nil : a } label: {
                Text(recording == a ? "Press keys…" : (store.binding(a)?.display ?? "None"))
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .frame(minWidth: 92)
            }
            .buttonStyle(recording == a ? .housePrimary : .house)
            .help("Click, then press the new shortcut")
            .accessibilityLabel("\(a.title) shortcut: \(store.binding(a)?.display ?? "none")")
            Button { store.reset(a) } label: { Image(systemName: "arrow.uturn.backward") }
                .buttonStyle(.navIcon)
                .disabled(!store.isCustom(a))
                .help("Back to \(a.defaultBinding?.display ?? "no shortcut")")
                .accessibilityLabel("Reset \(a.title)")
        }
    }

    private func export() {
        let p = NSSavePanel()
        p.nameFieldStringValue = "easy-ftp-shortcuts.json"
        p.allowedContentTypes = [.json]
        guard p.runModal() == .OK, let u = p.url else { return }
        do { try store.exportAll().write(to: u, options: .atomic) } catch { Log.shared.error("shortcuts", "Export failed", error: error) }
    }

    private func importFile() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.json]
        guard p.runModal() == .OK, let u = p.url else { return }
        do { try store.importFile(u) } catch { Log.shared.error("shortcuts", "Import failed", error: error) }
    }

    private func revealFile() {
        let u = ShortcutStore.fileURL
        if !FileManager.default.fileExists(atPath: u.path) { try? Data("{}\n".utf8).write(to: u) }
        NSWorkspace.shared.activateFileViewerSelecting([u])
    }
}

/// While a row is recording, takes the next key press in this window as the new shortcut.
private struct KeyRecorder: NSViewRepresentable {
    @Binding var recording: ShortcutAction?
    let store: ShortcutStore

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ v: NSView, context: Context) {
        context.coordinator.stop()
        guard let action = recording else { return }
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == 53 { recording = nil; return nil }                       // Esc: cancel
            if e.keyCode == 51 && e.modifierFlags.intersection([.command, .control, .option]).isEmpty {
                store.set(action, nil); recording = nil; return nil                  // ⌫: remove
            }
            guard let b = ShortcutStore.binding(from: e) else { return nil }
            guard b.isUsable else { NSSound.beep(); return nil }
            store.set(action, b)
            Log.shared.info("shortcuts", "Shortcut changed", ["action": .plain(action.rawValue), "keys": .plain(b.description)])
            recording = nil
            return nil
        }
    }

    static func dismantleNSView(_ v: NSView, coordinator: Coordinator) { coordinator.stop() }

    final class Coordinator {
        var monitor: Any?
        func stop() { if let m = monitor { NSEvent.removeMonitor(m) }; monitor = nil }
    }
}

struct GeneralSettings: View {
    @AppStorage(Pref.showHidden) private var showHidden = false
    @AppStorage(Pref.foldersFirst) private var foldersFirst = true
    @AppStorage(Pref.confirmDelete) private var confirmDelete = true
    @AppStorage(Pref.restoreTabs) private var restoreTabs = true
    @AppStorage(Pref.terminalApp) private var terminalApp = ""
    @State private var terminalApps: [URL] = []

    var body: some View {
        Form {
            Section("Browsing") {
                Toggle("Show hidden files in new panes", isOn: $showHidden)
                Toggle("Folders first", isOn: $foldersFirst)
                Toggle("Ask before moving Mac files to the Trash", isOn: $confirmDelete)
                Text("Deleting on a host is always confirmed, showing the host and paths.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Tabs") {
                Toggle("Restore tabs and folders at launch", isOn: $restoreTabs)
                Text("Restored tabs stay disconnected until you connect; transfers are never replayed automatically.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Terminal") {
                Picker("Open in Terminal uses", selection: $terminalApp) {
                    Text("Terminal").tag("")
                    ForEach(terminalApps.filter { !$0.path.hasSuffix("/Terminal.app") }, id: \.path) { u in
                        Text(u.deletingPathExtension().lastPathComponent).tag(u.path)
                    }
                }
                Text("SSH → Open in Terminal signs in with macOS’s own ssh, which checks ~/.ssh/known_hosts and asks for a password there if the host needs one. The apps listed are those that say they run .command scripts.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section("Keyboard") {
                LabeledContent("New tab / close tab", value: "⌘T / ⌘W")
                LabeledContent("Next / previous tab", value: "⌘⇧] / ⌘⇧[")
                LabeledContent("Go to path / refresh", value: "⌘L / ⌘R")
                LabeledContent("Upload / download", value: "⌥⌘→ / ⌥⌘←")
                LabeledContent("Quick Look", value: "Space")
            }
        }
        .formStyle(.grouped)
        .onAppear { terminalApps = AppModel.terminalApps() }
    }
}

struct AppearanceSettings: View {
    @AppStorage(Pref.appearance) private var appearance = AppearanceMode.system.rawValue
    @AppStorage(Pref.accent) private var accent = AccentChoice.workspace.rawValue
    @AppStorage(Pref.tintStrength) private var tint = 0.5
    @AppStorage(Pref.dazzleAlwaysAnimate) private var dazzleAlwaysAnimate = false
    @AppStorage(Pref.showSplash) private var showSplash = true
    @AppStorage(Pref.density) private var density = RowDensity.regular.rawValue
    @AppStorage(Pref.fontScale) private var fontScale = 1.0
    @AppStorage(Pref.showPermissions) private var showPermissions = true
    @AppStorage(Pref.showKind) private var showKind = true
    @AppStorage(Pref.monoSizes) private var monoSizes = true

    var body: some View {
        Form {
            Section("Theme") {
                Picker("Appearance", selection: $appearance) {
                    ForEach(AppearanceMode.allCases) { Text($0.name).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .onChange(of: appearance) { _, _ in AppearanceSync.apply() }
                if appearance == AppearanceMode.dazzle.rawValue {
                    Text("Be Dazzled: dark mode with a drifting aurora behind the window, neon buttons, rainbow progress bars and a burst of sparkles when a batch of transfers finishes. Text stays on dark glass so it is always readable. With macOS Reduce Motion on, the colours stay and the movement stops unless “Animate even when macOS Reduce Motion is on” is switched on.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Toggle("Show the animated splash when Easy FTP opens", isOn: $showSplash)
                Toggle("Animate even when macOS Reduce Motion is on", isOn: $dazzleAlwaysAnimate)
                    .help("Applies to the splash and Be Dazzled. Off: they follow System Settings → Accessibility → Display → Reduce motion.")
                Picker("Host pane accent", selection: $accent) {
                    ForEach(AccentChoice.allCases) { Text($0.name).tag($0.rawValue) }
                }
                HStack {
                    Text("Window tint")
                    Slider(value: $tint, in: 0...1)
                    Text(tint == 0 ? "Off" : "\(Int(tint * 100))%").monospacedDigit().frame(width: 40)
                }
                Text("Each host's colour tints its tab, heading and the top of the window. The Mac side stays neutral. Labels such as PROD are text, so nothing depends on colour alone.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("File lists") {
                Picker("Row density", selection: $density) {
                    ForEach(RowDensity.allCases) { Text($0.name).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                HStack {
                    Text("Text size")
                    Slider(value: $fontScale, in: 0.85...1.4, step: 0.05)
                    Text("\(Int(fontScale * 100))%").monospacedDigit().frame(width: 44)
                }
                Toggle("Kind column", isOn: $showKind)
                Toggle("Permissions column", isOn: $showPermissions)
                Toggle("Monospaced sizes", isOn: $monoSizes)
                Text("Narrow panes hide optional columns automatically; Name, both paths and the transfer buttons always stay.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

struct TransferSettings: View {
    @AppStorage(Pref.perHost) private var perHost = 2
    @AppStorage(Pref.globalLimit) private var globalLimit = 4
    @AppStorage(Pref.defaultConflict) private var conflict = ConflictPolicy.ask.rawValue
    @AppStorage(Pref.doubleClickTransfers) private var doubleClickTransfers = false
    @AppStorage(Pref.largeTransferMB) private var largeMB = 1000
    @AppStorage(Pref.remoteDeleteToBin) private var deleteToBin = true
    @AppStorage(Pref.remoteDeleteBackupMB) private var backupMB = 2000
    @AppStorage(Pref.temporaryUploadNames) private var tempNames = true
    @AppStorage(Pref.verifyChecksums) private var checksums = true
    @AppStorage(Pref.mirrorAutoNew) private var mirrorNew = true
    @AppStorage(Pref.mirrorAutoUpdated) private var mirrorUpdated = false
    @AppStorage(Pref.mirrorAutoDeleted) private var mirrorDeleted = false
    @AppStorage(Pref.mirrorExcludes) private var mirrorExcludes = Mirror.defaultExcludes

    var body: some View {
        Form {
            Section("Uploading") {
                Toggle("Upload under a temporary name, then rename", isOn: $tempNames)
                    .onChange(of: tempNames) { _, on in Task { await TransferQueue.shared.setTemporaryUploadNames(on) } }
                Text(tempNames
                     ? "Files are written as .name.easyftp-xxxx.part and renamed only once complete and size-checked, so web servers, watchers and scripts never pick up a half-written file. A replaced file is kept aside until the new one is in place."
                     : "Files are written straight to their real names. Use this only for servers that refuse renames. A failed or cancelled upload leaves an incomplete file under the real name, and resume is off.")
                    .font(.caption).foregroundStyle(tempNames ? Color.secondary : Color.orange).fixedSize(horizontal: false, vertical: true)
            }
            Section("Checking") {
                Toggle("Compare SHA-256 with the host after each transfer", isOn: $checksums)
                    .onChange(of: checksums) { _, on in Task { await TransferQueue.shared.setVerifyChecksums(on) } }
                Text(checksums
                     ? "On SFTP and SCP hosts with sha256sum or shasum, the host hashes its copy and Easy FTP compares it with the Mac's, before the file is renamed into place. A mismatch removes the copy and replaces nothing. FTP and FTPS have no reliable hash command, so they are checked by size."
                     : "Transfers are checked by size only. Hashing costs one extra read of the file on each side.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section("Mirroring") {
                Toggle("Copy new files and folders without asking", isOn: $mirrorNew)
                Toggle("Replace changed files without asking", isOn: $mirrorUpdated)
                Toggle("Delete extra files without asking", isOn: $mirrorDeleted)
                Text("Anything a mirror replaces or deletes is copied to the Bin first, even when it runs without asking. Production hosts, and deletes of more than 50 files or a tenth of the folder, are always reviewed.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Ignore these names (separate with commas or new lines; * and ? match)")
                    TextEditor(text: $mirrorExcludes).font(.callout.monospaced()).frame(height: 70)
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.25)))
                }
            }
            Section("Double-click") {
                Toggle("Double-clicking files uploads or downloads them", isOn: $doubleClickTransfers)
                Text("Mac files go to the folder open on the host, host files to the folder open on the Mac. Folders still open on a double-click. Off: a double-click previews the file.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section("Large transfers") {
                Picker("Ask first when larger than", selection: $largeMB) {
                    Text("Never ask").tag(0)
                    Text("100 MB").tag(100)
                    Text("500 MB").tag(500)
                    Text("1 GB").tag(1000)
                    Text("5 GB").tag(5000)
                    Text("10 GB").tag(10000)
                }
                Text("Downloads that will not fit in the free space on the Mac are always questioned. For downloads, selected files are counted; folders on the host are sized only as they transfer.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section("Deleting on a host") {
                Toggle("Download a copy to the Bin before deleting", isOn: $deleteToBin)
                Picker("Largest copy", selection: $backupMB) {
                    Text("100 MB").tag(100)
                    Text("500 MB").tag(500)
                    Text("2 GB").tag(2000)
                    Text("10 GB").tag(10000)
                }
                .disabled(!deleteToBin)
                Text("Servers have no Bin. With this on, what you delete is copied to the macOS Bin first, in a folder named after the host, and nothing is deleted unless every file copied in full. Larger deletes ask whether to go ahead without a copy.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section("Concurrency") {
                Stepper("Per host: \(perHost)", value: $perHost, in: 1...6)
                Stepper("Overall: \(globalLimit)", value: $globalLimit, in: 1...12)
            }
            .onChange(of: perHost) { _, _ in apply() }
            .onChange(of: globalLimit) { _, _ in apply() }
            Section("When a file already exists") {
                Picker("Default", selection: $conflict) {
                    ForEach(ConflictPolicy.allCases) { Text($0 == .rename ? "Keep both" : $0.name).tag($0.rawValue) }
                }
                Text("Ask shows both files' sizes and dates and lets you apply the answer to the rest of the batch. A file is never skipped just because the size matches.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Safety") {
                LabeledContent("Partial files", value: tempNames ? "Written as .name.easyftp-xxxx.part, renamed when complete" : "Uploads: written under the real name (temporary names off)")
                LabeledContent("Replacing", value: "Original kept aside until the new file is in place")
                LabeledContent("Retries", value: "Network errors only, 3 times with backoff")
                LabeledContent("Resume", value: "SFTP and FTP(S), when the source is unchanged")
                LabeledContent("Verification", value: "Size checked; no hash claims")
            }
        }
        .formStyle(.grouped)
    }

    private func apply() {
        let p = perHost, g = globalLimit
        Task { await TransferQueue.shared.setLimits(perHost: p, global: g) }
    }
}

struct HostsSettings: View {
    @Environment(AppModel.self) private var app
    @State private var selection: UUID?

    var body: some View {
        VStack(alignment: .leading) {
            List(app.profileList, selection: $selection) { p in
                HStack {
                    Circle().fill(p.color.color).frame(width: 10, height: 10)
                    Text(p.displayName)
                    if let e = p.environmentLabel, !e.isEmpty { EnvironmentBadge(text: e, compact: true) }
                    Spacer()
                    Text(p.protocolKind.name).foregroundStyle(.secondary).font(.caption)
                }
                .tag(p.id)
            }
            HStack {
                Button("Add…") { app.editingIsNew = true; app.editingProfile = HostProfile(color: .blue); activateMain() }
                Button("Edit…") { if let p = selected { app.editingIsNew = false; app.editingProfile = p; activateMain() } }.disabled(selected == nil)
                Button("Delete") { if let p = selected { app.delete(p) } }.disabled(selected == nil)
                Spacer()
                Button("Import…") { importProfiles() }
                Button("Export…") { exportProfiles() }.disabled(app.profileList.isEmpty)
            }
            Text("Exports never contain passwords, passphrases or key files.").font(.caption).foregroundStyle(.secondary)
        }
        .padding()
    }

    private var selected: HostProfile? { app.profileList.first { $0.id == selection } }

    private func activateMain() { NSApp.windows.first { $0.identifier?.rawValue.contains("main") == true }?.makeKeyAndOrderFront(nil) }

    private func exportProfiles() {
        let p = NSSavePanel()
        p.nameFieldStringValue = "Easy FTP Hosts.json"
        p.allowedContentTypes = [.json]
        guard p.runModal() == .OK, let u = p.url else { return }
        do { try ProfileStore.export(app.profileList).write(to: u); app.show(.success, "Exported \(app.profileList.count) hosts", "No secrets included.") } catch { app.report(error, "Export failed") }
    }

    private func importProfiles() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.json]
        guard p.runModal() == .OK, let u = p.url else { return }
        do {
            let list = try ProfileStore.importProfiles(Data(contentsOf: u))
            for x in list { app.save(x) }
            app.show(.success, "Imported \(list.count) hosts", "Passwords are not imported; you'll be asked when connecting.")
        } catch { app.report(error, "Import failed") }
    }
}

struct SecuritySettings: View {
    @State private var entries = TrustStore.shared.all
    @State private var selection: String?
    @State private var gate = TouchIDGate.shared
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            touchIDBox
            Text("Trusted SSH host keys").font(.headline)
            Text("Easy FTP checks these on every connection. A changed key blocks the connection until you verify and replace it.").font(.caption).foregroundStyle(.secondary)
            List(selection: $selection) {
                ForEach(entries, id: \.endpoint) { e in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(e.endpoint).font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 8)
                            Text(e.trusted, style: .date).font(.caption).foregroundStyle(.secondary).fixedSize()
                        }
                        HStack(spacing: 6) {
                            Text(e.keyType).font(.system(size: 10, weight: .medium))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.15)))
                                .fixedSize()
                            Text(e.fingerprint).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                                .lineLimit(1).minimumScaleFactor(0.75).textSelection(.enabled)
                        }
                    }
                    .padding(.vertical, 4)
                    .tag(e.endpoint)
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            .overlay { if entries.isEmpty { Text("No trusted keys yet").foregroundStyle(.tertiary) } }
            HStack {
                Button("Forget Selected Key") {
                    if let s = selection { try? TrustStore.shared.forget(s); entries = TrustStore.shared.all }
                }
                .disabled(selection == nil)
                Spacer()
                Text("Secrets: macOS Keychain · Telemetry: none").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding()
        .onAppear { entries = TrustStore.shared.all }
    }
}

struct DiagnosticsSettings: View {
    @AppStorage(Pref.logLevel) private var logLevel = LogLevel.debug.rawValue
    @Environment(\.openWindow) private var openWindow
    @State private var includeSensitive = false

    var body: some View {
        Form {
            Section("Logs") {
                Picker("Record", selection: $logLevel) {
                    ForEach(LogLevel.allCases) { Text($0.name).tag($0.rawValue) }
                }
                .onChange(of: logLevel) { _, v in Log.shared.minimumLevel = LogLevel(rawValue: v) ?? .debug }
                LabeledContent("Location", value: Log.directory.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                Toggle("Include host names, user names and paths when sharing", isOn: $includeSensitive)
                HStack {
                    Button("Show Log") { openWindow(id: "logs") }
                    Button("Share Logs…") { Diagnostics.share(includeSensitive: includeSensitive, from: nil) }
                    Button("Email Logs…") { Diagnostics.emailSupport(includeSensitive: includeSensitive) }
                }
                Text("Logs rotate at 5 MB, keeping 5 files. Passwords, passphrases and prompts are never recorded.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Updates") {
                UpdateBox()
                UpdateSourceSettings()
            }
        }
        .formStyle(.grouped)
    }
}

/// Lets an organisation point updates at its own S3 bucket (or any web server) instead of
/// GitHub. The signature check is unchanged, so a feed cannot install a build this copy's
/// developer did not sign.
struct UpdateSourceSettings: View {
    @Environment(AppModel.self) private var app
    @AppStorage(Updater.feedKey) private var feed = ""
    @State private var useFeed = false
    @State private var draft = ""

    var body: some View {
        Picker("Update source", selection: $useFeed) {
            Text("GitHub Releases").tag(false)
            Text("Your own S3 bucket or web server").tag(true)
        }
        .onAppear { useFeed = !feed.isEmpty; draft = feed }
        .onChange(of: useFeed) { _, v in if !v { feed = ""; app.updateStatus = nil } }
        if useFeed {
            HStack {
                TextField("Feed", text: $draft, prompt: Text("s3://bucket/easy-ftp/ or https://updates.example.com/easy-ftp/"))
                    .textFieldStyle(.house).font(.callout.monospaced())
                    .onSubmit(apply)
                Button("Save & Check", action: apply).disabled(Updater.feedURL(draft) == nil)
            }
            if !draft.isEmpty, Updater.feedURL(draft) == nil {
                Label("Use s3://bucket/folder, or an http(s) address of the folder or its latest.json.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            } else if let u = Updater.feedURL(draft) {
                Text("Reads \(u.absoluteString)").font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Text("The folder holds latest.json — {\"version\": \"2.0.1\", \"zip\": \"CloudScale-Easy-FTP-2.0.1.zip\", \"notes\": \"…\"} — and the zip beside it, both readable without signing in. scripts/build-app.sh --zip writes both. Updates are still installed only when signed by the same developer as this copy.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func apply() {
        guard Updater.feedURL(draft) != nil else { return }
        feed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        Log.shared.notice("update", "Update source changed", ["source": .sensitive(Updater.source.title)])
        app.updateStatus = nil
        app.checkForUpdates(userInitiated: true)
    }
}
