import AppKit
import EasyFTPCore
import Foundation
import SwiftUI

enum Side: String, Codable { case local, remote }

enum SortKey: String, Codable, CaseIterable { case name, size, modified, kind, permissions }

/// Finder's four ways of looking at a folder.
enum ViewMode: String, Codable, CaseIterable, Identifiable {
    case icons, list, columns, gallery
    var id: String { rawValue }
    var title: String {
        switch self {
        case .icons: return "as Icons"
        case .list: return "as List"
        case .columns: return "as Columns"
        case .gallery: return "as Gallery"
        }
    }
    var symbol: String {
        switch self {
        case .icons: return "square.grid.2x2"
        case .list: return "list.bullet"
        case .columns: return "rectangle.split.3x1"
        case .gallery: return "squares.below.rectangle"
        }
    }
    var shortcut: Character {
        switch self { case .icons: return "1"; case .list: return "2"; case .columns: return "3"; case .gallery: return "4" }
    }
}

/// One file browser: its folder, history, listing, filter, sort and selection. Independent per
/// pane and per tab; nothing here is shared with transfers, which snapshot paths at submission.
@MainActor
@Observable
final class PaneModel {
    let side: Side
    var path: String
    var back: [String] = []
    var forward: [String] = []
    var entries: [DirectoryEntry] = [] { didSet { if !settingListing { resort() } } }
    // A change of filter only re-filters the sorted listing; a change of order re-sorts it once.
    var filter = "" { didSet { if filter != oldValue { refilter() } } }
    var sortKey: SortKey = .name { didSet { if sortKey != oldValue { arrangementChanged() } } }
    var ascending = true { didSet { if ascending != oldValue { arrangementChanged() } } }
    var showHidden = UserDefaults.standard.bool(forKey: Pref.showHidden) { didSet { if showHidden != oldValue { arrangementChanged() } } }
    var foldersFirst = UserDefaults.standard.bool(forKey: Pref.foldersFirst) { didSet { if foldersFirst != oldValue { arrangementChanged() } } }
    /// The listing with the hidden-file rule and sort applied, before the filter.
    @ObservationIgnored private var sorted: [DirectoryEntry] = []
    @ObservationIgnored private var settingListing = false
    /// Folders the column view has listed, already arranged, and the raw listings behind them.
    private(set) var columnLists: [String: [DirectoryEntry]] = [:]
    @ObservationIgnored private var columnRaw: [String: [DirectoryEntry]] = [:]
    private static let columnCacheLimit = 40
    var selection: Set<String> = []
    var viewMode: ViewMode { didSet { UserDefaults.standard.set(viewMode.rawValue, forKey: "viewMode.\(side.rawValue)") } }
    /// The last item clicked, for shift-click ranges in the icon and gallery views.
    var anchor: String?
    var loading = false
    var error: FTPError?
    var editingPath = false
    var lastLoaded: Date?
    /// A short message over the listing, such as a Folder Sync that could not follow.
    var notice: String?
    var noticeIsWarning = true
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    private(set) var displayed: [DirectoryEntry] = []
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored var lister: ((String) async throws -> [DirectoryEntry])?

    init(side: Side, path: String) {
        self.side = side
        self.path = path
        self.viewMode = ViewMode(rawValue: UserDefaults.standard.string(forKey: "viewMode.\(side.rawValue)") ?? "") ?? .list
    }

