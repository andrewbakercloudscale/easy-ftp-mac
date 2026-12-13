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
    private let awsConfig = AWSConfig()
    @State private var awsSignedIn = false

    private var usesAWSProfile: Bool { profile.protocolKind == .s3 && profile.awsProfile != nil }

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
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    EditorSection("Connection", symbol: "network") {
                        EditorRow("Label") { TextField("", text: $profile.label, prompt: Text("e.g. Production web")).textFieldStyle(.house) }
                        EditorRow("Protocol") {
                            Picker("", selection: Binding(get: { profile.protocolKind }, set: { setProtocol($0) })) {
                                ForEach(ProtocolKind.allCases) { Text($0.name).tag($0) }
                            }
                            .labelsHidden().controlSize(.large).fixedSize()
                        }
                        if profile.protocolKind.isSSH {
                            EditorRow("SSH alias", hint: "Uses HostName, Port, User, IdentityFile and ProxyCommand from ~/.ssh/config. Host keys are still verified by Easy FTP.") {
                                VStack(alignment: .leading, spacing: 4) {
                                    Picker("", selection: Binding(get: { profile.sshAlias ?? "" }, set: { profile.sshAlias = $0.isEmpty ? nil : $0 })) {
                                        Text("None (enter host below)").tag("")
                                        ForEach(aliases, id: \.self) { Text($0).tag($0) }
                                    }
                                    .labelsHidden().controlSize(.large).fixedSize()
                                    if let a = profile.sshAlias, let r = SSHConfig().resolve(a) {
                                        Text("\(r.user ?? NSUserName())@\(r.hostName):\(r.port ?? 22)\(r.proxyCommand != nil ? " via ProxyCommand" : "")")
                                            .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                                    }
                                }
                            }
                        }
                        if profile.sshAlias?.isEmpty ?? true {
                            EditorRow("Host") {
                                HStack(spacing: 10) {
                                    TextField("", text: $profile.host, prompt: Text(usesAWSProfile ? "AWS S3 in the profile's region" : hostPrompt)).textFieldStyle(.house)
                                    Text("Port").foregroundStyle(.secondary)
                                    TextField("", value: $profile.port, format: .number.grouping(.never)).textFieldStyle(.house).frame(width: 70)
                                }
                            }
                        }
                        if !usesAWSProfile {
                            EditorRow(profile.protocolKind == .s3 ? "Access key ID" : "User name") {
                                TextField("", text: $profile.username, prompt: Text(profile.sshAlias != nil ? "from alias" : (profile.protocolKind.isSSH ? NSUserName() : "required"))).textFieldStyle(.house)
                            }
                        }
                    }
                    EditorSection("Sign-in", symbol: "key.fill") {
                        if profile.protocolKind == .s3 {
                            EditorRow("Method") {
                                Picker("", selection: Binding(get: { usesAWSProfile }, set: { profile.awsProfile = $0 ? (awsConfig.profileNames.first ?? "") : nil })) {
                                    Text("Access key and secret").tag(false)
                                    Text("AWS profile (SSO)").tag(true)
                                }
                                .labelsHidden().controlSize(.large).fixedSize()
                            }
                        }
                        if usesAWSProfile { awsProfileRows }
                        if profile.protocolKind.isSSH {
                            EditorRow("Method") {
                                Picker("", selection: $profile.auth) { ForEach(AuthMethod.allCases) { Text($0.name).tag($0) } }
                                    .labelsHidden().controlSize(.large).fixedSize()
                            }
                        }
                        if !usesAWSProfile && (!profile.protocolKind.isSSH || profile.auth == .password || profile.auth == .keyboardInteractive) {
                            EditorRow(profile.protocolKind == .s3 ? "Secret key" : "Password") {
                                VStack(alignment: .leading, spacing: 6) {
                                    SecureField("", text: $password, prompt: Text(hasStoredPassword ? "Saved — leave blank to keep" : (profile.protocolKind == .s3 ? "Secret access key" : "Password"))).textFieldStyle(.house)
                                    HStack {
                                        Toggle("Save in Keychain", isOn: $savePassword).toggleStyle(.checkbox)
                                        Spacer()
                                        if hasStoredPassword { Button("Forget Saved Password") { Keychain.delete(profile.id); hasStoredPassword = false }.controlSize(.small) }
                                    }
                                }
                            }
                        }
                        if profile.protocolKind.isSSH && profile.auth == .publicKey {
                            EditorRow("Private key", hint: "Easy FTP stores the key's location only. If it has a passphrase you'll be asked, and can save it in the Keychain.") {
                                HStack {
                                    TextField("", text: Binding(get: { profile.keyPath ?? "" }, set: { profile.keyPath = $0.isEmpty ? nil : $0 }),
                                              prompt: Text(profile.sshAlias != nil ? "from alias, or ~/.ssh defaults" : "~/.ssh/id_ed25519"))
                                        .textFieldStyle(.house).font(.callout.monospaced()).truncationMode(.head)
                                    Button("Choose…") { chooseKey() }
                                }
                            }
                        }
                        if profile.protocolKind.isSSH && profile.auth == .agent {
                            EditorNote("Uses the keys loaded in your SSH agent (ssh-add -l).")
                        }
                    }
                    if profile.protocolKind == .scp {
                        EditorSection("SCP", symbol: "arrow.left.arrow.right") {
                            Toggle("Server has no SFTP (SCP only)", isOn: $profile.scpOnly).toggleStyle(.checkbox)
                            EditorNote(profile.scpOnly
                                 ? "Copies single files with legacy SCP to and from typed paths. No listing, no folders, no resume, no safe replace."
                                 : "Copies with legacy SCP; browsing, renames and the safe-replace step use the same host's SFTP.")
                        }
                    }
                    if profile.protocolKind == .ftp {
                        EditorSection("Unencrypted FTP", symbol: "lock.open.fill", tint: .orange) {
                            Text("Your password and files cross the network unencrypted and can be read by anyone on the path.")
                                .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                            Toggle("I understand; allow unencrypted FTP for this host", isOn: $profile.plainFTPAcknowledged).toggleStyle(.checkbox)
                        }
                    }
                    if profile.protocolKind == .s3 {
                        EditorSection("S3", symbol: "shippingbox.fill") {
                            EditorRow("Region", hint: "The bucket's region, used to sign requests. Left empty it is read from the endpoint (s3.eu-west-1.amazonaws.com, s3.us-west-004.backblazeb2.com), \"auto\" for Cloudflare R2, else us-east-1.") {
                                TextField("", text: Binding(get: { profile.region ?? "" }, set: { profile.region = $0.isEmpty ? nil : $0.lowercased() }),
                                          prompt: Text(S3Region.guess(host: profile.host))).textFieldStyle(.house).frame(maxWidth: 220)
                            }
                            EditorNote("The top level lists your buckets; folders inside are key prefixes. A key limited to one bucket: set Host folder below to /bucket-name. Uploads appear only when complete, so no temporary names are needed.")
                        }
                    }
                    if profile.protocolKind == .webdav {
                        EditorSection("WebDAV", symbol: "globe") {
                            EditorNote("HTTPS only. Set Host folder below to the service's WebDAV path, for example /remote.php/dav/files/USER for Nextcloud, or /dav for many NAS boxes.")
                        }
                    }
                    if profile.protocolKind == .ftpsExplicit || profile.protocolKind == .ftpsImplicit || profile.protocolKind.isCloud {
                        EditorSection("Certificates", symbol: "checkmark.seal.fill") {
                            EditorRow("Extra CA", hint: "For servers signed by a private CA. The chain and host name are always checked; invalid, expired and self-signed certificates are refused, with no fallback to plain FTP.") {
                                HStack {
                                    TextField("", text: Binding(get: { profile.customCAPath ?? "" }, set: { profile.customCAPath = $0.isEmpty ? nil : $0 }), prompt: Text("optional"))
                                        .textFieldStyle(.house).font(.callout.monospaced()).truncationMode(.head)
                                    Button("Choose…") { chooseCA() }
                                }
                            }
                        }
                    }
                    EditorSection("Workspace", symbol: "paintpalette.fill") {
                        EditorRow("Colour", top: true) {
                            LazyVGrid(columns: Array(repeating: GridItem(.fixed(22), spacing: 6), count: 14), alignment: .leading, spacing: 8) {
                                ForEach(WorkspaceColor.allCases) { c in
                                    Button { profile.color = c } label: {
                                        Circle().fill(c == .none ? Color.clear : c.color).frame(width: 20, height: 20)
                                            .overlay(Circle().strokeBorder(c == .none ? Color.secondary : Color.clear, style: StrokeStyle(lineWidth: 1, dash: [2])))
                                            .overlay(Circle().strokeBorder(Color.primary, lineWidth: profile.color == c ? 2 : 0).padding(-3))
                                            .contentShape(Circle())
                                    }
                                    .buttonStyle(.plain).help(c.name).accessibilityLabel("Colour \(c.name)")
                                }
                            }
                        }
                        EditorRow("Tag", hint: "Shown on the tab and host tile; hosts can be grouped by tag. A PROD tag asks before every connect.") {
                            TextField("", text: Binding(get: { profile.environmentLabel ?? "" }, set: { profile.environmentLabel = $0.isEmpty ? nil : String($0.prefix(12)).uppercased() }),
                                      prompt: Text("e.g. PROD, UAT, QA, TEST")).textFieldStyle(.house).frame(maxWidth: 220)
                        }
                        EditorRow("Mac folder") {
                            HStack {
                                TextField("", text: Binding(get: { profile.localStart ?? "" }, set: { profile.localStart = $0.isEmpty ? nil : $0 }), prompt: Text("current folder"))
                                    .textFieldStyle(.house).truncationMode(.head)
                                Button("Choose…") { chooseLocalStart() }
                            }
                        }
                        EditorRow("Host folder") {
                            TextField("", text: Binding(get: { profile.remoteStart ?? "" }, set: { profile.remoteStart = $0.isEmpty ? nil : $0 }), prompt: Text("home folder")).textFieldStyle(.house)
                        }
                        EditorRow("Folder Sync", hint: "New tabs on this host start with Folder Sync on: open a folder on one side and the other side opens the same folder, below the start folders. Each tab can turn it on or off.") {
                            Toggle("Folder Sync on by default", isOn: $profile.linkedNavigation).toggleStyle(.checkbox)
                        }
                        EditorRow("Notes") {
                            TextField("", text: $profile.notes, prompt: Text("optional"), axis: .vertical).lineLimit(2...4).textFieldStyle(.house)
                        }
                    }
                }
                .padding(20)
            }
            .background(Color(nsColor: .windowBackgroundColor))
            Divider()
            HStack {
                if let error { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout).lineLimit(2) }
                Spacer()
                Button("Cancel") { app.editingProfile = nil }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Save & Connect" : "Save") { save() }.keyboardShortcut(.defaultAction).buttonStyle(.housePrimary)
            }
            .padding(14)
        }
        .frame(width: 620, height: 720)
        .onAppear {
            hasStoredPassword = Keychain.get(profile.id, kind: .password) != nil
            if let a = profile.awsProfile { awsSignedIn = AWSAuth.shared.hasOwnSignIn(profile: a) }
        }
    }

    private var hostPrompt: String {
        switch profile.protocolKind {
        case .s3: return "s3.eu-west-1.amazonaws.com"
        case .webdav: return "cloud.example.com"
        default: return "host.example.com"
        }
    }

    private func setProtocol(_ k: ProtocolKind) {
        let wasDefault = profile.port == profile.protocolKind.defaultPort
        profile.protocolKind = k
        if wasDefault { profile.port = k.defaultPort }
        if !k.isSSH { profile.auth = .password; profile.sshAlias = nil }
        if k != .s3 { profile.awsProfile = nil }
    }

    /// The AWS profile picker and what that profile signs in with.
    @ViewBuilder private var awsProfileRows: some View {
        let names = awsConfig.profileNames
        EditorRow("AWS profile", hint: "From ~/.aws/config. IAM Identity Center (SSO) profiles open AWS's sign-in page in your browser when needed; credential_process and access keys in ~/.aws/credentials work too.") {
            VStack(alignment: .leading, spacing: 6) {
                if names.isEmpty {
                    Text("No profiles in ~/.aws/config. Add one with: aws configure sso").font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Picker("", selection: Binding(get: { profile.awsProfile ?? "" }, set: { profile.awsProfile = $0; awsSignedIn = AWSAuth.shared.hasOwnSignIn(profile: $0) })) {
                        if !(names.contains(profile.awsProfile ?? "")) { Text("Choose…").tag(profile.awsProfile ?? "") }
                        ForEach(names, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden().controlSize(.large).fixedSize()
                }
                if let name = profile.awsProfile, let p = awsConfig.profile(name) {
                    Text(Self.describe(p)).font(.caption.monospaced()).foregroundStyle(p.isUsable ? Color.secondary : Color.orange)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if awsSignedIn {
                        Button("Sign Out of AWS") { AWSAuth.shared.signOut(profile: name); awsSignedIn = false }.controlSize(.small)
                    }
                }
            }
        }
    }

    private static func describe(_ p: AWSConfig.Profile) -> String {
        let region = p.region.map { ", region \($0)" } ?? ""
        switch p.source {
        case .sso(let s): return "SSO \(s.startURL)\naccount \(s.accountID), role \(s.roleName)\(region)"
        case .process: return "credential_process\(region)"
        case .keys(let k): return "access key \(k.accessKeyID.prefix(4))…\(k.accessKeyID.suffix(4))\(region)"
        case .unsupported(let why): return why
        }
    }

    private func save() {
        // An AWS profile needs no typed endpoint: AWS S3 in the profile's region.
        if usesAWSProfile && profile.host.trimmingCharacters(in: .whitespaces).isEmpty, let name = profile.awsProfile {
            profile.host = "s3.\(awsConfig.profile(name)?.region ?? "us-east-1").amazonaws.com"
        }
        if let e = profile.validationError() { error = e; return }
        if profile.label.isEmpty { profile.label = profile.sshAlias ?? profile.host }
        if usesAWSProfile { profile.username = "" }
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

/// One card of the host editor: a titled group with a quiet background and a hairline.
private struct EditorSection<Content: View>: View {
    let title: String
    let symbol: String
    var tint: Color = .accentColor
    @ViewBuilder var content: Content
    init(_ title: String, symbol: String, tint: Color = .accentColor, @ViewBuilder content: () -> Content) {
        self.title = title; self.symbol = symbol; self.tint = tint; self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: symbol).font(.headline).foregroundStyle(.primary)
                .labelStyle(TintedIconLabel(tint: tint))
            VStack(alignment: .leading, spacing: 12) { content }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.18)))
        }
    }
}

private struct TintedIconLabel: LabelStyle {
    let tint: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 7) { configuration.icon.foregroundStyle(tint).font(.callout); configuration.title }
    }
}

/// A label column (fixed width, top-aligned) beside its control, with an optional hint under it.
private struct EditorRow<Content: View>: View {
    let label: String
    var hint: String?
    var top = false
    @ViewBuilder var content: Content
    init(_ label: String, hint: String? = nil, top: Bool = false, @ViewBuilder content: () -> Content) {
        self.label = label; self.hint = hint; self.top = top; self.content = content()
    }
    var body: some View {
        HStack(alignment: top ? .center : .firstTextBaseline, spacing: 12) {
            Text(label).foregroundStyle(.secondary).frame(width: 96, alignment: .trailing)
            VStack(alignment: .leading, spacing: 4) {
                content
                if let hint { Text(hint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct EditorNote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
}
