import AppKit
import EasyFTPCore
import SwiftUI

struct AboutView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow
    @State private var showNotices = false

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 96, height: 96).shadow(radius: 6, y: 3)
            VStack(spacing: 3) {
                Text("CloudScale Easy FTP").font(.system(size: 22, weight: .bold, design: .rounded))
                Text("Version \(Updater.currentVersion) (\(Updater.currentBuild))").foregroundStyle(.secondary).textSelection(.enabled)
            }
            Text("Two panes, always: your Mac on the left, your host on the right. SFTP, SCP, FTPS and — only if you insist — FTP.")
                .multilineTextAlignment(.center).font(.callout)
                .fixedSize(horizontal: false, vertical: true).frame(width: 380)
            if ShareApp.available {
                Button { ShareApp.show() } label: {
                    Label("Share with a Friend…", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.housePrimary)
                .help("Send an install message by Messages, Mail, WhatsApp, AirDrop and more")
            }

            UpdateBox()

            GroupBox {
                VStack(alignment: .leading, spacing: 4) {
                    row("SSH", "libssh2 \(SSHLibrary.version) with OpenSSL (static)")
                    row("FTP/FTPS", CurlLibrary.version.components(separatedBy: " ").first ?? "libcurl")
                    row("TLS", CurlLibrary.tlsBackend + " · system trust store")
                    row("Host keys", "\(TrustStore.shared.all.count) trusted (SHA-256 pinned)")
                    row("Logs", Log.directory.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: 420)

            HStack {
                Button("Release Notes") { NSWorkspace.shared.open(Updater.releasesPage) }
                Button("Show Log") { openWindow(id: "logs") }
                Button("Share Diagnostics…") { Diagnostics.share(includeSensitive: false, from: nil) }
                Button("Notices") { showNotices.toggle() }
            }
            .controlSize(.small)
            if showNotices {
                ScrollView {
                    Text(notices).font(.caption2.monospaced()).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                .frame(width: 420, height: 120)
            }
            HStack(spacing: 18) {
                Link("The story behind it", destination: URL(string: "https://andrewbaker.ninja/2026/12/09/cloudscale-easy-ftp-free-native-mac-sftp-ftps-client/")!)
                Link("GitHub", destination: URL(string: "https://github.com/andrewbakercloudscale/easy-ftp-mac")!)
                Link("andrewbaker.ninja", destination: URL(string: "https://andrewbaker.ninja/")!)
            }
            .buttonStyle(.link)
            .font(.caption)
            Text("By Andrew Baker. No telemetry. Passwords live in your Keychain.\n© 2026 CloudScale Consulting")
                .font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true).frame(width: 420)
        }
        .padding(26)
        .frame(width: 480)
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(k).fontWeight(.semibold).frame(width: 70, alignment: .leading)
            Text(v).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(2)
        }
    }

    private var notices: String {
        """
        Third-party software:
        • libssh2 — BSD 3-clause licence. Copyright © 2004–2024 the libssh2 contributors.
        • OpenSSL — Apache License 2.0. Copyright © 1998–2025 The OpenSSL Project Authors.
        • libcurl (macOS system library) — curl licence (MIT-style). Copyright © 1996–2024 Daniel Stenberg.
        Full licence texts ship in the app bundle under Contents/Resources/Licenses.
        """
    }
}

struct UpdateBox: View {
    @Environment(AppModel.self) private var app
    @AppStorage(Pref.autoUpdate) private var autoUpdate = true

    var body: some View {
        VStack(spacing: 8) {
            switch app.updateStatus {
            case .available(let r):
                Text("Version \(r.version) is available").font(.headline)
                if !r.notes.isEmpty { ScrollView { Text(r.notes).font(.caption).frame(maxWidth: .infinity, alignment: .leading) }.frame(height: 70) }
                if app.updateBusy { ProgressView(value: app.updateProgress).frame(width: 220) }
                Button(r.zip == nil ? "Open Release Page" : "Install and Restart") {
                    if r.zip == nil { NSWorkspace.shared.open(r.page ?? Updater.releasesPage) } else { app.installUpdate(r) }
                }
                .disabled(app.updateBusy)
                .keyboardShortcut(.defaultAction).buttonStyle(.housePrimary)
            case .upToDate:
                Label("Up to date", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
            case .noReleases:
                Label("No releases published yet", systemImage: "shippingbox").foregroundStyle(.secondary)
            case .failed(let m):
                Label(m, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.caption)
            case nil:
                EmptyView()
            }
            HStack {
                Button(app.updateBusy ? "Checking…" : "Check for Updates") { app.checkForUpdates(userInitiated: true) }.disabled(app.updateBusy)
                Toggle("Check automatically", isOn: $autoUpdate).toggleStyle(.checkbox)
            }
            .controlSize(.small)
            Text("Source: \(Updater.source.title)").font(.caption).foregroundStyle(.secondary)
        }
    }
}
