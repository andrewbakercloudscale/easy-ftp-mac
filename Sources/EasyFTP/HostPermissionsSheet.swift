import EasyFTPCore
import SwiftUI

/// Get Info for host permissions: a read/write/execute grid and the octal number, kept in step.
struct HostPermissionsSheet: View {
    let entries: [DirectoryEntry]
    let host: String
    let onApply: (UnixMode) -> Void
    let onCancel: () -> Void

    @State private var mode: UnixMode
    @State private var octal: String

    init(entries: [DirectoryEntry], host: String, onApply: @escaping (UnixMode) -> Void, onCancel: @escaping () -> Void) {
        self.entries = entries
        self.host = host
        self.onApply = onApply
        self.onCancel = onCancel
        let start = entries.first?.permissions.flatMap(UnixMode.init(symbolic:))
            ?? UnixMode(bits: entries.first?.isDirectory == true ? 0o755 : 0o644)
        _mode = State(initialValue: start)
        _octal = State(initialValue: start.octal)
    }

    private var title: String {
        entries.count == 1 ? "Permissions for “\(entries[0].name)”" : "Permissions for \(entries.count) items"
    }

    private var mixed: Bool {
        Set(entries.map { $0.permissions.flatMap(UnixMode.init(symbolic:))?.bits ?? 0 }).count > 1
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Text(host).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)

            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 10) {
                GridRow {
                    Text("")
                    ForEach(UnixMode.Access.allCases, id: \.self) { a in
                        Text(label(a)).font(.subheadline.weight(.semibold)).gridColumnAlignment(.center)
                    }
                }
                ForEach(UnixMode.Who.allCases, id: \.self) { who in
                    GridRow {
                        Text(label(who)).font(.subheadline)
                        ForEach(UnixMode.Access.allCases, id: \.self) { a in
                            Toggle("", isOn: Binding(get: { mode.has(who, a) }, set: { mode.set(who, a, $0); octal = mode.octal }))
                                .toggleStyle(.checkbox).labelsHidden()
                                .accessibilityLabel("\(label(who)) \(label(a))")
                        }
                    }
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))

            HStack(spacing: 10) {
                Text("Octal").font(.subheadline)
                TextField("755", text: $octal)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .frame(width: 70)
                    .onChange(of: octal) { _, new in if let m = UnixMode(octal: new) { mode = m } }
                Text(mode.symbolic).font(.system(.body, design: .monospaced)).foregroundStyle(.secondary)
            }
            if UnixMode(octal: octal) == nil {
                Text("Enter three digits from 0 to 7, for example 644.").font(.caption).foregroundStyle(.orange)
            }
            if mixed {
                Text("These items have different permissions now. Apply sets them all to the same value.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if entries.contains(where: \.isDirectory) {
                Text("Folders change on their own, not the files inside them. Folders need execute (x) to be opened.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Apply") { onApply(mode) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(UnixMode(octal: octal) == nil)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func label(_ w: UnixMode.Who) -> String {
        switch w { case .owner: return "Owner"; case .group: return "Group"; case .others: return "Everyone else" }
    }

    private func label(_ a: UnixMode.Access) -> String {
        switch a { case .read: return "Read"; case .write: return "Write"; case .execute: return "Execute" }
    }
}
