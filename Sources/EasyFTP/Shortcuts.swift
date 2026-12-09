import AppKit
import EasyFTPCore
import SwiftUI

/// Every command that can have a keyboard shortcut. The raw value is the id used in
/// shortcuts.json, so never rename one.
enum ShortcutAction: String, CaseIterable, Identifiable {
    // Tabs and hosts
    case newTab, newHost, editHost, connect, disconnect, closeTab, reopenTab, duplicateTab, renameTab
    case nextTab, previousTab, tab1, tab2, tab3, tab4, tab5, tab6, tab7, tab8, tab9
    // Navigation
    case goToPath, refresh, back, forward, enclosingFolder, goHome, focusMac, focusHost, otherPane, folderSync
    case toggleFavorite, favorite1, favorite2, favorite3, favorite4, favorite5, favorite6, favorite7, favorite8, favorite9
    // Files
    case upload, download, deleteSelection, newFolder, rename, copyPath, toggleHidden
    // Views
    case viewIcons, viewList, viewColumns, viewGallery
    // Queue
    case toggleQueue, retryFailed, cancelAll
    // SSH
    case openTerminal, openMacTerminal, runCommand, tunnels
    // Windows and help
    case showLog, shareLogs, permissions, checkUpdates, settingsShortcuts

    var id: String { rawValue }

    enum Group: String, CaseIterable { case tabs = "Tabs & Hosts", navigation = "Navigation", favourites = "Favourites", files = "Files", views = "Views", queue = "Transfers", ssh = "SSH", app = "App & Help" }

    var group: Group {
        switch self {
        case .newTab, .newHost, .editHost, .connect, .disconnect, .closeTab, .reopenTab, .duplicateTab, .renameTab,
             .nextTab, .previousTab, .tab1, .tab2, .tab3, .tab4, .tab5, .tab6, .tab7, .tab8, .tab9: return .tabs
        case .goToPath, .refresh, .back, .forward, .enclosingFolder, .goHome, .focusMac, .focusHost, .otherPane, .folderSync: return .navigation
        case .toggleFavorite, .favorite1, .favorite2, .favorite3, .favorite4, .favorite5, .favorite6, .favorite7, .favorite8, .favorite9: return .favourites
        case .upload, .download, .deleteSelection, .newFolder, .rename, .copyPath, .toggleHidden: return .files
        case .viewIcons, .viewList, .viewColumns, .viewGallery: return .views
        case .toggleQueue, .retryFailed, .cancelAll: return .queue
        case .openTerminal, .openMacTerminal, .runCommand, .tunnels: return .ssh
        case .showLog, .shareLogs, .permissions, .checkUpdates, .settingsShortcuts: return .app
        }
    }

    var title: String {
        switch self {
        case .newTab: "New Tab"
        case .newHost: "New Host…"
        case .editHost: "Edit Host…"
        case .connect: "Connect / Reconnect"
        case .disconnect: "Disconnect"
        case .closeTab: "Close Tab"
        case .reopenTab: "Reopen Closed Tab"
        case .duplicateTab: "Duplicate Tab"
        case .renameTab: "Rename Tab…"
        case .nextTab: "Next Tab"
        case .previousTab: "Previous Tab"
        case .goToPath: "Go to Path…"
        case .refresh: "Refresh"
        case .back: "Back"
        case .forward: "Forward"
        case .enclosingFolder: "Enclosing Folder"
        case .goHome: "Home Folder"
        case .focusMac: "Focus Mac Pane"
        case .focusHost: "Focus Host Pane"
        case .otherPane: "Switch to Other Pane"
        case .folderSync: "Folder Sync (This Tab)"
        case .toggleFavorite: "Add / Remove Favourite"
        case .upload: "Upload Selection to Host"
        case .download: "Download Selection to Mac"
        case .deleteSelection: "Delete Selection…"
        case .newFolder: "New Folder…"
        case .rename: "Rename…"
        case .copyPath: "Copy Path"
        case .toggleHidden: "Show / Hide Hidden Files"
        case .viewIcons: "View as Icons"
        case .viewList: "View as List"
        case .viewColumns: "View as Columns"
        case .viewGallery: "View as Gallery"
        case .toggleQueue: "Show / Hide Queue"
        case .retryFailed: "Retry Failed Transfers"
        case .cancelAll: "Cancel All Transfers"
        case .openTerminal: "Open Host in Terminal"
        case .openMacTerminal: "Open Mac Folder in Terminal"
        case .runCommand: "Run Command on Host…"
        case .tunnels: "Tunnels…"
        case .showLog: "Show Log"
        case .shareLogs: "Share Diagnostic Logs…"
        case .permissions: "Grant Permissions…"
        case .checkUpdates: "Check for Updates…"
        case .settingsShortcuts: "Keyboard Shortcuts…"
        default:
            if let n = tabNumber { "Tab \(n)" }
            else if let n = favoriteNumber { "Favourite \(n)" }
            else { rawValue }
        }
    }

