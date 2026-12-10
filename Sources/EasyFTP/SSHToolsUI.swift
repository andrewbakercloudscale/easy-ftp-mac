import AppKit
import Darwin
import EasyFTPCore
import SwiftUI

enum SSHSheet: String, Identifiable {
    case commands, tunnels
    var id: String { rawValue }
}

// MARK: - Open in Terminal

extension AppModel {
    /// The app Terminal scripts open in: the one chosen in Settings, else Terminal.
    static var terminalApp: URL {
        if let path = UserDefaults.standard.string(forKey: Pref.terminalApp), !path.isEmpty,
           FileManager.default.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal")
            ?? URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
    }

    /// Apps that say they run .command scripts, for the Settings picker.
    static func terminalApps() -> [URL] {
        let probe = RemoteEditor.root.deletingLastPathComponent().appendingPathComponent("probe.command")
        try? FileManager.default.createDirectory(at: probe.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: probe.path) { FileManager.default.createFile(atPath: probe.path, contents: Data("#!/bin/sh\n".utf8)) }
        var seen = Set<String>()
        return ([terminalApp] + NSWorkspace.shared.urlsForApplications(toOpen: probe))
            .filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    /// Opens a terminal window signed in to the tab's host with the system's ssh, in the
    /// folder open on the host (or the host's start folder when not connected).
    func openInTerminal(_ ws: Workspace) {
        guard let p = ws.profile else { show(.info, "Choose a saved host first"); return }
        guard p.protocolKind.isSSH else {
            show(.info, "\(p.protocolKind.short) hosts have no shell", "Open in Terminal works with SFTP and SCP hosts.")
            return
        }
        let folder = ws.state.isConnected ? ws.remote.path : (p.remoteStart?.isEmpty == false ? p.remoteStart : nil)
        do {
            let script = try SSHCommandLine.terminalScript(p, folder: folder)
            let dir = RemoteEditor.root.deletingLastPathComponent().appendingPathComponent("Terminal", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let url = dir.appendingPathComponent("\(Self.fileSafe(p.displayName))-\(UUID().uuidString.prefix(6)).command")
            guard FileManager.default.createFile(atPath: url.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700]) else {
                throw FTPError.local("Could not write the Terminal script.")
            }
            // Easy FTP quarantines files it writes (LSFileQuarantineEnabled), and Gatekeeper
            // refuses to run a quarantined script. This one was written here, from the profile.
            removexattr(url.path, "com.apple.quarantine", 0)
            let app = Self.terminalApp
            Log.shared.info("ssh", "Opening a terminal", ["profile": .sensitive(p.displayName), "app": .plain(app.lastPathComponent)])
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                guard let error else { return }
                Task { @MainActor in
                    try? FileManager.default.removeItem(at: url)
                    self.show(.warning, "Couldn’t open \(app.deletingPathExtension().lastPathComponent)", error.localizedDescription, logs: true)
                }
            }
        } catch {
            report(error, "Couldn’t open a terminal")
        }
    }

    /// Opens the folder shown in the Mac pane in the terminal app.
    func openMacFolderInTerminal(_ ws: Workspace) {
        let url = URL(fileURLWithPath: ws.local.path, isDirectory: true)
        NSWorkspace.shared.open([url], withApplicationAt: Self.terminalApp, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            guard let error else { return }
            Task { @MainActor in self.show(.warning, "Couldn’t open the folder in a terminal", error.localizedDescription) }
        }
    }

    private static func fileSafe(_ s: String) -> String {
        let t = s.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "-" }.joined()
        return String(t.prefix(40))
    }

    // MARK: saved commands and tunnels

    /// Changes a host's commands or tunnels. Like favourites, this keeps open connections.
    func updateSSHTools(of id: UUID, _ change: (inout HostProfile) -> Void) {
        guard var p = profiles.profile(id) else { return }
        change(&p)
        do {
            try profiles.upsert(p)
            reloadProfiles()
            for ws in workspaces where ws.profile?.id == id {
                ws.profile?.commands = p.commands
                ws.profile?.tunnels = p.tunnels
            }
        } catch { report(error, "Could not save the host") }
    }

    /// Opens the commands sheet and runs `c` there, so its output is in view.
    func runSaved(_ c: SavedCommand, in ws: Workspace) {
        ws.pendingCommand = c
        ws.sshSheet = .commands
    }

    /// A production host asks before any command runs.
    func confirmCommand(_ title: String, on p: HostProfile) -> Bool {
        guard RemoteEditor.isProduction(p) else { return true }
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "Run “\(title)” on production host “\(p.displayName)”?"
        a.informativeText = "It runs on the live server as \(p.username.isEmpty ? "your user" : p.username)."
        a.addButton(withTitle: "Run")
        a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }
}

