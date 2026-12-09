import Foundation

/// A keyboard shortcut as text, so developers can keep them in a JSON file:
/// "cmd+t", "cmd+shift+]", "ctrl+delete", "cmd+opt+left". Modifiers come first, in any order;
/// the key is last: one character, or one of `KeyBinding.namedKeys`.
public struct KeyBinding: Hashable, Sendable, Codable, CustomStringConvertible {
    public enum Modifier: String, CaseIterable, Sendable, Codable, Comparable {
        case ctrl, opt, shift, cmd
        public static func < (a: Modifier, b: Modifier) -> Bool { allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)! }
        var symbol: String { switch self { case .ctrl: "⌃"; case .opt: "⌥"; case .shift: "⇧"; case .cmd: "⌘" } }
    }

    public static let namedKeys: [String: String] = [
        "up": "↑", "down": "↓", "left": "←", "right": "→",
        "delete": "⌫", "forwarddelete": "⌦", "return": "↩", "space": "Space", "tab": "⇥",
        "escape": "⎋", "home": "↖", "end": "↘", "pageup": "⇞", "pagedown": "⇟",
    ]

    public var modifiers: Set<Modifier>
    /// One lowercase character, or a name from `namedKeys`.
    public var key: String

    public init(_ key: String, _ modifiers: Set<Modifier> = [.cmd]) {
        self.key = key.count == 1 ? key.lowercased() : key
        self.modifiers = modifiers
    }

    /// Parses "cmd+shift+t". Returns nil for anything malformed, unknown, or with no key.
    public init?(string: String) {
        let raw = string.trimmingCharacters(in: .whitespaces).lowercased()
        guard !raw.isEmpty else { return nil }
        // "+" itself as the key: "cmd++" or "cmd+shift++".
        var parts: [String]
        if raw.hasSuffix("++") { parts = raw.dropLast(2).split(separator: "+").map(String.init) + ["+"] }
        else if raw == "+" { parts = ["+"] }
        else { parts = raw.split(separator: "+", omittingEmptySubsequences: false).map(String.init) }
        guard let last = parts.popLast(), !last.isEmpty else { return nil }
        var mods = Set<Modifier>()
        for p in parts {
            switch p {
            case "cmd", "command", "⌘": mods.insert(.cmd)
            case "shift", "⇧": mods.insert(.shift)
            case "opt", "option", "alt", "⌥": mods.insert(.opt)
            case "ctrl", "control", "⌃": mods.insert(.ctrl)
            default: return nil
            }
        }
        if last.count == 1 {
            guard let s = last.unicodeScalars.first, !CharacterSet.controlCharacters.contains(s), !CharacterSet.whitespaces.contains(s) else { return nil }
        } else if Self.namedKeys[last] == nil {
            return nil
        }
        self.init(last, mods)
    }

    /// The text form, modifiers in a fixed order: "ctrl+opt+shift+cmd+key".
    public var description: String { (modifiers.sorted().map(\.rawValue) + [key]).joined(separator: "+") }

    /// As macOS menus show it: "⌃⌥⇧⌘K".
    public var display: String {
        modifiers.sorted().map(\.symbol).joined() + (Self.namedKeys[key] ?? key.uppercased())
    }

    /// A shortcut with no ⌘, ⌃ or ⌥ would steal ordinary typing.
    public var isUsable: Bool { !modifiers.isDisjoint(with: [.cmd, .ctrl, .opt]) }

    public init(from decoder: Decoder) throws {
        let s = try decoder.singleValueContainer().decode(String.self)
        guard let b = KeyBinding(string: s) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not a shortcut: \(s)"))
        }
        self = b
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(description)
    }
}

/// The developer-editable file of shortcut overrides: action id → "cmd+k", or null to turn a
/// default shortcut off. Unknown ids and malformed values are reported, never fatal.
public enum ShortcutFile {
    public struct Loaded: Sendable {
        public var bindings: [String: KeyBinding?] = [:]
        public var problems: [String] = []
    }

    public static func parse(_ data: Data, knownIDs: Set<String>) -> Loaded {
        var out = Loaded()
        guard let obj = try? JSONSerialization.jsonObject(with: data), let dict = obj as? [String: Any] else {
            out.problems.append("The file is not a JSON object of action → shortcut.")
            return out
        }
        for (id, value) in dict.sorted(by: { $0.key < $1.key }) {
            guard knownIDs.contains(id) else { out.problems.append("Unknown action “\(id)”."); continue }
            if value is NSNull { out.bindings[id] = .some(nil); continue }
            guard let s = value as? String, let b = KeyBinding(string: s) else {
                out.problems.append("“\(id)”: not a shortcut (\(value)). Use e.g. \"cmd+shift+k\", or null to turn it off.")
                continue
            }
            guard b.isUsable else { out.problems.append("“\(id)”: \(s) needs ⌘, ⌃ or ⌥."); continue }
            out.bindings[id] = .some(b)
        }
        return out
    }

    public static func encode(_ bindings: [String: KeyBinding?]) throws -> Data {
        var dict: [String: Any] = [:]
        for (k, v) in bindings { dict[k] = v.map { $0.description as Any } ?? NSNull() }
        return try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
    }
}
