import AppKit
import EasyFTPCore
import SwiftUI

/// The transfer queue: every job with its state, progress, speed, ETA and an expandable error.
struct QueueView: View {
    @Environment(AppModel.self) private var app
    let filterProfile: UUID?
    @Environment(\.dazzled) private var dazzled
    @State private var expanded: Set<UUID> = []
    @State private var showFinished = true

    /// Most rows a list shows; past this a big batch makes the list itself the slow part.
    static let rowLimit = 500

    /// Newest first. Over the row limit, running jobs and those needing attention are always
    /// kept, the rest are the newest, and the total that matched is returned too.
    private func visibleJobs() -> (rows: [TransferJob], matched: Int) {
        var all: [TransferJob] = []
        for j in app.jobs.reversed() where (filterProfile == nil || j.profile.id == filterProfile)
            && (showFinished || !j.state.isTerminal || j.state == .failed || j.state == .interrupted) {
            all.append(j)
        }
        guard all.count > Self.rowLimit else { return (all, all.count) }
        var room = Self.rowLimit - all.lazy.filter(Self.mustShow).count
        let rows = all.filter { j in
            if Self.mustShow(j) { return true }
            guard room > 0 else { return false }
            room -= 1
            return true
        }
        return (rows, all.count)
    }

    private static func mustShow(_ j: TransferJob) -> Bool {
        j.state.isActive || j.state == .failed || j.state == .interrupted
    }

    var body: some View {
        let (jobs, matched) = visibleJobs()
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Queue").font(.headline)
                Text("\(app.jobs.count) items").font(.caption).foregroundStyle(.secondary)
                let skipped = app.batches.values.flatMap(\.skippedLinks)
                if !skipped.isEmpty {
                    Menu("\(skipped.count) not copied (links/special)") {
                        ForEach(skipped.prefix(40), id: \.self) { Text($0) }
                    }
                    .menuStyle(.borderlessButton).fixedSize().font(.caption)
                    .help("Symbolic links and special files are not followed or copied.")
                }
                if app.batches.values.contains(where: \.scanning) {
                    ProgressView().controlSize(.mini)
                    Text("Scanning folders…").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Show finished", isOn: $showFinished).toggleStyle(.checkbox).font(.caption)
                Button("Retry Failed") { Task { await TransferQueue.shared.retryAllFailed() } }.disabled(app.failedCount == 0)
                Button("Cancel All") { Task { await TransferQueue.shared.cancelAll() } }.disabled(app.runningCount + app.pendingCount == 0)
                Button("Clear Finished") { Task { await TransferQueue.shared.clearFinished() } }
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            Divider()
            if jobs.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "arrow.up.arrow.down.circle").font(.title).foregroundStyle(.tertiary)
                    Text("Drag between the panes, or use Upload and Download.").foregroundStyle(.secondary).font(.callout)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                        ForEach(jobs) { j in
                        JobRow(job: j, expanded: expanded.contains(j.id)) {
                            if expanded.contains(j.id) { expanded.remove(j.id) } else { expanded.insert(j.id) }
                        }
                    }
                    if matched > jobs.count {
                        Text("Showing \(jobs.count) of \(matched). Running transfers and those that need attention are always listed.")
                            .font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 6)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(dazzled ? .hidden : .automatic)
            }
        }
        .paneSurface(dazzled, normal: Color(nsColor: .controlBackgroundColor))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Transfer queue")
    }
}