// MARK: - Running a command

/// Output collected on the connection's thread and read by the UI. Capped so a runaway
/// command cannot fill memory; the command still runs to the end.
final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private(set) var truncated = false
    private(set) var generation = 0
    let limit: Int

    init(limit: Int = 1_000_000) { self.limit = limit }

    func append(_ d: Data) {
        lock.lock(); defer { lock.unlock() }
        let room = limit - data.count
        if room <= 0 { truncated = true; return }
        if d.count > room { data.append(d.prefix(room)); truncated = true } else { data.append(d) }
        generation += 1
    }

    func snapshot() -> (String, Int, Bool) {
        lock.lock(); defer { lock.unlock() }
        return (Self.clean(String(decoding: data, as: UTF8.self)), generation, truncated)
    }

    /// Drops colour and cursor escapes; a plain text view would show them as noise.
    static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r\n", with: "\n")
    }
}

@MainActor @Observable
final class CommandRunner {
    var output = ""
    var running = false
    var exit: CommandExit?
    var failure: String?
    var stopped = false
    var truncated = false
    var started: Date?
    var finished: Date?
    var title = ""
    @ObservationIgnored private var token: CancelToken?

    func run(_ script: String, title: String, profile p: HostProfile, prompter: ConnectionPrompter?) {
        guard !running else { return }
        output = ""; exit = nil; failure = nil; stopped = false; truncated = false
        self.title = title
        running = true
        started = Date(); finished = nil
        let buffer = OutputBuffer()
        let tok = CancelToken()
        token = tok
        Log.shared.info("ssh", "Running a command", ["profile": .sensitive(p.displayName), "command": .sensitive(title)])
        Task { @MainActor in
            let poll = Task { @MainActor in
                var seen = -1
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    let (text, gen, cut) = buffer.snapshot()
                    if gen != seen { seen = gen; self.output = text; self.truncated = cut }
                }
            }
            do {
                let target = try ConnectionTarget.from(p)
                let conn = try await ConnectionPool.shared.checkout(target, prompter: prompter)
                do {
                    let ex = try await conn.run(tok) { b, c in try b.execute(script, cancel: c) { buffer.append($0) } }
                    await ConnectionPool.shared.checkin(conn, healthy: true)
                    exit = ex
                    Log.shared.info("ssh", "Command finished", ["status": .plain(ex.status.map(String.init) ?? ex.signal ?? "?")])
                } catch {
                    // A stopped or broken command leaves the channel in an unknown state: never reuse it.
                    await ConnectionPool.shared.checkin(conn, healthy: false)
                    throw error
                }
            } catch {
                let f = error.asFTPError
                if case .cancelled = f { stopped = true } else {
                    failure = [f.title, f.detail].joined(separator: ": ")
                    Log.shared.warning("ssh", "Command failed", ["error": .plain(f.title)])
                }
            }
            poll.cancel()
            let (text, _, cut) = buffer.snapshot()
            output = text
            truncated = cut
            finished = Date()
            running = false
        }
    }

    func stop() { token?.cancel() }

    var statusText: String {
        let secs = started.map { (finished ?? Date()).timeIntervalSince($0) } ?? 0
        let t = secs < 10 ? String(format: "%.1f s", secs) : "\(Int(secs)) s"
        if running { return "Running…" }
        if stopped { return "Stopped after \(t). The connection was closed; a command that ignores that can keep running on the host." }
        if let failure { return failure }
        if let e = exit {
            if let s = e.signal { return "Killed by signal \(s) after \(t)" }
            return e.succeeded ? "Finished (exit 0) in \(t)" : "Exit status \(e.status ?? -1) after \(t)"
        }
        return ""
    }

    var statusIsBad: Bool { failure != nil || (exit.map { !$0.succeeded } ?? false) }
}

// MARK: - Tunnels

@MainActor @Observable
final class TunnelManager {
    static let shared = TunnelManager()

