import AppKit
import EasyFTPCore
import SwiftUI

@MainActor
@Observable
final class LogModel {
    private(set) var entries: [LogEntry] = []
    /// The entries that pass the level, area and search filters; kept up to date as lines
    /// arrive rather than recomputed on every redraw.
    private(set) var filtered: [LogEntry] = []
    private(set) var categories: [String] = ["All"]
    /// Bumped each time new lines are added, for following the end of the log.
    private(set) var revision = 0
    var minLevel: LogLevel = .info { didSet { if minLevel != oldValue { refilter() } } }
    var category = "All" { didSet { if category != oldValue { refilter() } } }
    var search = "" { didSet { if search != oldValue { refilter() } } }
    @ObservationIgnored private var observer: UUID?
    @ObservationIgnored private var inbox: [LogEntry] = []
    @ObservationIgnored private var flushScheduled = false
    /// Each entry's rendered line, made once, for searching.
    @ObservationIgnored private var lines: [UInt64: String] = [:]

    func start() {
        entries = Log.shared.snapshot()
        lines = [:]
        categories = ["All"] + Set(entries.map(\.category)).sorted()
        refilter()
        guard observer == nil else { return }
        observer = Log.shared.observe { e in
            Task { @MainActor [weak self] in self?.receive(e) }
        }
    }

    /// A busy transfer logs many lines a second; they are added to the window in batches.
    private func receive(_ e: LogEntry) {
        inbox.append(e)
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            self?.flush()
        }
    }

    private func flush() {
        flushScheduled = false
        guard !inbox.isEmpty else { return }
        let new = inbox
        inbox = []
        entries.append(contentsOf: new)
        if entries.count > Log.ringSize {
            let gone = entries.prefix(entries.count - Log.ringSize)
            for e in gone { lines[e.id] = nil }
            entries.removeFirst(gone.count)
            // The filtered list is in the same order, so what fell off is at its front.
            let first = entries.first?.id ?? .max
            if let cut = filtered.firstIndex(where: { $0.id >= first }) { filtered.removeFirst(cut) } else { filtered.removeAll() }
        }
        let known = Set(categories)
        let fresh = Set(new.map(\.category)).subtracting(known)
        if !fresh.isEmpty { categories = ["All"] + known.subtracting(["All"]).union(fresh).sorted() }
        filtered.append(contentsOf: new.filter(matches))
        revision += 1
    }

    private func refilter() { filtered = entries.filter(matches) }

    private func matches(_ e: LogEntry) -> Bool {
        guard e.level >= minLevel, category == "All" || e.category == category else { return false }
        if search.isEmpty { return true }
        let line: String
        if let l = lines[e.id] { line = l } else { line = e.line; lines[e.id] = line }
        return line.localizedCaseInsensitiveContains(search)
    }

    func stop() {
        if let o = observer { Log.shared.removeObserver(o) }
        observer = nil
    }
}

/// The log window: live, filterable by level, category and text, with export and sharing.
struct LogView: View {
    @State private var model = LogModel()
    @State private var includeSensitive = false
    @State private var follow = true
    @State private var shareAnchor: NSView?

