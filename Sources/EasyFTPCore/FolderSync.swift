import Foundation

/// Folder Sync's path arithmetic, shared by both sides.
public enum FolderSync {
    /// `path` below `base`: "" for the base itself, nil when outside it. Matches whole path
    /// components only, so /site2 is not inside /site. Both paths must already be normalised.
    public static func relative(_ path: String, base: String) -> String? {
        if path == base { return "" }
        let prefix = base.hasSuffix("/") ? base : base + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let rel = String(path.dropFirst(prefix.count))
        // A relative part that climbs out (should not survive normalising) is refused.
        guard !rel.split(separator: "/").contains("..") else { return nil }
        return rel
    }
}