    enum Status: Equatable {
        case starting, up
        case failed(String)
    }

    private(set) var status: [UUID: Status] = [:]
    @ObservationIgnored private var processes: [UUID: Process] = [:]
    @ObservationIgnored private var stopping: Set<UUID> = []
    @ObservationIgnored private var owners: [UUID: UUID] = [:]

    func isRunning(_ id: UUID) -> Bool { processes[id] != nil }

    func activeCount(profile: UUID) -> Int {
        // Read `status` before filtering: with no tunnels the closure never runs, so a view
        // would otherwise not observe `status` and miss the first tunnel coming up.
        let current = status
        return owners.filter { $0.value == profile && current[$0.key] == .up }.count
    }

    var runningCount: Int { processes.count }

    /// Starts `t` with the system's ssh. `approved` skips Touch ID when a tab has just signed in.
    func start(_ t: SSHTunnel, profile p: HostProfile, prompter: ConnectionPrompter?, approved: Bool = false) async {
        guard processes[t.id] == nil, status[t.id] != .starting else { return }
        status[t.id] = .starting
        if t.kind != .remote && Self.portInUse(t.listenPort) {
            status[t.id] = .failed("Port \(t.listenPort) on this Mac is already in use.")
            return
        }
        if !approved, let prompter, !(await prompter.approveLogin(label: p.displayName, endpoint: "\(p.host):\(p.port)")) {
            status[t.id] = .failed("Not approved with Touch ID; nothing was sent.")
            return
        }
        var secret: String?
        if p.auth == .password || p.auth == .keyboardInteractive {
            secret = SessionSecrets.shared.secret(p.id, .password)
            if secret == nil {
                guard let a = await prompter?.askPassword(label: p.displayName, user: p.username, endpoint: "\(p.host):\(p.port)", retry: false) else {
                    status[t.id] = nil
                    return
                }
                secret = a.secret
                SessionSecrets.shared.remember(a.secret, p.id, .password)
                if a.remember { try? Keychain.set(a.secret, for: p.id, kind: .password) }
            }
        } else if p.auth == .publicKey {
            secret = SessionSecrets.shared.secret(p.id, .passphrase)
        }

        let args: [String]
        var askpassDir: URL?
        var env = ProcessInfo.processInfo.environment
        do {
            args = try SSHCommandLine.tunnelArguments(p, t, askpass: secret != nil)
            if let secret {
                let a = try SSHAskpass.prepare(secret)
                askpassDir = a.dir
                env.merge(a.environment) { _, new in new }
            }
        } catch {
            status[t.id] = .failed(error.asFTPError.detail)
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: SSHCommandLine.ssh)
        proc.arguments = args
        proc.environment = env
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        let err = Pipe()
        proc.standardError = err
        let collected = OutputBuffer(limit: 16_000)
        err.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { collected.append(d) }
        }
        let tunnel = t
        proc.terminationHandler = { pr in
            let code = pr.terminationStatus
            Task { @MainActor in
                // Let the last of stderr arrive before explaining.
                try? await Task.sleep(nanoseconds: 150_000_000)
                self.ended(tunnel, code: code, stderr: collected.snapshot().0, dir: askpassDir)
            }
        }
        do { try proc.run() } catch {
            status[t.id] = .failed("Couldn’t start ssh: \(error.localizedDescription)")
            if let askpassDir { try? FileManager.default.removeItem(at: askpassDir) }
            return
        }
        processes[t.id] = proc
        owners[t.id] = p.id
        Log.shared.info("tunnel", "Starting tunnel", ["profile": .sensitive(p.displayName), "kind": .plain(t.kind.rawValue),
                                                     "listen": .plain(String(t.listenPort))])

