import EasyFTPCore
import SwiftUI

enum AppearanceMode: String, CaseIterable, Identifiable {
    case system, light, dark, dazzle
    var id: String { rawValue }
    var name: String { self == .dazzle ? "Be Dazzled" : rawValue.capitalized }
    var colorScheme: ColorScheme? { self == .light ? .light : (self == .dark || self == .dazzle) ? .dark : nil }
}

enum RowDensity: String, CaseIterable, Identifiable {
    case compact, regular, comfortable
    var id: String { rawValue }
    var name: String { rawValue.capitalized }
    var padding: CGFloat { self == .compact ? 0 : self == .regular ? 2 : 5 }
}

enum AccentChoice: String, CaseIterable, Identifiable {
    case workspace, system, blue, teal, purple, orange, graphite
    var id: String { rawValue }
    var name: String { self == .workspace ? "Follow host colour" : rawValue.capitalized }
}

/// Every preference, in UserDefaults. Read by views through @AppStorage with these keys.
enum Pref {
    static let appearance = "appearance"
    static let accent = "accent"
    static let tintStrength = "tintStrength"
    static let density = "density"
    static let fontScale = "fontScale"
    static let showHidden = "showHidden"
    static let foldersFirst = "foldersFirst"
    static let showPermissions = "showPermissions"
    static let showKind = "showKind"
    static let confirmDelete = "confirmDelete"
    static let defaultConflict = "defaultConflict"
    static let perHost = "perHost"
    static let globalLimit = "globalLimit"
    static let autoUpdate = "autoUpdate"
    static let lastUpdateCheck = "lastUpdateCheck"
    static let logLevel = "logLevel"
    static let queueOpen = "queueOpen"
    static let monoSizes = "monoSizes"
    static let tabBarStyle = "tabBarStyle"
    static let restoreTabs = "restoreTabs"
    static let showStatusBar = "showStatusBar"
    static let doubleClickTransfers = "doubleClickTransfers"
    static let settingsTab = "settingsTab"
    /// Ask before a transfer larger than this many MB; 0 never asks.
    static let largeTransferMB = "largeTransferMB"
    /// Copy what is deleted on a host into the macOS Bin first.
    static let remoteDeleteToBin = "remoteDeleteToBin"
    /// The largest backup made before a delete, in MB.
    static let remoteDeleteBackupMB = "remoteDeleteBackupMB"
    /// Upload as a hidden .part file and rename when complete. On by default.
    static let temporaryUploadNames = "temporaryUploadNames"
    /// Compare SHA-256 with the host after each SSH transfer. On by default.
    static let verifyChecksums = "verifyChecksums"
    /// Mirroring: which kinds of change run without review. New is automatic by default.
    static let mirrorAutoNew = "mirrorAutoNew"
    static let mirrorAutoUpdated = "mirrorAutoUpdated"
    static let mirrorAutoDeleted = "mirrorAutoDeleted"
    /// Names a mirror ignores, one pattern a line or comma.
    static let mirrorExcludes = "mirrorExcludes"
    /// Be Dazzled animates even when macOS Reduce Motion is on.
    static let dazzleAlwaysAnimate = "dazzleAlwaysAnimate"
    /// The animated splash when the app opens.
    static let showSplash = "showSplash"
    /// The app Open in Terminal uses (a path); empty means Terminal.
    static let terminalApp = "terminalApp"

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            appearance: AppearanceMode.system.rawValue,
            accent: AccentChoice.workspace.rawValue,
            tintStrength: 0.5,
            density: RowDensity.regular.rawValue,
            fontScale: 1.0,
            showHidden: false,
            foldersFirst: true,
            showPermissions: true,
            showKind: true,
            confirmDelete: true,
            defaultConflict: ConflictPolicy.ask.rawValue,
            perHost: 2,
            globalLimit: 4,
            autoUpdate: true,
            logLevel: LogLevel.debug.rawValue,
            queueOpen: true,
            monoSizes: true,
            restoreTabs: true,
            showStatusBar: true,
            doubleClickTransfers: false,
            largeTransferMB: 1000,
            remoteDeleteToBin: true,
            remoteDeleteBackupMB: 2000,
            temporaryUploadNames: true,
            verifyChecksums: true,
            mirrorAutoNew: true,
            mirrorAutoUpdated: false,
            mirrorAutoDeleted: false,
            mirrorExcludes: Mirror.defaultExcludes,
            dazzleAlwaysAnimate: false,
            showSplash: true,
        ])
    }
}

extension WorkspaceColor {
    var color: Color {
        func c(_ r: Double, _ g: Double, _ b: Double) -> Color { Color(red: r, green: g, blue: b) }
        switch self {
        case .none: return Color.secondary
        case .red: return c(0.88, 0.20, 0.22)
        case .crimson: return c(0.70, 0.08, 0.22)
        case .rose: return c(0.93, 0.42, 0.50)
        case .coral: return c(0.98, 0.45, 0.35)
        case .orange: return c(0.95, 0.50, 0.10)
        case .amber: return c(0.96, 0.66, 0.12)
        case .brown: return c(0.58, 0.40, 0.25)
        case .gold: return c(0.80, 0.60, 0.15)
        case .yellow: return c(0.86, 0.72, 0.05)
        case .olive: return c(0.52, 0.56, 0.18)
        case .lime: return c(0.50, 0.76, 0.16)
        case .green: return c(0.20, 0.66, 0.33)
        case .forest: return c(0.12, 0.45, 0.25)
        case .mint: return c(0.25, 0.78, 0.62)
        case .teal: return c(0.10, 0.62, 0.62)
        case .aqua: return c(0.10, 0.72, 0.80)
        case .cyan: return c(0.15, 0.60, 0.85)
        case .sky: return c(0.40, 0.70, 0.98)
        case .blue: return c(0.20, 0.48, 0.96)
        case .navy: return c(0.13, 0.25, 0.58)
        case .indigo: return c(0.35, 0.32, 0.85)
        case .purple: return c(0.55, 0.35, 0.90)
        case .lavender: return c(0.68, 0.55, 0.92)
        case .plum: return c(0.52, 0.24, 0.52)
        case .magenta: return c(0.80, 0.20, 0.72)
        case .pink: return c(0.90, 0.30, 0.60)
        case .graphite: return c(0.45, 0.47, 0.52)
        }
    }
}

extension AccentChoice {
    func color(workspace: WorkspaceColor?) -> Color {
        switch self {
        case .workspace: return (workspace == nil || workspace == WorkspaceColor.none) ? .accentColor : workspace!.color
        case .system: return .accentColor
        case .blue: return WorkspaceColor.blue.color
        case .teal: return WorkspaceColor.teal.color
        case .purple: return WorkspaceColor.purple.color
        case .orange: return WorkspaceColor.orange.color
        case .graphite: return WorkspaceColor.graphite.color
        }
    }
}
