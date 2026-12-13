import EasyFTPCore
import SwiftUI

/// First-contact and changed host keys. A changed key needs the person to type REPLACE, so
/// trusting a different server is never one click away.
struct HostKeySheet: View {
    let prompt: HostKeyPrompt
    let done: () -> Void
    @State private var confirmText = ""

    private var changed: String? { if case .changed(let e) = prompt.verdict { return e }; return nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: changed == nil ? "key.viewfinder" : "exclamationmark.octagon.fill")
                    .font(.system(size: 30)).foregroundStyle(changed == nil ? Color.accentColor : .red)
                VStack(alignment: .leading) {
                    Text(changed == nil ? "First connection to this host" : "WARNING: the host key has changed")
                        .font(.title3.weight(.bold)).foregroundStyle(changed == nil ? Color.primary : .red)
                    Text(prompt.label).foregroundStyle(.secondary)
                }
            }
            if let old = changed {
                Text("The server at this address is presenting a different identity from the one you trusted. This can mean the server was rebuilt — or that someone is intercepting the connection. Nothing has been sent to it.")
                    .fixedSize(horizontal: false, vertical: true)
                fingerprintBox("Previously trusted", old, color: .secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Easy FTP has not seen this server before. Check the fingerprint below matches the one your server administrator gave you. On the server it is shown by:")
                        .fixedSize(horizontal: false, vertical: true)
                    Text("ssh-keygen -lf /etc/ssh/ssh_host_*_key.pub")
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                }
            }
            fingerprintBox(changed == nil ? "Fingerprint" : "Now offered", prompt.key.fingerprint, color: changed == nil ? .primary : .red)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                GridRow {
                    Text("Key type").foregroundStyle(.secondary)
                    Text(prompt.key.keyType).font(.system(.callout, design: .monospaced))
                }
                GridRow {
                    Text("Address").foregroundStyle(.secondary)
                    Text(prompt.key.endpoint).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            .font(.callout)
            if changed != nil {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Only if you verified the new fingerprint independently, type REPLACE to trust it:").font(.callout)
                    TextField("REPLACE", text: $confirmText, prompt: Text(""))
                .housePlaceholder("REPLACE", show: confirmText.isEmpty, inset: 8).textFieldStyle(.house).frame(width: 160)
                }
            }
            HStack {
                Spacer()
                Button(changed == nil ? "Cancel" : "Disconnect (recommended)") {
                    Log.shared.notice("trust", "Host key declined", ["endpoint": .sensitive(prompt.key.endpoint)])
                    prompt.reply(false); done()
                }
                    .keyboardShortcut(.cancelAction)
                Button(changed == nil ? "Trust and Connect" : "Replace Trusted Key") {
                    Log.shared.notice("trust", "Host key accepted", ["endpoint": .sensitive(prompt.key.endpoint), "fingerprint": .plain(prompt.key.fingerprint)])
                    prompt.reply(true); done()
                }
                    .keyboardShortcut(changed == nil ? .defaultAction : nil).buttonStyle(.housePrimary)
                    .disabled(changed != nil && confirmText != "REPLACE")
            }
        }
        .padding(24)
        .frame(width: 600)
    }

    private func fingerprintBox(_ title: String, _ text: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(text).font(.system(size: 12, design: .monospaced)).foregroundStyle(color).textSelection(.enabled)
                .lineLimit(1).minimumScaleFactor(0.7)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
        }
    }
}