        // Up when the Mac port is bound by ssh; a host-side port has no such sign, so a few
        // seconds alive (ExitOnForwardFailure ends ssh if the host refuses) counts.
        let began = Date()
        while processes[t.id] === proc && proc.isRunning {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard processes[t.id] === proc, proc.isRunning else { break }
            let ready = t.kind == .remote ? Date().timeIntervalSince(began) > 4 : Self.portInUse(t.listenPort)
            if ready {
                status[t.id] = .up
                Log.shared.notice("tunnel", "Tunnel up", ["kind": .plain(t.kind.rawValue), "listen": .plain(String(t.listenPort))])
                break
            }
            if Date().timeIntervalSince(began) > 25 {
                status[t.id] = .failed("ssh did not open port \(t.listenPort) within 25 seconds.")
                stopping.insert(t.id)
                proc.terminate()
                break
            }
        }
        // The secret has been read (or was not needed): remove it either way.
        if let askpassDir { try? FileManager.default.removeItem(at: askpassDir) }
    }

    func stop(_ id: UUID) {
        guard let p = processes[id] else { status[id] = nil; return }
        stopping.insert(id)
        p.terminate()
    }

    func stopAll() {
        for (id, p) in processes { stopping.insert(id); p.terminate() }
    }

    func clearFailure(_ id: UUID) { if case .failed = status[id] { status[id] = nil } }

    private func ended(_ t: SSHTunnel, code: Int32, stderr: String, dir: URL?) {
        if let dir { try? FileManager.default.removeItem(at: dir) }
        processes[t.id] = nil
        owners[t.id] = nil
        if stopping.remove(t.id) != nil {
            if case .failed = status[t.id] {} else { status[t.id] = nil }
            Log.shared.info("tunnel", "Tunnel stopped", ["listen": .plain(String(t.listenPort))])
            return
        }
        let why = SSHCommandLine.explainFailure(stderr, tunnel: t)
        status[t.id] = .failed(why)
        Log.shared.warning("tunnel", "Tunnel ended", ["code": .plain(String(code)), "reason": .plain(why)])
    }

    /// True when something already holds 127.0.0.1:`port`. Binding, not connecting, so a
    /// forward that is already up is not sent a stray connection.
    nonisolated static func portInUse(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = in_port_t(UInt16(clamping: port).bigEndian)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        return rc != 0 && errno == EADDRINUSE
    }
}

// MARK: - SSH menu in the host header

struct SSHToolsMenu: View {
    @Environment(AppModel.self) private var app
    let ws: Workspace

    var body: some View {
        let p = ws.profile
        let active = p.map { TunnelManager.shared.activeCount(profile: $0.id) } ?? 0
        Menu {
            Button { app.openInTerminal(ws) } label: { Label("Open in Terminal", systemImage: "terminal") }
            Divider()
            if !(p?.scpOnly ?? false) {
                ForEach(p?.commands ?? []) { c in
                    Button { app.runSaved(c, in: ws) } label: { Label(c.displayName, systemImage: "play") }
                }
                Button { ws.sshSheet = .commands } label: { Label("Run Command…", systemImage: "chevron.left.forwardslash.chevron.right") }
                Divider()
            }
            Button { ws.sshSheet = .tunnels } label: {
                Label(active > 0 ? "Tunnels (\(active) running)…" : "Tunnels…", systemImage: "point.3.connected.trianglepath.dotted")
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "terminal")
                Text("SSH")
                if active > 0 {
                    Text("\(active)")
                        .font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 5).frame(height: 15)
                        .background(Capsule().fill(Color(red: 0.10, green: 0.50, blue: 0.22)))
                }
            }
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.25), lineWidth: 1))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        // A menu's label is drawn once; a new identity redraws it when the count changes.
        .id(active)
        .help(active > 0 ? "Terminal, commands and tunnels. \(active) tunnel\(active == 1 ? "" : "s") running." : "Open a terminal on this host, run a saved command, or manage tunnels.")
        .accessibilityLabel("SSH tools")
    }
}

// MARK: - Commands sheet

struct CommandsSheet: View {
    @Environment(AppModel.self) private var app
    let ws: Workspace
    @State private var runner = CommandRunner()
    @State private var selection: UUID?
    @State private var name = ""
    @State private var command = ""
    @State private var runInFolder = false

