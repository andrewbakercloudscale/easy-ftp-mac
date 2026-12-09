import AppKit
import EasyFTPCore
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }
            AppearanceSettings().tabItem { Label("Appearance", systemImage: "paintpalette") }
            TransferSettings().tabItem { Label("Transfers", systemImage: "arrow.up.arrow.down") }
            HostsSettings().tabItem { Label("Hosts", systemImage: "server.rack") }
            SecuritySettings().tabItem { Label("Security", systemImage: "lock.shield") }
            DiagnosticsSettings().tabItem { Label("Logs & Updates", systemImage: "stethoscope") }
        }
        .frame(width: 620, height: 470)
    }
}

struct GeneralSettings: View {
    @AppStorage(Pref.showHidden) private var showHidden = false
    @AppStorage(Pref.foldersFirst) private var foldersFirst = true
    @AppStorage(Pref.confirmDelete) private var confirmDelete = true
    @AppStorage(Pref.restoreTabs) private var restoreTabs = true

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
            Section("Keyboard") {
                LabeledContent("New tab / close tab", value: "⌘T / ⌘W")
                LabeledContent("Next / previous tab", value: "⌘⇧] / ⌘⇧[")
                LabeledContent("Go to path / refresh", value: "⌘L / ⌘R")
                LabeledContent("Upload / download", value: "⌥⌘→ / ⌥⌘←")
                LabeledContent("Quick Look", value: "Space")
            }
        }
        .formStyle(.grouped)
    }
}

struct AppearanceSettings: View {
    @AppStorage(Pref.appearance) private var appearance = AppearanceMode.system.rawValue
    @AppStorage(Pref.accent) private var accent = AccentChoice.workspace.rawValue
    @AppStorage(Pref.tintStrength) private var tint = 0.5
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

    var body: some View {
        Form {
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
                LabeledContent("Partial files", value: "Written as .name.easyftp-xxxx.part, renamed when complete")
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

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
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