struct SecretSheet: View {
    let prompt: SecretPrompt
    let done: () -> Void
    @State private var secret = ""
    @State private var remember = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch prompt.kind {
            case .password(let user, let endpoint):
                Label(prompt.retry ? "The saved password was refused" : "Password for \(prompt.label)", systemImage: "person.badge.key.fill").font(.headline)
                Text("\(user)@\(endpoint)").font(.callout.monospaced()).foregroundStyle(.secondary)
                SecureField("Password", text: $secret, prompt: Text(""))
                .housePlaceholder("Password", show: secret.isEmpty, inset: 8).textFieldStyle(.house).onSubmit(submit)
                Toggle("Save in Keychain", isOn: $remember)
            case .passphrase(let path):
                Label(prompt.retry ? "Wrong passphrase — try again" : "Passphrase for key \(prompt.label)", systemImage: "key.fill").font(.headline)
                Text(path).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                SecureField("Passphrase", text: $secret, prompt: Text(""))
                .housePlaceholder("Passphrase", show: secret.isEmpty, inset: 8).textFieldStyle(.house).onSubmit(submit)
                Toggle("Save in Keychain", isOn: $remember)
            }
            Text("Typed secrets are never written to Easy FTP's logs or files.").font(.caption).foregroundStyle(.tertiary)
            HStack {
                Spacer()
                Button("Cancel") { prompt.reply(nil); done() }.keyboardShortcut(.cancelAction)
                Button("Connect", action: submit).keyboardShortcut(.defaultAction).buttonStyle(.housePrimary).disabled(secret.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func submit() {
        guard !secret.isEmpty else { return }
        prompt.reply(SecretAnswer(secret: secret, remember: remember))
        secret = ""
        done()
    }
}

struct ConflictSheet: View {
    let prompt: ConflictPrompt
    let done: () -> Void
    @State private var applyAll = false

    var body: some View {
        let c = prompt.info
        VStack(alignment: .leading, spacing: 14) {
            Label("“\(name(c.destinationPath))” already exists", systemImage: "doc.on.doc.fill").font(.title3.weight(.semibold))
            Text(c.direction == .upload ? "on \(c.hostLabel)" : "on this Mac").foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                GridRow {
                    Text("").gridColumnAlignment(.trailing)
                    Text("Size").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text("Modified").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
                GridRow {
                    Text("Copying").font(.callout.weight(.semibold))
                    Text(ByteFormat.string(c.sourceSize)).monospacedDigit()
                    Text(c.sourceDate.map { dateFormatter.string(from: $0) } ?? "unknown")
                }
                GridRow {
                    Text("Existing").font(.callout.weight(.semibold))
                    Text(ByteFormat.string(c.destinationSize)).monospacedDigit()
                    Text(c.destinationDate.map { dateFormatter.string(from: $0) } ?? "unknown")
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("From: \(c.sourcePath)").lineLimit(1).truncationMode(.middle)
                Text("To:   \(c.destinationPath)").lineLimit(1).truncationMode(.middle)
            }
            .font(.caption.monospaced()).foregroundStyle(.secondary)
            if c.sourceSize == c.destinationSize && c.sourceSize != nil {
                Text("Same size — that does not mean the same content. Easy FTP never skips a file because sizes match.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if c.remaining > 0 { Toggle("Do this for the remaining \(c.remaining) item\(c.remaining == 1 ? "" : "s") in this batch", isOn: $applyAll) }
            HStack {
                Button("Stop Batch", role: .destructive) { prompt.reply(.cancelBatch, false); done() }
                Spacer()
                Button("Skip") { prompt.reply(.skip, applyAll); done() }.keyboardShortcut(.cancelAction)
                Button("Keep Both") { prompt.reply(.rename, applyAll); done() }
                Button("Replace") { prompt.reply(.replace, applyAll); done() }.keyboardShortcut(.defaultAction).buttonStyle(.housePrimary)
            }
        }
        .padding(22)
        .frame(width: 540)
    }

    private func name(_ p: String) -> String { (p as NSString).lastPathComponent }
}

/// An AWS IAM Identity Center sign-in: the browser is open on AWS's page; this shows the code it
/// should show too, and goes away by itself once the sign-in is approved.
struct AWSSignInSheet: View {
    let request: AWSSignInRequest
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "person.badge.key.fill").font(.system(size: 30)).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sign in to AWS").font(.title3.weight(.bold))
                    Text("\(request.label) · profile \(request.profile)").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            Text("Your browser has opened AWS's sign-in page. Check it shows this code, then sign in and choose Allow.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(request.userCode).font(.system(size: 28, weight: .semibold, design: .monospaced)).textSelection(.enabled)
                    .lineLimit(1).minimumScaleFactor(0.6)
                Spacer()
                Button(copied ? "Copied" : "Copy Code") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(request.userCode, forType: .string)
                    copied = true
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Waiting for you to approve in the browser…").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Button("Open Sign-in Page Again") { NSWorkspace.shared.open(request.url) }
                Spacer()
                Button("Cancel") { request.cancel.cancel() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 500)
    }
}