    private var profile: HostProfile? { ws.profile }
    private var saved: [SavedCommand] { profile?.commands ?? [] }
    private var draft: SavedCommand { SavedCommand(id: selection ?? UUID(), name: name, command: command, runInFolder: runInFolder) }
    private var folder: String? { ws.state.isConnected ? ws.remote.path : profile?.remoteStart }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            HStack(alignment: .top, spacing: 14) {
                list.frame(width: 220)
                editor
            }
            .padding(16)
            .frame(height: 250)
            Divider()
            outputBox.padding(16)
            Divider()
            footer
        }
        .frame(width: 780, height: 680)
        .onAppear {
            if let c = ws.pendingCommand {
                ws.pendingCommand = nil
                load(c)
                run()
            }
        }
        .onDisappear { if runner.running { runner.stop() } }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "chevron.left.forwardslash.chevron.right").font(.system(size: 24)).foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("Commands on \(profile?.displayName ?? "this host")").font(.title3.weight(.semibold))
                    if let env = profile?.environmentLabel, !env.isEmpty { EnvironmentBadge(text: env) }
                }
                Text("Each runs once, without a terminal, as \(profile?.username.isEmpty == false ? profile!.username : "your user"). For anything that asks questions (sudo with a password, top, an editor) use SSH → Open in Terminal.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Saved").font(.headline)
            List(selection: Binding(get: { selection }, set: { id in
                selection = id
                if let c = saved.first(where: { $0.id == id }) { load(c) }
            })) {
                ForEach(saved) { c in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(c.displayName).lineLimit(1)
                        Text(c.command.split(separator: "\n").first.map(String.init) ?? "")
                            .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    }
                    .tag(c.id)
                    .help(c.command)
                }
            }
            .listStyle(.bordered)
            .overlay { if saved.isEmpty { Text("None saved yet").foregroundStyle(.secondary) } }
            HStack(spacing: 8) {
                Button { selection = nil; name = ""; command = ""; runInFolder = false } label: { Label("New", systemImage: "plus") }
                Button(role: .destructive) { deleteSelected() } label: { Label("Delete", systemImage: "trash") }
                    .disabled(selection == nil)
            }
            .controlSize(.small)
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(selection == nil ? "New command" : "Edit command").font(.headline)
            TextField("Name", text: $name, prompt: Text(""))
                .housePlaceholder("Name (optional), e.g. Restart nginx", show: name.isEmpty, inset: 8)
                .textFieldStyle(.house)
            TextEditor(text: $command)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.3), lineWidth: 1))
                .overlay(alignment: .topLeading) {
                    if command.isEmpty {
                        Text("Command, e.g. sudo -n systemctl restart nginx").font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary).padding(.horizontal, 11).padding(.vertical, 6).allowsHitTesting(false)
                    }
                }
                .accessibilityLabel("Command")
            Toggle(isOn: $runInFolder) {
                Text("Run in the folder open on the host" + (folder.map { " (\($0))" } ?? ""))
                    .lineLimit(1).truncationMode(.middle)
            }
            .toggleStyle(.checkbox)
            HStack(spacing: 8) {
                if let e = command.isEmpty ? nil : draft.validationError() {
                    Text(e).font(.caption).foregroundStyle(.red)
                }
                Spacer()
                Button(selection == nil ? "Save" : "Save Changes") { saveDraft() }
                    .disabled(draft.validationError() != nil)
                Button { run() } label: { Label("Run", systemImage: "play.fill") }
                    .buttonStyle(.housePrimary)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(draft.validationError() != nil || runner.running || !(profile?.protocolKind.isSSH ?? false))
                    .help("Run it now (⌘↩)")
            }
        }
    }

    private var outputBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(runner.title.isEmpty ? "Output" : "Output: \(runner.title)").font(.headline).lineLimit(1).truncationMode(.tail)
                Spacer()
                if runner.running { ProgressView().controlSize(.small) }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    Text(runner.output.isEmpty ? (runner.running ? "Waiting for output…" : "Nothing yet.") : runner.output)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(runner.output.isEmpty ? Color(white: 0.7) : Color(white: 0.93))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                    Color.clear.frame(height: 1).id("end")
                }
                .onChange(of: runner.output) { proxy.scrollTo("end", anchor: .bottom) }
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(white: 0.11)))
            .frame(maxHeight: .infinity)
            if runner.truncated {
                Text("Only the first 1 MB of output is shown.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if !runner.statusText.isEmpty {
                Label(runner.statusText, systemImage: runner.running ? "hourglass" : runner.statusIsBad ? "exclamationmark.triangle.fill" : runner.stopped ? "stop.circle" : "checkmark.circle.fill")
                    .foregroundStyle(runner.statusIsBad ? Color.red : runner.running || runner.stopped ? Color.secondary : Color(red: 0.13, green: 0.55, blue: 0.25))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Copy Output") { copyToPasteboard(runner.output) }.disabled(runner.output.isEmpty)
            if runner.running {
                Button { runner.stop() } label: { Label("Stop", systemImage: "stop.fill") }
            }
            Button("Done") { ws.sshSheet = nil }.keyboardShortcut(.cancelAction)
        }
        .padding(14)
    }

    private func load(_ c: SavedCommand) {
        selection = saved.contains(where: { $0.id == c.id }) ? c.id : nil
        name = c.name
        command = c.command
        runInFolder = c.runInFolder
    }

    private func saveDraft() {
        guard let id = profile?.id, draft.validationError() == nil else { return }
        let d = draft
        app.updateSSHTools(of: id) { p in
            var list = p.commands ?? []
            if let i = list.firstIndex(where: { $0.id == d.id }) { list[i] = d } else { list.append(d) }
            p.commands = list
        }
        selection = d.id
    }

    private func deleteSelected() {
        guard let id = profile?.id, let sel = selection else { return }
        app.updateSSHTools(of: id) { $0.commands?.removeAll { $0.id == sel } }
        selection = nil; name = ""; command = ""; runInFolder = false
    }

    private func run() {
        guard let p = profile, draft.validationError() == nil else { return }
        let d = draft
        guard app.confirmCommand(d.displayName, on: p) else { return }
        runner.run(d.script(folder: folder), title: d.displayName, profile: p, prompter: app.prompter)
    }
}

