import AppKit
import EasyFTPCore
import Network
import SwiftUI

/// Every macOS permission Easy FTP can use, gathered on one screen with one "Grant All"
/// button. macOS shows each prompt itself; the app can only ask, never grant. Nothing here is
/// asked for at launch: only when the person presses a button.
@MainActor @Observable
final class Permissions {
    static let shared = Permissions()

    enum State: Equatable { case unknown, granted, denied, checking }

    struct Item: Identifiable {
        let id: String
        let title: String
        let why: String
        let symbol: String
        let optional: Bool
        let settingsPane: String
    }

    let items: [Item] = [
        Item(id: "desktop", title: "Desktop folder", why: "Browse and transfer files on your Desktop.", symbol: "menubar.dock.rectangle", optional: false, settingsPane: "Privacy_FilesAndFolders"),
        Item(id: "documents", title: "Documents folder", why: "Browse and transfer files in Documents.", symbol: "doc.on.doc", optional: false, settingsPane: "Privacy_FilesAndFolders"),
        Item(id: "downloads", title: "Downloads folder", why: "Save downloads to, and upload from, Downloads.", symbol: "arrow.down.circle", optional: false, settingsPane: "Privacy_FilesAndFolders"),
        Item(id: "localNetwork", title: "Local network", why: "Reach hosts on your own network, like a Raspberry Pi or NAS at home or in the office.", symbol: "network", optional: false, settingsPane: "Privacy_LocalNetwork"),
        Item(id: "fullDisk", title: "Full Disk Access", why: "Lets the Mac pane open every folder, including other apps' data, without asking folder by folder.", symbol: "internaldrive", optional: true, settingsPane: "Privacy_AllFiles"),
    ]

    private(set) var state: [String: State] = [:]
    private var browser: NWBrowser?

    private init() { refresh() }

    var missingRequired: Int { items.filter { !$0.optional && state[$0.id] != .granted }.count }

    private func asked(_ id: String) -> Bool { UserDefaults.standard.bool(forKey: "perm.asked.\(id)") }
    private func markAsked(_ id: String) { UserDefaults.standard.set(true, forKey: "perm.asked.\(id)") }

    private func folder(_ id: String) -> URL? {
        switch id {
        case "desktop": FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        case "documents": FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        case "downloads": FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        default: nil
        }
    }

    /// Re-reads what can be read without causing a prompt: folders already answered, Full Disk
    /// Access (never prompts) and the remembered local-network answer.
    func refresh() {
        for i in items {
            switch i.id {
            case "fullDisk": state[i.id] = hasFullDiskAccess() ? .granted : .denied
            case "localNetwork": state[i.id] = asked(i.id) ? (UserDefaults.standard.bool(forKey: "perm.localNetwork.ok") ? .granted : .denied) : .unknown
            default:
                if hasFullDiskAccess() { state[i.id] = .granted }
                else if asked(i.id), let u = folder(i.id) { state[i.id] = canList(u) ? .granted : .denied }
                else { state[i.id] = .unknown }
            }
        }
    }

    /// Asks for everything not yet granted, one macOS prompt at a time.
    func grantAll() {
        Log.shared.info("permissions", "Grant all requested")
        for i in items where !i.optional && state[i.id] != .granted { request(i) }
    }

    func request(_ i: Item) {
        switch i.id {
        case "fullDisk":
            openSettings(i)
        case "localNetwork":
            requestLocalNetwork()
        default:
            guard let u = folder(i.id) else { return }
            let had = asked(i.id)
            markAsked(i.id)
            let ok = canList(u) // the first touch shows the macOS prompt
            state[i.id] = ok ? .granted : .denied
            Log.shared.info("permissions", ok ? "Folder access granted" : "Folder access denied", ["folder": .plain(i.id)])
            if !ok && had { openSettings(i) } // macOS asks only once; after that it's Settings
        }
    }

    func openSettings(_ i: Item) {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(i.settingsPane)") { NSWorkspace.shared.open(u) }
    }

    private func canList(_ u: URL) -> Bool { (try? FileManager.default.contentsOfDirectory(atPath: u.path)) != nil }