    /// Finder-style click: plain selects one, ⌘ toggles, ⇧ extends from the anchor.
    func click(_ e: DirectoryEntry) {
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) {
            if selection.contains(e.id) { selection.remove(e.id) } else { selection.insert(e.id) }
            anchor = e.id
        } else if flags.contains(.shift), let a = anchor, let i = displayed.firstIndex(where: { $0.id == a }),
                  let j = displayed.firstIndex(where: { $0.id == e.id }) {
            selection = Set(displayed[min(i, j)...max(i, j)].map(\.id))
        } else {
            selection = [e.id]
            anchor = e.id
        }
    }

    /// Moves a single selection by `delta` places (arrow keys in the icon and gallery views).
    func moveSelection(_ delta: Int) {
        guard !displayed.isEmpty else { return }
        let current = displayed.firstIndex { selection.contains($0.id) } ?? (delta > 0 ? -1 : displayed.count)
        let next = max(0, min(displayed.count - 1, current + delta))
        selection = [displayed[next].id]
        anchor = displayed[next].id
    }

    var selectedEntries: [DirectoryEntry] { displayed.filter { selection.contains($0.id) } }

    var summary: String {
        let files = entries.filter { !$0.isDirectory }.count
        let dirs = entries.count - files
        let sel = selectedEntries
        if !sel.isEmpty {
            let bytes = sel.compactMap(\.size).reduce(0, +)
            return "\(sel.count) of \(displayed.count) selected · \(ByteFormat.string(bytes))"
        }
        let hidden = entries.count - displayed.count
        return "\(dirs) folders, \(files) files" + (hidden > 0 ? " · \(hidden) hidden" : "")
    }

    /// How a listing is ordered: everything except the filter. Sendable, so a big folder can
    /// be sorted off the main thread.
    struct Arrangement: Equatable, Sendable {
        var showHidden: Bool
        var foldersFirst: Bool
        var sortKey: SortKey
        var ascending: Bool
    }

    var arrangement: Arrangement { Arrangement(showHidden: showHidden, foldersFirst: foldersFirst, sortKey: sortKey, ascending: ascending) }

    /// Re-sorts and re-filters the listing.
    func rebuild() { resort() }

    private func resort() {
        sorted = Self.arrange(entries, arrangement)
        refilter()
    }

    private func refilter() {
        let f = filter.trimmingCharacters(in: .whitespaces)
        var list = sorted
        if !f.isEmpty {
            if f.contains("*") || f.contains("?") {
                let pattern = f.lowercased()
                list = list.filter { fnmatch(pattern, $0.name.lowercased(), 0) == 0 }
            } else {
                list = list.filter { $0.name.localizedCaseInsensitiveContains(f) }
            }
        }
        displayed = list
        if !selection.isEmpty { selection = selection.intersection(Set(list.map(\.id))) }
    }

    private func arrangementChanged() {
        resort()
        let a = arrangement
        columnLists = columnRaw.mapValues { Self.arrange($0, a) }
    }

    /// Keeps a folder's listing for the column view, arranged the same way as the current one.
    func cacheColumn(_ dir: String, _ raw: [DirectoryEntry]) {
        if columnRaw[dir] == nil, columnRaw.count >= Self.columnCacheLimit {
            columnRaw.removeAll()
            columnLists.removeAll()
        }
        columnRaw[dir] = raw
        columnLists[dir] = Self.arrange(raw, arrangement)
    }

    /// Hidden-file rule and the sort, for any listing.
    nonisolated static func arrange(_ input: [DirectoryEntry], _ arrangement: Arrangement) -> [DirectoryEntry] {
        var list = input
        if !arrangement.showHidden { list = list.filter { !$0.isHidden } }
        let asc = arrangement.ascending
        let key = arrangement.sortKey
        let ff = arrangement.foldersFirst
        list.sort { a, b in
            if ff {
                let ad = a.isDirectory || a.targetIsDirectory, bd = b.isDirectory || b.targetIsDirectory
                if ad != bd { return ad }
            }
            let r: Bool
            switch key {
            case .name: r = NaturalSort.less(a.name, b.name)
            case .size: r = (a.size ?? -1) == (b.size ?? -1) ? NaturalSort.less(a.name, b.name) : (a.size ?? -1) < (b.size ?? -1)
            case .modified: r = (a.modified ?? .distantPast) == (b.modified ?? .distantPast) ? NaturalSort.less(a.name, b.name) : (a.modified ?? .distantPast) < (b.modified ?? .distantPast)
            case .kind: r = a.kindDescription == b.kindDescription ? NaturalSort.less(a.name, b.name) : a.kindDescription < b.kindDescription
            case .permissions: r = (a.permissions ?? "") == (b.permissions ?? "") ? NaturalSort.less(a.name, b.name) : (a.permissions ?? "") < (b.permissions ?? "")
            }
            return asc ? r : !r
        }
        return list
    }

    func toggleSort(_ k: SortKey) {
        if sortKey == k { ascending.toggle() } else { sortKey = k; ascending = true }
    }

    // MARK: navigation

    func go(_ newPath: String, recordHistory: Bool = true) {
        let p = side == .remote ? RemotePath.normalize(newPath.isEmpty ? "/" : newPath) : (newPath as NSString).standardizingPath
        if recordHistory && p != path {
            back.append(path)
            if back.count > 100 { back.removeFirst() }
            forward.removeAll()
        }
        path = p
        selection = []
        filter = ""
        reload()
    }

    func flash(_ message: String, seconds: Double = 5, warning: Bool = true) {
        notice = message
        noticeIsWarning = warning
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    func goBack() {
        guard let p = back.popLast() else { return }
        forward.append(path)
        path = p
        reload()
    }

    func goForward() {
        guard let p = forward.popLast() else { return }
        back.append(path)
        path = p
        reload()
    }

    func goUp() {
        let parent = side == .remote ? RemotePath.parent(path) : (path as NSString).deletingLastPathComponent
        if parent != path { go(parent) }
    }

    func parentPath(of p: String) -> String {
        side == .remote ? RemotePath.parent(p) : (p as NSString).deletingLastPathComponent
    }

    var parentPath: String { side == .remote ? RemotePath.parent(path) : (path as NSString).deletingLastPathComponent }

    func childPath(_ name: String) -> String {
        side == .remote ? RemotePath.join(path, name) : (path as NSString).appendingPathComponent(name)
    }

    func reload() {
        loadTask?.cancel()
        guard let lister else { return }
        let target = path
        loading = true
        error = nil
        let arrangement = self.arrangement
        let previous = (entries, arrangement)
        loadTask = Task { [weak self] in
            do {
                let list = try await lister(target)
                // Sorting a big folder (and spotting an unchanged one, as a download batch reloads
                // its destination often) happens off the main thread.
                let sorted: [DirectoryEntry]? = await Task.detached(priority: .userInitiated) {
                    list == previous.0 && arrangement == previous.1 ? nil : PaneModel.arrange(list, arrangement)
                }.value
                guard let self, !Task.isCancelled, self.path == target else { return }
                if let sorted { self.setListing(list, sorted: sorted, arrangement: arrangement) }
                self.loading = false
                self.lastLoaded = Date()
            } catch {
                guard let self, !Task.isCancelled, self.path == target else { return }
                let e = error.asFTPError
                if case .cancelled = e { return }
                self.loading = false
                self.error = e
                self.entries = []
                Log.shared.warning("browse", "Could not list folder", ["side": .plain(self.side.rawValue), "path": .sensitive(target), "reason": .plain(e.detail)])
            }
        }
    }

    private func setListing(_ list: [DirectoryEntry], sorted: [DirectoryEntry], arrangement a: Arrangement) {
        settingListing = true
        entries = list
        settingListing = false
        if a == arrangement {
            self.sorted = sorted
            refilter()
        } else {
            resort()
        }
    }

    func clear() {
        loadTask?.cancel()
        entries = []
        selection = []
        loading = false
        error = nil
    }

    // MARK: local listing

    nonisolated static func listLocal(_ path: String) async throws -> [DirectoryEntry] {
        try await Task.detached(priority: .userInitiated) {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .isPackageKey, .isRegularFileKey]
            let items: [URL]
            do {
                items = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [])
            } catch {
                throw error.asFTPError
            }
            return items.map { u -> DirectoryEntry in
                let v = try? u.resourceValues(forKeys: Set(keys))
                let isLink = v?.isSymbolicLink == true
                let isDir = v?.isDirectory == true
                var targetDir = false
                if isLink {
                    var d: ObjCBool = false
                    targetDir = FileManager.default.fileExists(atPath: u.path, isDirectory: &d) && d.boolValue
                }
                let kind: EntryKind = isLink ? .symlink : isDir ? .directory : v?.isRegularFile == true ? .file : .other
                var perms: String?
                if let a = try? FileManager.default.attributesOfItem(atPath: u.path), let p = a[.posixPermissions] as? NSNumber {
                    perms = permissionString(p.uint32Value, kind: kind)
                }
                return DirectoryEntry(name: u.lastPathComponent, path: u.path, kind: kind,
                                      size: kind == .file ? Int64(v?.fileSize ?? 0) : nil, modified: v?.contentModificationDate,
                                      permissions: perms, targetIsDirectory: targetDir)
            }
        }.value
    }
}