struct JobRow: View {
    let job: TransferJob
    let expanded: Bool
    let toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: job.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                    .foregroundStyle(job.direction == .upload ? Color.blue : Color.green)
                    .accessibilityLabel(job.direction.verb)
                Image(systemName: job.kind == .directory ? "folder" : "doc").foregroundStyle(.secondary).font(.caption)
                Text(job.name).lineLimit(1).truncationMode(.middle).font(.system(size: 12, weight: .medium))
                Text("\(job.direction == .upload ? "→" : "←") \(job.profile.displayName)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let e = job.profile.environmentLabel, !e.isEmpty { EnvironmentBadge(text: e, compact: true) }
                Spacer()
                stateLabel
                controls
            }
            if job.state == .transferring || job.state == .verifying || (job.state == .interrupted && job.bytesDone > 0) {
                HStack(spacing: 8) {
                    HouseProgress(fraction: job.fraction)
                    Text(progressText).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).fixedSize()
                }
            }
            if let n = job.note, !n.isEmpty { Text(n).font(.caption).foregroundStyle(.secondary) }
            if job.errorTitle != nil {
                Button(action: toggle) {
                    HStack(spacing: 4) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption2)
                        Text("\(job.errorTitle ?? ""): \(job.errorDetail ?? "")").lineLimit(expanded ? nil : 1)
                    }
                    .font(.caption).foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
                if expanded {
                    VStack(alignment: .leading, spacing: 3) {
                        if let s = job.errorSuggestion { Text(s) }
                        Text("From: \(job.sourcePath)")
                        Text("To: \(job.destinationPath)")
                        Text("Attempts: \(job.attempts)")
                    }
                    .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled).padding(.leading, 14)
                }
            }
        }
        .padding(.vertical, 3)
        .contextMenu {
            Button { copyToPasteboard(job.sourcePath) } label: { Label("Copy Source Path", systemImage: "doc.on.doc") }
            Button { copyToPasteboard(job.destinationPath) } label: { Label("Copy Destination Path", systemImage: "doc.on.doc.fill") }
            if job.direction == .download && job.state == .completed {
                Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: job.localPath)]) } label: { Label("Reveal in Finder", systemImage: "magnifyingglass") }
            }
            Divider()
            Button { Task { await TransferQueue.shared.remove(job.id) } } label: { Label("Remove from List", systemImage: "minus.circle") }.disabled(!job.state.isTerminal)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(job.direction.verb) \(job.name), \(job.state.label)\(job.fraction.map { ", \(Int($0 * 100)) percent" } ?? "")")
    }

    private var progressText: String {
        var s = "\(ByteFormat.string(job.bytesDone)) of \(ByteFormat.string(job.totalBytes))"
        if job.bytesPerSecond > 0 { s += " · \(ByteFormat.rate(job.bytesPerSecond))" }
        if let eta = job.eta { s += " · \(ByteFormat.duration(eta)) left" }
        return s
    }

    @ViewBuilder private var stateLabel: some View {
        switch job.state {
        case .completed:
            Label(job.verification ?? "Done", systemImage: "checkmark.circle.fill").labelStyle(.titleAndIcon).foregroundStyle(.green).font(.caption)
                .help("What was checked: \(job.verification ?? "nothing beyond completion"). Hashes are not compared unless stated.")
        case .failed: Label("Failed", systemImage: "xmark.octagon.fill").foregroundStyle(.red).font(.caption)
        case .interrupted: Label("Interrupted", systemImage: "pause.circle.fill").foregroundStyle(.orange).font(.caption)
        case .cancelled: Text("Cancelled").foregroundStyle(.secondary).font(.caption)
        case .skipped: Text("Skipped").foregroundStyle(.secondary).font(.caption)
        case .waitingForDecision: Label("Needs your decision", systemImage: "questionmark.circle.fill").foregroundStyle(.blue).font(.caption)
        default: Text(job.state.label).foregroundStyle(.secondary).font(.caption)
        }
    }

    @ViewBuilder private var controls: some View {
        if !job.state.isTerminal {
            Button { Task { await TransferQueue.shared.cancel(job.id) } } label: { Image(systemName: "xmark") }
                .buttonStyle(.navIcon).help("Cancel").accessibilityLabel("Cancel \(job.name)")
        } else if job.state != .completed && job.state != .skipped {
            Button { Task { await TransferQueue.shared.retry(job.id) } } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.navIcon).help(job.partialPath != nil ? "Retry (resumes if the source is unchanged)" : "Retry").accessibilityLabel("Retry \(job.name)")
        }
    }
}