    private var filtered: [LogEntry] { model.filtered }
    private var search: String { model.search }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if filtered.isEmpty {
                ContentUnavailableView(model.entries.isEmpty ? "Nothing logged yet" : "No entries match",
                                       systemImage: "text.magnifyingglass",
                                       description: Text(model.entries.isEmpty ? "Activity appears here as it happens." : "Lower the level, pick another area or clear the search."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(filtered.enumerated()), id: \.element.id) { i, e in
                                LogRow(entry: e, striped: i % 2 == 1).id(e.id)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .background(Color(nsColor: .textBackgroundColor))
                    .onChange(of: model.revision) { _, _ in
                        if follow, let last = filtered.last { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(last.id, anchor: .bottom) } }
                    }
                    .onAppear { if let last = filtered.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }
            Divider()
            footer
        }
        .frame(minWidth: 820, minHeight: 440)
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            Picker("Level", selection: $model.minLevel) {
                ForEach(LogLevel.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .controlSize(.large)
            .fixedSize()
            .help("Show this level and above")
            Picker("Area", selection: $model.category) {
                ForEach(model.categories, id: \.self) { Text($0 == "All" ? "All areas" : $0).tag($0) }
            }
            .labelsHidden()
            .controlSize(.large)
            .fixedSize()
            HouseFieldBody { HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search log", text: $model.search, prompt: Text(""))
                .housePlaceholder("Search log", show: search.isEmpty, inset: 0).textFieldStyle(.plain)
                if !search.isEmpty {
                    Button { model.search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }.buttonStyle(.plain)
                }
            } }
            .frame(minWidth: 160, maxWidth: 280)
            Toggle("Follow", isOn: $follow).toggleStyle(.checkbox).fixedSize()
            Spacer(minLength: 8)
            ControlGroup {
                Button { copyToPasteboard(Diagnostics.render(filtered, includeSensitive: includeSensitive)) } label: { Image(systemName: "doc.on.doc") }
                    .help("Copy the shown entries")
                Button { NSWorkspace.shared.open(Log.directory) } label: { Image(systemName: "folder") }
                    .help("Open the log folder in Finder")
            }
            .fixedSize()
            Button { Diagnostics.share(includeSensitive: includeSensitive, from: shareAnchor) } label: { Label("Share Logs…", systemImage: "square.and.arrow.up") }
                .background(AnchorView(view: $shareAnchor))
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Toggle("Include host names, user names and paths when sharing", isOn: $includeSensitive)
                .toggleStyle(.checkbox)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text("\(filtered.count) of \(model.entries.count) entries")
                .monospacedDigit()
            Text("·").foregroundStyle(.tertiary)
            Label("Secrets are never logged", systemImage: "lock.fill").labelStyle(.titleAndIcon)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }
}

/// One log entry: fixed time, level and area columns, the message, then its fields on a
/// second line as dim keys and plain values. Click to expand a long entry.
struct LogRow: View {
    let entry: LogEntry
    var striped = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(timeFormatter.string(from: entry.date))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 92, alignment: .leading)
            Text(entry.level.name)
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(color)
                .frame(width: 54)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.13)))
            Text(entry.category)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 70, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.message)
                    .font(.system(size: 12, weight: entry.level >= .warning ? .semibold : .regular))
                    .foregroundStyle(entry.level >= .error ? color : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                if !entry.fields.isEmpty {
                    Text(fieldsText)
                        .font(.system(size: 11, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(rowBackground)
        .contentShape(Rectangle())
        .contextMenu {
            Button { copyToPasteboard(entry.line) } label: { Label("Copy Entry", systemImage: "doc.on.doc") }
        }
    }

    private var rowBackground: Color {
        if entry.level >= .error { return Color.red.opacity(0.06) }
        if entry.level == .warning { return Color.orange.opacity(0.06) }
        return striped ? Color.primary.opacity(0.03) : .clear
    }

    private var fieldsText: AttributedString {
        var out = AttributedString()
        for (i, key) in entry.fields.keys.sorted().enumerated() {
            if i > 0 { out += AttributedString("   ") }
            var k = AttributedString(key + " ")
            k.foregroundColor = .secondary
            var v = AttributedString(entry.fields[key]!.raw)
            v.foregroundColor = .primary
            out += k + v
        }
        return out
    }

    private var color: Color {
        switch entry.level {
        case .debug: return .gray
        case .info: return .teal
        case .notice: return .blue
        case .warning: return .orange
        case .error, .fault: return .red
        }
    }
}

private let timeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    return f
}()

/// Exposes the NSView behind a SwiftUI control so the share picker can anchor to it.
struct AnchorView: NSViewRepresentable {
    @Binding var view: NSView?
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { view = v }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