    var tabNumber: Int? {
        guard rawValue.hasPrefix("tab"), let n = Int(rawValue.dropFirst(3)) else { return nil }
        return n
    }

    var favoriteNumber: Int? {
        guard rawValue.hasPrefix("favorite"), let n = Int(rawValue.dropFirst(8)) else { return nil }
        return n
    }

    var defaultBinding: KeyBinding? {
        func k(_ key: String, _ m: Set<KeyBinding.Modifier> = [.cmd]) -> KeyBinding { KeyBinding(key, m) }
        if let n = tabNumber { return k("\(n)") }
        if let n = favoriteNumber { return k("\(n)", [.ctrl]) }
        switch self {
        case .newTab: return k("t")
        case .newHost: return k("n")
        case .editHost: return k("e")
        case .connect: return k("k")
        case .disconnect: return k("k", [.cmd, .shift])
        case .closeTab: return k("w")
        case .reopenTab: return k("t", [.cmd, .shift])
        case .duplicateTab: return nil
        case .renameTab: return k("r", [.cmd, .shift])
        case .nextTab: return k("]", [.cmd, .shift])
        case .previousTab: return k("[", [.cmd, .shift])
        case .goToPath: return k("l")
        case .refresh: return k("r")
        case .back: return k("[")
        case .forward: return k("]")
        case .enclosingFolder: return k("up")
        case .goHome: return k("h", [.cmd, .shift])
        case .focusMac: return k("1", [.cmd, .opt])
        case .focusHost: return k("2", [.cmd, .opt])
        case .otherPane: return k("\\")
        case .folderSync: return k("s", [.cmd, .opt])
        case .toggleFavorite: return k("d")
        case .upload: return k("right", [.cmd, .opt])
        case .download: return k("left", [.cmd, .opt])
        case .deleteSelection: return k("delete", [.ctrl])
        case .newFolder: return k("n", [.cmd, .shift])
        case .rename: return k("r", [.cmd, .opt])
        case .copyPath: return k("c", [.cmd, .opt])
        case .toggleHidden: return k(".", [.cmd, .shift])
        case .viewIcons: return k("1", [.cmd, .ctrl])
        case .viewList: return k("2", [.cmd, .ctrl])
        case .viewColumns: return k("3", [.cmd, .ctrl])
        case .viewGallery: return k("4", [.cmd, .ctrl])
        case .toggleQueue: return k("j")
        case .retryFailed: return k("y", [.cmd, .opt])
        case .cancelAll: return k(".", [.cmd, .opt])
        case .openTerminal: return k("t", [.cmd, .ctrl])
        case .openMacTerminal: return k("t", [.cmd, .ctrl, .shift])
        case .runCommand: return k("e", [.cmd, .ctrl])
        case .tunnels: return nil
        case .showLog: return k("l", [.cmd, .opt])
        case .shareLogs: return nil
        case .permissions: return k("p", [.cmd, .opt])
        case .checkUpdates: return nil
        case .settingsShortcuts: return k("k", [.cmd, .opt])
        default: return nil
        }
    }
}

/// The shortcuts in force: defaults, overridden by Settings → Shortcuts or by hand in
/// ~/Library/Application Support/CloudScale Easy FTP/shortcuts.json (only changed ones are
/// written: action id → "cmd+shift+k", or null to switch one off).
@MainActor @Observable
final class ShortcutStore {
    static let shared = ShortcutStore()

    private(set) var overrides: [String: KeyBinding?] = [:]
    private(set) var problems: [String] = []

    static var fileURL: URL { AppPaths.support.appendingPathComponent("shortcuts.json") }

    init() { reload() }

    func binding(_ a: ShortcutAction) -> KeyBinding? {
        if let o = overrides[a.rawValue] { return o }
        return a.defaultBinding
    }

    func isCustom(_ a: ShortcutAction) -> Bool { overrides[a.rawValue] != nil }

    /// For `.keyboardShortcut(_:)`: nil leaves the command without one.
    func shortcut(_ a: ShortcutAction) -> KeyboardShortcut? { binding(a).flatMap(Self.keyboardShortcut) }

    func set(_ a: ShortcutAction, _ b: KeyBinding?) {
        if b == a.defaultBinding { overrides[a.rawValue] = nil } else { overrides[a.rawValue] = .some(b) }
        save()
    }

