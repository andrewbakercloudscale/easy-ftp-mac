import AppKit
import EasyFTPCore
import SwiftUI

/// A mirror waiting for the person to review what it will do.
struct MirrorReview: Identifiable {
    let id = UUID()
    let plan: MirrorPlan
    let hostName: String
    /// Why something that is normally automatic is being asked about.
    let notes: [String]
}

extension AppModel {
    /// Compares the two open folders and mirrors `direction`. Kinds of change set to run
    /// without asking (Settings → Transfers → Mirroring) start at once; the rest are reviewed.
    func mirror(_ ws: Workspace, _ direction: MirrorDirection) {
        guard ws.state.isConnected, let c = ws.connection, let p = ws.profile else { return }
        guard ws.capabilities.contains(.list) else {
            show(.warning, "Mirroring needs folder listings", "\(p.displayName) cannot list folders (\(c.protocolDescription)).")
            return
        }
        let localRoot = URL(fileURLWithPath: ws.local.path)
        let remoteRoot = ws.remote.path
        let excludes = Mirror.patterns(UserDefaults.standard.string(forKey: Pref.mirrorExcludes) ?? Mirror.defaultExcludes)
        show(.info, "Comparing folders…", "\(localRoot.lastPathComponent) on this Mac and \(remoteRoot) on \(p.displayName)", seconds: 300)
        Task { @MainActor in
            do {
                let l = try await Task.detached { try Mirror.scanLocal(localRoot, excludes: excludes, cancel: CancelToken()) }.value
                let r = try await c.run { b, tok in try Mirror.scanRemote(remoteRoot, backend: b, excludes: excludes, cancel: tok) }
                var plan = Mirror.plan(direction, local: l.nodes, remote: r.nodes, localRoot: localRoot.path, remoteRoot: remoteRoot,
                                       skipped: l.skipped + r.skipped)
                banner = nil
                startMirror(&plan, ws: ws, connection: c, profile: p)
            } catch {
                banner = nil
                report(error, "Couldn’t compare the folders")
            }
        }
    }

    private func startMirror(_ plan: inout MirrorPlan, ws: Workspace, connection c: RemoteConnection, profile p: HostProfile) {
        var notes: [String] = []
        if plan.sourceLooksMissing && !plan.deleted.isEmpty {
            notes.append("The \(plan.direction == .toHost ? "Mac" : "host") folder is empty, so nothing will be deleted: check you are in the right folder.")
            plan.deleted = []
        }
        if plan.isEmpty, let n = notes.first {
            show(.warning, "Nothing mirrored", n, seconds: 12)
            return
        }
        if plan.isEmpty {
            show(.success, "Already in step", "\(plan.unchanged) file\(plan.unchanged == 1 ? "" : "s") match\(plan.skipped.isEmpty ? "" : "; \(plan.skipped.count) skipped").")
            return
        }
        let d = UserDefaults.standard
        let prod = RemoteEditor.isProduction(p)
        let autoNew = d.bool(forKey: Pref.mirrorAutoNew) && !prod
        let autoUpdated = d.bool(forKey: Pref.mirrorAutoUpdated) && !prod
        var autoDeleted = d.bool(forKey: Pref.mirrorAutoDeleted) && !prod
        if prod && (d.bool(forKey: Pref.mirrorAutoNew) || d.bool(forKey: Pref.mirrorAutoUpdated) || d.bool(forKey: Pref.mirrorAutoDeleted)) {
            notes.append("\(p.displayName) is a production host, so every change is reviewed.")
        }
        if autoDeleted && plan.deletesAreLarge {
            autoDeleted = false
            notes.append("\(plan.deletedFiles) files would be deleted, more than 50 or a tenth of the folder, so the deletes are reviewed.")
        }
        let hasNew = !plan.newFiles.isEmpty || !plan.newFolders.isEmpty
        let now = MirrorSelection(copyNew: autoNew && hasNew,
                                  updated: autoUpdated ? Set(plan.updated.map(\.rel)) : [],
                                  deleted: autoDeleted ? Set(plan.deleted.map(\.rel)) : [])
        if !now.isEmpty { runMirror(plan, now, ws: ws, connection: c, profile: p) }

        // What is left to review.
        var rest = plan
        if autoNew { rest.newFiles = []; rest.newFolders = [] }
        if autoUpdated { rest.updated = [] }
        if autoDeleted { rest.deleted = [] }
        if !rest.isEmpty { ws.mirrorReview = MirrorReview(plan: rest, hostName: p.displayName, notes: notes) }
    }

