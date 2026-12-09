import EasyFTPCore
import SwiftUI

enum AppearanceMode: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var name: String { rawValue.capitalized }
    var colorScheme: ColorScheme? { self == .light ? .light : self == .dark ? .dark : nil }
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
        ])
    }
}

extension WorkspaceColor {
    var color: Color {
        switch self {
        case .none: return Color.secondary
        case .blue: return Color(red: 0.20, green: 0.48, blue: 0.96)
        case .teal: return Color(red: 0.10, green: 0.62, blue: 0.62)
        case .green: return Color(red: 0.20, green: 0.66, blue: 0.33)
        case .yellow: return Color(red: 0.86, green: 0.66, blue: 0.05)
        case .orange: return Color(red: 0.95, green: 0.50, blue: 0.10)
        case .red: return Color(red: 0.88, green: 0.20, blue: 0.22)
        case .pink: return Color(red: 0.90, green: 0.30, blue: 0.60)
        case .purple: return Color(red: 0.55, green: 0.35, blue: 0.90)
        case .graphite: return Color(red: 0.45, green: 0.47, blue: 0.52)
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