    private func hasFullDiskAccess() -> Bool {
        // A folder only Full Disk Access opens; reading it never prompts.
        let probe = NSHomeDirectory() + "/Library/Containers/com.apple.stocks"
        let fallback = NSHomeDirectory() + "/Library/Safari"
        let path = FileManager.default.fileExists(atPath: probe) ? probe : fallback
        return (try? FileManager.default.contentsOfDirectory(atPath: path)) != nil
    }

    /// macOS shows the local-network prompt the first time the app looks for something on the
    /// LAN. A short Bonjour browse for SSH servers does that, and reports the answer.
    private func requestLocalNetwork() {
        markAsked("localNetwork")
        state["localNetwork"] = .checking
        browser?.cancel()
        let b = NWBrowser(for: .bonjour(type: "_ssh._tcp", domain: nil), using: .tcp)
        browser = b
        b.stateUpdateHandler = { [weak self] st in
            Task { @MainActor in
                guard let self else { return }
                switch st {
                case .ready: self.finishLocalNetwork(true)
                case .waiting(let e), .failed(let e):
                    if case .dns(let code) = e, code == -65570 { self.finishLocalNetwork(false) } // kDNSServiceErr_PolicyDenied
                default: break
                }
            }
        }
        b.browseResultsChangedHandler = { [weak self] results, _ in
            if !results.isEmpty { Task { @MainActor in self?.finishLocalNetwork(true) } }
        }
        b.start(queue: .main)
        // If nothing says otherwise in a while, the person has not answered yet.
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.state["localNetwork"] == .checking else { return }
            self.finishLocalNetwork(true)
        }
    }

    private func finishLocalNetwork(_ ok: Bool) {
        guard state["localNetwork"] == .checking || state["localNetwork"] == .unknown else { return }
        // The browse was only to raise the prompt; leaving it running keeps it busy all session.
        browser?.cancel()
        browser = nil
        UserDefaults.standard.set(ok, forKey: "perm.localNetwork.ok")
        state["localNetwork"] = ok ? .granted : .denied
        Log.shared.info("permissions", ok ? "Local network allowed" : "Local network denied")
    }
}

/// The "Grant Permissions" button on the home screen, with how many are still needed.
struct PermissionsButton: View {
    @Environment(AppModel.self) private var app
    @State private var perms = Permissions.shared
    var body: some View {
        Button { perms.refresh(); app.showingPermissions = true } label: {
            Label(perms.missingRequired == 0 ? "Permissions" : "Grant Permissions (\(perms.missingRequired))",
                  systemImage: perms.missingRequired == 0 ? "checkmark.shield" : "lock.shield")
        }
        .controlSize(.large)
        .help("See and grant every macOS permission Easy FTP uses, in one place")
    }
}

struct PermissionsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var perms = Permissions.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "lock.shield.fill").font(.system(size: 26)).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Permissions").font(.title3.weight(.semibold))
                    Text("macOS asks for each one; Easy FTP never gets more than you allow.").font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(18)
            Divider()
            VStack(spacing: 10) {
                ForEach(perms.items) { i in row(i) }
            }
            .padding(18)
            Divider()
            HStack {
                Button("Open Privacy Settings") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy")!) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Grant All") { perms.grantAll() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.housePrimary)
                    .disabled(perms.missingRequired == 0)
            }
            .padding(14)
        }
        .frame(width: 560)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in perms.refresh() }
    }

    private func row(_ i: Permissions.Item) -> some View {
        let st = perms.state[i.id] ?? .unknown
        return HStack(alignment: .center, spacing: 12) {
            Image(systemName: i.symbol).font(.system(size: 16)).foregroundStyle(Color.accentColor).frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(i.title).font(.body.weight(.semibold))
                    if i.optional { Text("OPTIONAL").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1).overlay(Capsule().strokeBorder(Color.secondary.opacity(0.5))) }
                }
                Text(i.why).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            switch st {
            case .granted: Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.callout.weight(.medium))
            case .checking: ProgressView().controlSize(.small)
            case .denied:
                Button(i.id == "fullDisk" ? "Open Settings" : "Fix in Settings") { perms.openSettings(i) }.controlSize(.small)
            case .unknown:
                Button("Allow") { perms.request(i) }.controlSize(.small)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.18)))
    }
}