// MARK: - Tunnels sheet

struct TunnelsSheet: View {
    @Environment(AppModel.self) private var app
    let ws: Workspace
    @State private var editing: SSHTunnel?
    @State private var isNew = false

    private var profile: HostProfile? { ws.profile }
    private var tunnels: [SSHTunnel] { profile?.tunnels ?? [] }
    private var manager: TunnelManager { TunnelManager.shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if tunnels.isEmpty && editing == nil {
                        Text("No tunnels yet. A tunnel reaches something the host can see (a database, an admin page) through this Mac's own port, or lets the host reach this Mac.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(tunnels) { t in row(t) }
                    if let e = editing { TunnelEditor(tunnel: e, isNew: isNew, save: save, cancel: { editing = nil }) }
                }
                .padding(16)
            }
            Divider()
            HStack {
                Button { isNew = true; editing = SSHTunnel(listenPort: suggestedPort) } label: { Label("Add Tunnel", systemImage: "plus") }
                    .disabled(editing != nil || profile == nil)
                Spacer()
                Button("Done") { ws.sshSheet = nil }.keyboardShortcut(.cancelAction)
            }
            .padding(14)
        }
        .frame(width: 700, height: 580)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "point.3.connected.trianglepath.dotted").font(.system(size: 24)).foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 4) {
                Text("Tunnels through \(profile?.displayName ?? "this host")").font(.title3.weight(.semibold))
                Text("Run by macOS’s own ssh, which checks the host key in ~/.ssh/known_hosts. Ports on this Mac listen on this Mac only. A tunnel keeps running after you disconnect the tab, until you stop it or quit Easy FTP.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private func row(_ t: SSHTunnel) -> some View {
        let st = manager.status[t.id]
        let running = manager.isRunning(t.id)
        return HStack(alignment: .top, spacing: 10) {
            Circle().fill(color(st)).frame(width: 10, height: 10).padding(.top, 5)
                .accessibilityLabel(label(st))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(t.displayName).font(.body.weight(.semibold)).lineLimit(1)
                    Text(label(st)).font(.caption).foregroundStyle(.secondary)
                    if t.startOnConnect { Text("starts on connect").font(.caption).foregroundStyle(.secondary) }
                }
                if !t.name.isEmpty { Text(t.summary).font(.caption.monospaced()).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                if case .failed(let why) = st {
                    Text(why).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if running {
                Button { manager.stop(t.id) } label: { Label("Stop", systemImage: "stop.fill").foregroundStyle(Color.primary) }
            } else {
                Button {
                    guard let p = profile else { return }
                    Task { await manager.start(t, profile: p, prompter: app.prompter) }
                } label: { Label("Start", systemImage: "play.fill") }
                .buttonStyle(.housePrimary)
                .disabled(st == .starting)
            }
            Button { isNew = false; editing = t } label: { Image(systemName: "pencil").foregroundStyle(Color.primary) }
                .help("Edit").accessibilityLabel("Edit \(t.displayName)")
                .disabled(running || editing != nil)
            Button { delete(t) } label: { Image(systemName: "trash").foregroundStyle(Color.primary) }
                .help("Delete").accessibilityLabel("Delete \(t.displayName)")
                .disabled(running)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.15), lineWidth: 1))
    }

    private func color(_ s: TunnelManager.Status?) -> Color {
        switch s {
        case .up: .green
        case .starting: .orange
        case .failed: .red
        case nil: Color.secondary.opacity(0.6)
        }
    }

    private func label(_ s: TunnelManager.Status?) -> String {
        switch s {
        case .up: "Running"
        case .starting: "Starting…"
        case .failed: "Stopped with a problem"
        case nil: "Off"
        }
    }

    /// The first free port from 8080 not used by this host's other tunnels.
    private var suggestedPort: Int {
        let used = Set(tunnels.map(\.listenPort))
        return (8080...8999).first { !used.contains($0) && !TunnelManager.portInUse($0) } ?? 8080
    }

    private func save(_ t: SSHTunnel) {
        guard let id = profile?.id else { return }
        app.updateSSHTools(of: id) { p in
            var list = p.tunnels ?? []
            if let i = list.firstIndex(where: { $0.id == t.id }) { list[i] = t } else { list.append(t) }
            p.tunnels = list
        }
        manager.clearFailure(t.id)
        editing = nil
    }

    private func delete(_ t: SSHTunnel) {
        guard let id = profile?.id else { return }
        manager.clearFailure(t.id)
        app.updateSSHTools(of: id) { $0.tunnels?.removeAll { $0.id == t.id } }
    }
}