    func reset(_ a: ShortcutAction) { overrides[a.rawValue] = nil; save() }
    func resetAll() { overrides = [:]; save() }

    /// Other actions using the same keys.
    func conflicts(_ a: ShortcutAction) -> [ShortcutAction] {
        guard let b = binding(a) else { return [] }
        return ShortcutAction.allCases.filter { $0 != a && binding($0) == b }
    }

    func reload() {
        problems = []
        guard let data = try? Data(contentsOf: Self.fileURL) else { overrides = [:]; return }
        let loaded = ShortcutFile.parse(data, knownIDs: Set(ShortcutAction.allCases.map(\.rawValue)))
        overrides = loaded.bindings
        problems = loaded.problems
        for p in problems { Log.shared.warning("shortcuts", "Ignored a line in shortcuts.json", ["problem": .plain(p)]) }
        Log.shared.info("shortcuts", "Shortcuts loaded", ["custom": .plain(String(overrides.count))])
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: AppPaths.support, withIntermediateDirectories: true)
            try ShortcutFile.encode(overrides).write(to: Self.fileURL, options: .atomic)
            problems = []
        } catch {
            Log.shared.error("shortcuts", "Could not save shortcuts.json", error: error)
        }
    }

    /// The whole set, defaults included, for exporting or editing by hand.
    func exportAll() throws -> Data {
        var all: [String: KeyBinding?] = [:]
        for a in ShortcutAction.allCases { all[a.rawValue] = .some(binding(a)) }
        return try ShortcutFile.encode(all)
    }

    func importFile(_ url: URL) throws {
        let data = try Data(contentsOf: url)
        let loaded = ShortcutFile.parse(data, knownIDs: Set(ShortcutAction.allCases.map(\.rawValue)))
        var merged: [String: KeyBinding?] = [:]
        for (id, b) in loaded.bindings {
            if let a = ShortcutAction(rawValue: id), b == a.defaultBinding { continue }
            merged[id] = b
        }
        overrides = merged
        save()
        problems = loaded.problems
    }

    static func keyboardShortcut(_ b: KeyBinding) -> KeyboardShortcut? {
        let key: KeyEquivalent
        switch b.key {
        case "up": key = .upArrow
        case "down": key = .downArrow
        case "left": key = .leftArrow
        case "right": key = .rightArrow
        case "delete": key = .delete
        case "forwarddelete": key = .deleteForward
        case "return": key = .return
        case "space": key = .space
        case "tab": key = .tab
        case "escape": key = .escape
        case "home": key = .home
        case "end": key = .end
        case "pageup": key = .pageUp
        case "pagedown": key = .pageDown
        default:
            guard let c = b.key.first, b.key.count == 1 else { return nil }
            key = KeyEquivalent(c)
        }
        var m: EventModifiers = []
        if b.modifiers.contains(.cmd) { m.insert(.command) }
        if b.modifiers.contains(.shift) { m.insert(.shift) }
        if b.modifiers.contains(.opt) { m.insert(.option) }
        if b.modifiers.contains(.ctrl) { m.insert(.control) }
        return KeyboardShortcut(key, modifiers: m)
    }

    /// Turns a key press from the recorder into a binding; nil for a bare modifier.
    static func binding(from e: NSEvent) -> KeyBinding? {
        let named: [UInt16: String] = [126: "up", 125: "down", 123: "left", 124: "right", 51: "delete", 117: "forwarddelete",
                                       36: "return", 76: "return", 49: "space", 48: "tab", 53: "escape", 115: "home",
                                       119: "end", 116: "pageup", 121: "pagedown"]
        var mods = Set<KeyBinding.Modifier>()
        let f = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if f.contains(.command) { mods.insert(.cmd) }
        if f.contains(.shift) { mods.insert(.shift) }
        if f.contains(.option) { mods.insert(.opt) }
        if f.contains(.control) { mods.insert(.ctrl) }
        if let n = named[e.keyCode] { return KeyBinding(n, mods) }
        guard let ch = (e.characters(byApplyingModifiers: []) ?? e.charactersIgnoringModifiers)?.lowercased(), ch.count == 1,
              let s = ch.unicodeScalars.first, !CharacterSet.controlCharacters.contains(s) else { return nil }
        return KeyBinding(ch, mods)
    }
}

extension View {
    /// `.keyboardShortcut` from the user's configured shortcuts.
    func shortcut(_ a: ShortcutAction) -> some View {
        keyboardShortcut(ShortcutStore.shared.shortcut(a))
    }
}
