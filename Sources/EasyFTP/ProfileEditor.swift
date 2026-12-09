import AppKit
import EasyFTPCore
import SwiftUI

struct ProfileEditor: View {
    @Environment(AppModel.self) private var app
    @State var profile: HostProfile
    let isNew: Bool
    @State private var password = ""
    @State private var savePassword = true
    @State private var hasStoredPassword = false
    @State private var error: String?
    private let aliases = SSHConfig().aliases

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                RoundedRectangle(cornerRadius: 3).fill(profile.color.color).frame(width: 6, height: 26)
                Text(isNew ? "New Host" : "Edit “\(profile.displayName)”").font(.title3.weight(.semibold))
                if let e = profile.environmentLabel, !e.isEmpty { EnvironmentBadge(text: e) }
                Spacer()
            }
            .padding(16)
            Divider()
            Form {
                Section("Connection") {
                    TextField("Label", text: $profile.label, prompt: Text("e.g. Production web"))
                    Picker("Protocol", selection: Binding(get: { profile.protocolKind }, set: { setProtocol($0) })) {
                        ForEach(ProtocolKind.allCases) { Text($0.name).tag($0) }
                    }
                    if profile.protocolKind.isSSH {
                        Picker("SSH config alias", selection: Binding(get: { profile.sshAlias ?? "" }, set: { profile.sshAlias = $0.isEmpty ? nil : $0 })) {
                            Text("None (enter host below)").tag("")
                            ForEach(aliases, id: \.self) { Text($0).tag($0) }
                        }
                        .help("Uses HostName, Port, User, IdentityFile and ProxyCommand from ~/.ssh/config. Host keys are still verified by Easy FTP.")
                        if let a = profile.sshAlias, let r = SSHConfig().resolve(a) {
                            LabeledContent("Resolves to") {
                                Text("\(r.user ?? NSUserName())@\(r.hostName):\(r.port ?? 22)\(r.proxyCommand != nil ? " via ProxyCommand" : "")")
                                    .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                    }
                    if profile.sshAlias?.isEmpty ?? true {
                        TextField("Host", text: $profile.host, prompt: Text("host.example.com"))
                        TextField("Port", value: $profile.port, format: .number.grouping(.never))
                    }
                    TextField("User name", text: $profile.username, prompt: Text(profile.sshAlias != nil ? "from alias" : (profile.protocolKind.isSSH ? NSUserName() : "required")))
                }
                Section("Sign-in") {
                    if profile.protocolKind.isSSH {
                        Picker("Method", selection: $profile.auth) {
                            ForEach(AuthMethod.allCases) { Text($0.name).tag($0) }
                        }
                    }
                    if !profile.protocolKind.isSSH || profile.auth == .password || profile.auth == .keyboardInteractive {
                        SecureField(hasStoredPassword ? "Password (saved — leave blank to keep)" : "Password", text: $password)
                        Toggle("Save password in Keychain", isOn: $savePassword)
                        if hasStoredPassword {
                            Button("Forget saved password") { Keychain.delete(profile.id); hasStoredPassword = false }
                        }
                    }
                    if profile.protocolKind.isSSH && profile.auth == .publicKey {
                        HStack {
                            TextField("Private key", text: Binding(get: { profile.keyPath ?? "" }, set: { profile.keyPath = $0.isEmpty ? nil : $0 }),
                                      prompt: Text(profile.sshAlias != nil ? "from alias, or ~/.ssh defaults" : "~/.ssh/id_ed25519"))
                                .font(.body.monospaced())
                            Button("Choose…") { chooseKey() }
                        }
                        Text("Easy FTP stores the key's location only. If it has a passphrase you'll be asked, and can save it in the Keychain.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if profile.protocolKind.isSSH && profile.auth == .agent {
                        Text("Uses the keys loaded in your SSH agent (ssh-add -l).").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if profile.protocolKind == .scp {
                    Section("SCP") {
                        Toggle("Server has no SFTP (SCP only)", isOn: $profile.scpOnly)
                        Text(profile.scpOnly
                             ? "Copies single files with legacy SCP to and from typed paths. No listing, no folders, no resume, no safe replace."
                             : "Copies with legacy SCP; browsing, renames and the safe-replace step use the same host's SFTP.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if profile.protocolKind == .ftp {
                    Section {
                        Label("Your password and files cross the network unencrypted and can be read by anyone on the path.", systemImage: "lock.open.fill")
                            .foregroundStyle(.orange)
                        Toggle("I understand; allow unencrypted FTP for this host", isOn: $profile.plainFTPAcknowledged)
                    } header: { Text("Unencrypted FTP") }
                }
                if profile.protocolKind == .ftpsExplicit || profile.protocolKind == .ftpsImplicit {
                    Section("Certificates") {
                        HStack {
                            TextField("Extra CA certificate (optional)", text: Binding(get: { profile.customCAPath ?? "" }, set: { profile.customCAPath = $0.isEmpty ? nil : $0 }))
                                .font(.body.monospaced())
                            Button("Choose…") { chooseCA() }
                        }
                        Text("For servers signed by a private CA. The certificate chain and host name are always checked; invalid, expired and self-signed certificates are refused, with no fallback to plain FTP.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Workspace") {
                    LabeledContent("Colour") {
                        HStack(spacing: 6) {
                            ForEach(WorkspaceColor.allCases) { c in
                                Button { profile.color = c } label: {
                                    Circle().fill(c == .none ? Color.clear : c.color).frame(width: 18, height: 18)
                                        .overlay(Circle().strokeBorder(c == .none ? Color.secondary : Color.clear, style: StrokeStyle(lineWidth: 1, dash: [2])))
                                        .overlay(Circle().strokeBorder(Color.primary, lineWidth: profile.color == c ? 2 : 0).padding(-3))
                                }
                                .buttonStyle(.plain).help(c.name).accessibilityLabel("Colour \(c.name)")
                            }
                        }
                    }
                    TextField("Environment label", text: Binding(get: { profile.environmentLabel ?? "" }, set: { profile.environmentLabel = $0.isEmpty ? nil : String($0.prefix(12)).uppercased() }),
                              prompt: Text("e.g. PROD, STAGING"))
                    HStack {
                        TextField("Mac start folder", text: Binding(get: { profile.localStart ?? "" }, set: { profile.localStart = $0.isEmpty ? nil : $0 }), prompt: Text("current folder"))
                        Button("Choose…") { chooseLocalStart() }
                    }
                    TextField("Host start folder", text: Binding(get: { profile.remoteStart ?? "" }, set: { profile.remoteStart = $0.isEmpty ? nil : $0 }), prompt: Text("home folder"))
                    Toggle("Linked navigation", isOn: $profile.linkedNavigation)
                        .help("Easy FTP 1's directory synchronisation: moving into a sub-folder on one side follows on the other.")
                    TextField("Notes", text: $profile.notes, axis: .vertical).lineLimit(1...3)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if let error { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout).lineLimit(2) }
                Spacer()
                Button("Cancel") { app.editingProfile = nil }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Save & Connect" : "Save") { save() }.keyboardShortcut(.defaultAction).buttonStyle(.housePrimary)
            }
            .padding(14)
        }
        .frame(width: 560, height: 680)
        .onAppear { hasStoredPassword = Keychain.get(profile.id, kind: .password) != nil }
    }

    private func setProtocol(_ k: ProtocolKind) {
        let wasDefault = profile.port == profile.protocolKind.defaultPort
        profile.protocolKind = k
        if wasDefault { profile.port = k.defaultPort }
        if !k.isSSH { profile.auth = .password; profile.sshAlias = nil }
    }

    private func save() {
        if let e = profile.validationError() { error = e; return }
        if profile.label.isEmpty { profile.label = profile.sshAlias ?? profile.host }
        if !password.isEmpty {
            if savePassword {
                do { try Keychain.set(password, for: profile.id, kind: .password) } catch { self.error = error.localizedDescription; return }
            } else {
                SessionSecrets.shared.forget(profile.id)
            }
        }
        app.save(profile)
        app.editingProfile = nil
        if isNew, let ws = app.selected, !ws.state.isConnected { ws.connect(profile, app: app) }
    }

    private func chooseKey() {
        let p = NSOpenPanel()
        p.showsHiddenFiles = true
        p.directoryURL = URL(fileURLWithPath: NSHomeDirectory() + "/.ssh")
        p.message = "Choose your private key (not the .pub file)"
        if p.runModal() == .OK, let u = p.url {
            if u.pathExtension == "pub" { error = "That is the public half. Choose the file without .pub."; return }
            profile.keyPath = u.path
        }
    }

    private func chooseCA() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.x509Certificate, .data]
        if p.runModal() == .OK, let u = p.url { profile.customCAPath = u.path }
    }

    private func chooseLocalStart() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        if p.runModal() == .OK, let u = p.url { profile.localStart = u.path }
    }
}