private struct TunnelEditor: View {
    @State var tunnel: SSHTunnel
    let isNew: Bool
    let save: (SSHTunnel) -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(isNew ? "New tunnel" : "Edit tunnel").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Name").gridColumnAlignment(.trailing)
                    TextField("Name", text: $tunnel.name, prompt: Text(""))
                        .housePlaceholder("Optional, e.g. Postgres", show: tunnel.name.isEmpty, inset: 8)
                        .textFieldStyle(.house)
                }
                GridRow {
                    Text("Kind")
                    Picker("Kind", selection: $tunnel.kind) {
                        ForEach(SSHTunnel.Kind.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
                GridRow {
                    Text(tunnel.kind == .remote ? "Port on host" : "Port on this Mac")
                    portField($tunnel.listenPort, label: "Listening port")
                }
                if tunnel.kind != .socks {
                    GridRow {
                        Text("Forward to")
                        HStack(spacing: 6) {
                            TextField("Host", text: $tunnel.targetHost, prompt: Text(""))
                                .housePlaceholder("localhost", show: tunnel.targetHost.isEmpty, inset: 8)
                                .textFieldStyle(.house).frame(width: 240)
                                .accessibilityLabel("Destination host")
                            Text(":")
                            portField($tunnel.targetPort, label: "Destination port")
                        }
                    }
                }
            }
            Text(explanation).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("Start whenever a tab connects to this host", isOn: $tunnel.startOnConnect).toggleStyle(.checkbox)
            HStack {
                if let e = tunnel.validationError() { Text(e).font(.caption).foregroundStyle(.red) }
                Spacer()
                Button("Cancel", action: cancel)
                Button(isNew ? "Add" : "Save") { save(tunnel) }
                    .buttonStyle(.housePrimary)
                    .disabled(tunnel.validationError() != nil)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1))
    }

    private func portField(_ v: Binding<Int>, label: String) -> some View {
        TextField(label, value: v, format: .number.grouping(.never), prompt: Text(""))
            .textFieldStyle(.house).frame(width: 80)
            .accessibilityLabel(label)
    }

    private var explanation: String {
        let host = tunnel.targetHost.isEmpty ? "localhost" : tunnel.targetHost
        switch tunnel.kind {
        case .local:
            return "Connect to localhost:\(tunnel.listenPort) on this Mac to reach \(host):\(tunnel.targetPort) as the host sees it; for example a database that only listens on the server."
        case .remote:
            return "Programs on the host connect to localhost:\(tunnel.listenPort) there to reach \(host):\(tunnel.targetPort) as this Mac sees it; for example a web app running on this Mac."
        case .socks:
            return "Set a browser’s or app’s SOCKS proxy to localhost:\(tunnel.listenPort); its traffic then leaves from the host."
        }
    }
}
