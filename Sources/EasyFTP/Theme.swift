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

/// Easy FTP's button look. A button is never the colour of what it sits on: an ordinary button
/// is an accent-tinted chip with an accent outline; the primary action is solid accent with
/// white text. Hover and press darken it. Disabled is a neutral grey chip with grey text at a
/// readable strength, never a faded accent, which vanished on dark and Be Dazzled backgrounds.
struct HouseButtonStyle: ButtonStyle {
    var prominent = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var size
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dazzled) private var dazzled

    func makeBody(configuration: Configuration) -> some View {
        HouseButtonBody(configuration: configuration, prominent: prominent, enabled: enabled, size: size, dark: scheme == .dark, dazzled: dazzled)
    }

    private struct HouseButtonBody: View {
        let configuration: ButtonStyleConfiguration
        let prominent: Bool
        let enabled: Bool
        let size: ControlSize
        let dark: Bool
        let dazzled: Bool
        @State private var hover = false

        var body: some View {
            let pressed = configuration.isPressed
            let accent = dazzled ? Dazzle.accent : Color.accentColor
            configuration.label
                .font(font)
                .lineLimit(1)
                .foregroundStyle(!enabled ? Color.primary.opacity(0.6) : prominent ? Color.white : accent)
                .padding(.horizontal, hPad)
                .padding(.vertical, vPad)
                .background(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(fill(accent: accent, pressed: pressed))
                )
                .background {
                    // Dazzled: a neon gradient under the primary action, glowing on hover.
                    if dazzled && prominent && enabled {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(LinearGradient(colors: [Dazzle.palette[0], Dazzle.palette[1], Dazzle.palette[2]], startPoint: .leading, endPoint: .trailing))
                            .shadow(color: Dazzle.accent.opacity(enabled ? (hover ? 0.9 : 0.55) : 0), radius: hover ? 10 : 6)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(!enabled ? Color.primary.opacity(0.22) : prominent ? Color.black.opacity(0.12) : accent.opacity(0.45), lineWidth: 1)
                )
                .shadow(color: .black.opacity(prominent ? 0.18 : 0.06), radius: prominent ? 1.5 : 0.5, y: 0.5)
                .contentShape(RoundedRectangle(cornerRadius: radius))
                .onHover { hover = $0 && enabled }
                .animation(.easeOut(duration: 0.12), value: hover)
        }

        private func fill(accent: Color, pressed: Bool) -> Color {
            if !enabled { return Color.primary.opacity(dark ? 0.08 : 0.05) }
            if prominent {
                if dazzled { return Color.black.opacity(pressed ? 0.25 : 0) }
                return accent.opacity(pressed ? 0.75 : hover ? 0.9 : 1)
            }
            return accent.opacity(pressed ? 0.28 : hover ? 0.2 : (dark ? 0.2 : 0.12))
        }

        private var font: Font {
            switch size {
            case .mini: return .system(size: 10, weight: .medium)
            case .small: return .system(size: 11, weight: .medium)
            case .large, .extraLarge: return .system(size: 14, weight: .semibold)
            default: return .system(size: 12.5, weight: prominent ? .semibold : .medium)
            }
        }
        private var hPad: CGFloat { size == .small || size == .mini ? 8 : size == .large ? 16 : 12 }
        private var vPad: CGFloat { size == .small || size == .mini ? 3 : size == .large ? 8 : 5 }
        private var radius: CGFloat { size == .large ? 8 : 6 }
    }
}

/// Square icon buttons for the path bar (back, forward, up, refresh, star): full-strength
/// symbols on a visible chip, so they never read as faint text. Disabled stays legible at 45%.
struct NavIconButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        NavBody(configuration: configuration, enabled: enabled)
    }

    private struct NavBody: View {
        let configuration: ButtonStyleConfiguration
        let enabled: Bool
        @State private var hover = false

        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.primary)
                .frame(width: 26, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(configuration.isPressed ? 0.16 : hover ? 0.11 : 0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                )
                .opacity(enabled ? 1 : 0.45)
                .contentShape(RoundedRectangle(cornerRadius: 6))
                .onHover { hover = $0 && enabled }
                .animation(.easeOut(duration: 0.1), value: hover)
        }
    }
}

/// The same chip behind a menu label (view mode, more), since menus ignore button styles.
struct NavChip: ViewModifier {
    func body(content: Content) -> some View {
        content
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 4)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5))
    }
}

extension View {
    func navChip() -> some View { modifier(NavChip()) }
}

extension ButtonStyle where Self == NavIconButtonStyle {
    static var navIcon: NavIconButtonStyle { NavIconButtonStyle() }
}

extension ButtonStyle where Self == HouseButtonStyle {
    static var house: HouseButtonStyle { HouseButtonStyle() }
    static var housePrimary: HouseButtonStyle { HouseButtonStyle(prominent: true) }
}

/// The house text field: a little taller than the system's rounded border (about 26 pt at
/// regular size), on the text background with a visible hairline, so it never blends into
/// the panel it sits on.
struct HouseTextFieldStyle: TextFieldStyle {
    func _body(configuration: TextField<Self._Label>) -> some View {
        HouseFieldBody { configuration.textFieldStyle(.plain) }
    }
}

/// The same frame for a field built by hand (a search box with an icon and a clear button).
struct HouseFieldBody<Content: View>: View {
    @Environment(\.isFocused) private var focused
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(.horizontal, 8).padding(.vertical, 5)
            .frame(minHeight: 26)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.secondary.opacity(0.35)))
    }
}

extension View {
    /// Easy FTP draws its own placeholder: the system one is too faint to read on dark and
    /// Be Dazzled backgrounds. Pass `prompt: Text("")` to the field so only this one shows.
    func housePlaceholder(_ text: String, show: Bool, inset: CGFloat = 8) -> some View {
        overlay(alignment: .leading) {
            if show {
                Text(text)
                    .foregroundStyle(Color.primary.opacity(0.62))
                    .lineLimit(1)
                    .padding(.leading, inset)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

extension TextFieldStyle where Self == HouseTextFieldStyle {
    static var house: HouseTextFieldStyle { HouseTextFieldStyle() }
}
