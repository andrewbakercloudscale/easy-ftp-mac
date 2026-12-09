import AppKit
import EasyFTPCore
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// Remote entries dragged or copied out of a host pane.
    static let easyFTPRemote = UTType(exportedAs: "consulting.cloudscale.easyftp.remote-items")
}

/// What a host pane puts on a drag or the clipboard: the entries and which tab they came from.
struct RemoteItemsPayload: Codable, Transferable {
    var workspace: UUID
    var profile: UUID
    var entries: [DirectoryEntry]

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .easyFTPRemote)
    }
}

/// A high-contrast environment label (PROD, STAGING). Text carries the meaning, not colour.
struct EnvironmentBadge: View {
    let text: String
    var compact = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Text(text.uppercased())
            .font(.system(size: compact ? 9 : 10, weight: .heavy, design: .rounded))
            .tracking(0.6)
            .foregroundStyle(.white)
            .padding(.horizontal, compact ? 4 : 6)
            .padding(.vertical, compact ? 1 : 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(isProd ? Color(red: 0.78, green: 0.08, blue: 0.10) : Color(white: 0.22)))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(contrast == .increased ? Color.white : .clear, lineWidth: 1))
            .accessibilityLabel("Environment: \(text)")
    }

    private var isProd: Bool { ["PROD", "PRODUCTION", "LIVE"].contains(text.uppercased()) }
}

/// Persistent warning for profiles that send credentials in the clear.
struct UnencryptedBadge: View {
    var body: some View {
        Label("Unencrypted FTP", systemImage: "lock.open.fill")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.black)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.yellow))
            .accessibilityLabel("Warning: unencrypted FTP connection")
    }
}

struct ProtocolPill: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.secondary.opacity(0.4)))
    }
}

/// An NSView that lets the custom tab strip drag the window like a title bar.
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                // Honour the system "double-click title bar" preference.
                let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
                if action == "Minimize" { window?.miniaturize(nil) } else if action != "None" { window?.zoom(nil) }
                return
            }
            window?.performDrag(with: event)
        }
        override var mouseDownCanMoveWindow: Bool { true }
    }
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

enum Icons {
    static func symbol(for e: DirectoryEntry) -> String {
        switch e.kind {
        case .directory: return "folder.fill"
        case .symlink: return e.targetIsDirectory ? "folder.badge.questionmark" : "arrowshape.turn.up.right"
        case .other: return "questionmark.square.dashed"
        case .file:
            switch (e.name as NSString).pathExtension.lowercased() {
            case "jpg", "jpeg", "png", "gif", "heic", "webp", "svg", "tiff": return "photo"
            case "mp4", "mov", "mkv", "avi": return "film"
            case "mp3", "wav", "aac", "flac", "m4a": return "waveform"
            case "zip", "gz", "tgz", "bz2", "xz", "7z", "rar", "tar": return "doc.zipper"
            case "pdf": return "doc.richtext"
            case "sh", "py", "rb", "js", "ts", "php", "swift", "go", "rs", "c", "h", "java", "json", "yml", "yaml", "xml", "html", "css": return "chevron.left.forwardslash.chevron.right"
            case "log", "txt", "md", "csv", "conf", "ini", "env": return "doc.text"
            case "key", "pem", "crt", "pub": return "key"
            default: return "doc"
            }
        }
    }

    static func tint(for e: DirectoryEntry) -> Color {
        switch e.kind {
        case .directory: return Color(red: 0.36, green: 0.62, blue: 0.96)
        case .symlink: return .purple
        default: return .secondary
        }
    }
}

extension DirectoryEntry {
    var sortSize: Int64 { size ?? -1 }
    var sortDate: Date { modified ?? .distantPast }
    var sortPerms: String { permissions ?? "" }
}

let dateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateStyle = .medium
    f.timeStyle = .short
    f.doesRelativeDateFormatting = true
    return f
}()
