import AppKit
import EasyFTPCore
import SwiftUI

@MainActor
@Observable
final class LogModel {
    var entries: [LogEntry] = []
    @ObservationIgnored private var observer: UUID?

    func start() {
        entries = Log.shared.snapshot()
        guard observer == nil else { return }
        observer = Log.shared.observe { e in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.entries.append(e)
                if self.entries.count > Log.ringSize { self.entries.removeFirst(self.entries.count - Log.ringSize) }
            }
        }
    }

    func stop() {
        if let o = observer { Log.shared.removeObserver(o) }
        observer = nil
    }
}

/// The log window: live, filterable by level, category and text, with export and sharing.
struct LogView: View {
    @State private var model = LogModel()
    @State private var minLevel: LogLevel = .info
    @State private var category = "All"
    @State private var search = ""
    @State private var includeSensitive = false
    @State private var follow = true
    @State private var shareAnchor: NSView?

    private var filtered: [LogEntry] {
        model.entries.filter { e in
            e.level >= minLevel && (category == "All" || e.category == category)
                && (search.isEmpty || e.line.localizedCaseInsensitiveContains(search))
        }
    }

    private var categories: [String] { ["All"] + Array(Set(model.entries.map(\.category))).sorted() }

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
                    .onChange(of: model.entries.count) { _, _ in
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
            Picker("Level", selection: $minLevel) {
                ForEach(LogLevel.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .help("Show this level and above")
            Picker("Area", selection: $category) {
                ForEach(categories, id: \.self) { Text($0 == "All" ? "All areas" : $0).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search log", text: $search).textFieldStyle(.plain)
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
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
    @State private var expanded = false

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
                        .lineLimit(expanded ? nil : 2)
                        .truncationMode(.tail)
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
        .onTapGesture(count: 2) { expanded.toggle() }
        .help(expanded ? "Double-click to collapse" : "Double-click to show every field in full")
        .contextMenu {
            Button("Copy Entry") { copyToPasteboard(entry.line) }
            Button(expanded ? "Collapse" : "Expand") { expanded.toggle() }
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