    func runMirror(_ plan: MirrorPlan, _ sel: MirrorSelection, ws: Workspace, connection c: RemoteConnection, profile p: HostProfile) {
        guard !sel.isEmpty else { return }
        let limit = Int64(max(1, UserDefaults.standard.integer(forKey: Pref.remoteDeleteBackupMB))) * 1_000_000
        Task { @MainActor in
            do {
                let out = try await MirrorRunner.run(plan, sel, profile: p, connection: c, queue: TransferQueue.shared, backupLimit: limit,
                                                     trash: { url in
                                                         var res: NSURL?
                                                         try FileManager.default.trashItem(at: url, resultingItemURL: &res)
                                                         return res as URL?
                                                     },
                                                     status: { msg in Task { @MainActor in self.show(.info, "Mirroring \(plan.direction.title)", msg, seconds: 600) } })
                try? await Task.sleep(nanoseconds: 100_000_000)
                var parts: [String] = []
                if out.copied > 0 { parts.append("\(out.copied) new") }
                if out.replaced > 0 { parts.append("\(out.replaced) replaced") }
                if out.deleted > 0 { parts.append("\(out.deleted) deleted") }
                let bin = out.binFolder.map { " Copies of what was replaced or deleted are in the Bin, in “\($0.lastPathComponent)”." } ?? ""
                if out.failures.isEmpty {
                    show(.success, "Mirrored \(plan.direction.title)", (parts.isEmpty ? "Done." : parts.joined(separator: ", ") + ".") + bin, seconds: 10)
                } else {
                    show(.warning, "Mirror incomplete: \(out.failures.count) transfer\(out.failures.count == 1 ? "" : "s") failed",
                         (out.deletesHeld ? "Nothing was deleted. " : "") + (out.failures.first ?? "") + bin, logs: true, seconds: 15)
                }
            } catch {
                banner = nil
                report(error, "Mirror stopped; nothing was replaced or deleted")
            }
            ws.local.reload()
            ws.remote.reload()
        }
    }
}

/// The review: what a mirror will add, replace and delete, each tickable, confirmed with one button.
struct MirrorReviewSheet: View {
    @Environment(AppModel.self) private var app
    let ws: Workspace
    let review: MirrorReview
    @State private var copyNew = true
    @State private var updated: Set<String> = []
    @State private var deleted: Set<String> = []
    @State private var reviewedDeletes = false
    @State private var showSkipped = false

    private var plan: MirrorPlan { review.plan }
    private var toHost: Bool { plan.direction == .toHost }
    private var destName: String { toHost ? review.hostName : "this Mac" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(review.notes, id: \.self) { n in
                        Label(n, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !plan.newFiles.isEmpty || !plan.newFolders.isEmpty { newSection }
                    if !plan.updated.isEmpty { updatedSection }
                    if !plan.deleted.isEmpty { deletedSection }
                    if !plan.skipped.isEmpty {
                        DisclosureGroup("\(plan.skipped.count) skipped (links, unusable names, file and folder clashes)", isExpanded: $showSkipped) {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(plan.skipped.prefix(300), id: \.self) { Text($0).font(.caption.monospaced()).fixedSize(horizontal: false, vertical: true) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(18)
            }
            Divider()
            footer
        }
        .frame(width: 760, height: 640)
        .onAppear {
            updated = Set(plan.updated.map(\.rel))
            deleted = Set(plan.deleted.map(\.rel))
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: toHost ? "arrow.right.circle.fill" : "arrow.left.circle.fill").font(.system(size: 28)).foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 4) {
                Text("Review mirror \(plan.direction.title)").font(.title3.weight(.semibold))
                let mac = "this Mac: \(plan.localRoot)", host = "\(review.hostName): \(plan.remoteRoot)"
                Text("From " + (toHost ? mac : host)).font(.callout.monospaced()).fixedSize(horizontal: false, vertical: true)
                Text("To " + (toHost ? host : mac)).font(.callout.monospaced()).fixedSize(horizontal: false, vertical: true)
                Text("\(plan.unchanged) file\(plan.unchanged == 1 ? "" : "s") already match. Nothing happens until you press Apply.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(18)
    }

    private var newSection: some View {
        section(title: "New on \(destName)", symbol: "plus.circle.fill", tint: .green,
                summary: "\(plan.newFiles.count) file\(plan.newFiles.count == 1 ? "" : "s")\(plan.newFolders.isEmpty ? "" : ", \(plan.newFolders.count) folder\(plan.newFolders.count == 1 ? "" : "s")"), \(ByteFormat.string(plan.newBytes))",
                note: "Copied across. Nothing on \(destName) is replaced.") {
            Toggle("Copy the new files and folders", isOn: $copyNew).toggleStyle(.checkbox)
            rows(plan.newFolders + plan.newFiles, selection: nil)
        }
    }

    private var updatedSection: some View {
        section(title: "Replaced on \(destName)", symbol: "arrow.triangle.2.circlepath.circle.fill", tint: .blue,
                summary: "\(updated.count) of \(plan.updated.count) ticked, \(ByteFormat.string(plan.updatedBytes))",
                note: "The copy on \(destName) differs (size, or the \(toHost ? "Mac" : "host") copy is newer). The current \(destName) copy goes to the Bin first.") {
            allNone($updated, plan.updated)
            rows(plan.updated, selection: $updated)
        }
    }

    private var deletedSection: some View {
        section(title: "Deleted from \(destName)", symbol: "trash.circle.fill", tint: .red,
                summary: "\(deleted.count) of \(plan.deleted.count) ticked, \(plan.deletedFiles) file\(plan.deletedFiles == 1 ? "" : "s"), \(ByteFormat.string(plan.deletedBytes))",
                note: "Only on \(destName). \(toHost ? "Each is downloaded to the Bin first; if that copy is incomplete nothing is deleted." : "They are moved to the Bin, not erased.") Deletes run last, and not at all if a copy fails.") {
            allNone($deleted, plan.deleted)
            rows(plan.deleted, selection: $deleted)
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if !deleted.isEmpty {
                Toggle("I have reviewed the \(deleted.count) deletion\(deleted.count == 1 ? "" : "s")", isOn: $reviewedDeletes)
                    .toggleStyle(.checkbox).foregroundStyle(.red)
            }
            Spacer()
            Button("Cancel") { ws.mirrorReview = nil }.keyboardShortcut(.cancelAction)
            Button(applyTitle) {
                let sel = MirrorSelection(copyNew: copyNew && (!plan.newFiles.isEmpty || !plan.newFolders.isEmpty), updated: updated, deleted: deleted)
                ws.mirrorReview = nil
                if let c = ws.connection, let p = ws.profile { app.runMirror(plan, sel, ws: ws, connection: c, profile: p) }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.housePrimary)
            .disabled(nothingChosen || (!deleted.isEmpty && !reviewedDeletes))
        }
        .padding(14)
    }

    private var nothingChosen: Bool { !(copyNew && (!plan.newFiles.isEmpty || !plan.newFolders.isEmpty)) && updated.isEmpty && deleted.isEmpty }

    private var applyTitle: String {
        var parts: [String] = []
        if copyNew && !plan.newFiles.isEmpty { parts.append("Copy \(plan.newFiles.count)") }
        if !updated.isEmpty { parts.append("Replace \(updated.count)") }
        if !deleted.isEmpty { parts.append("Delete \(deleted.count)") }
        return parts.isEmpty ? "Apply" : parts.joined(separator: ", ")
    }

    @ViewBuilder
    private func section<Content: View>(title: String, symbol: String, tint: Color, summary: String, note: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: symbol).foregroundStyle(tint).font(.title3)
                Text(title).font(.headline)
                Text(summary).font(.callout).foregroundStyle(.secondary)
            }
            Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(tint.opacity(0.45), lineWidth: 1))
    }

    private func allNone(_ set: Binding<Set<String>>, _ items: [MirrorItem]) -> some View {
        HStack(spacing: 8) {
            Button("Tick All") { set.wrappedValue = Set(items.map(\.rel)) }.controlSize(.small)
            Button("Untick All") { set.wrappedValue = [] }.controlSize(.small)
        }
    }

    /// Up to 500 rows a section; past that a count, so a huge mirror cannot stall the sheet.
    private func rows(_ items: [MirrorItem], selection: Binding<Set<String>>?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(items.prefix(500)) { i in
                HStack(spacing: 8) {
                    if let selection {
                        Toggle("", isOn: Binding(get: { selection.wrappedValue.contains(i.rel) },
                                                 set: { on in if on { selection.wrappedValue.insert(i.rel) } else { selection.wrappedValue.remove(i.rel) } }))
                            .toggleStyle(.checkbox).labelsHidden()
                            .accessibilityLabel(i.rel)
                    }
                    Image(systemName: i.kind == .directory ? "folder.fill" : "doc").foregroundStyle(.secondary).frame(width: 16)
                    Text(i.rel).font(.callout.monospaced()).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Text(i.kind == .directory ? (i.files > 0 ? "\(i.files) file\(i.files == 1 ? "" : "s"), \(ByteFormat.string(i.bytes))" : "folder")
                                              : ByteFormat.string(i.bytes))
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if items.count > 500 {
                Text("…and \(items.count - 500) more").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// The Mirror chip in the host pane's header: pick a direction.
struct MirrorMenu: View {
    @Environment(AppModel.self) private var app
    let ws: Workspace

    var body: some View {
        Menu {
            Button { app.mirror(ws, .toHost) } label: { Label("Mirror Mac → Host…", systemImage: "arrow.right") }
            Button { app.mirror(ws, .toMac) } label: { Label("Mirror Host → Mac…", systemImage: "arrow.left") }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "square.on.square")
                Text("Mirror")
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
        .help("Make one folder match the other: the folder open on this Mac and the one open on the host. You review the changes first; anything replaced or deleted is copied to the Bin.")
        .accessibilityLabel("Mirror")
    }
}
