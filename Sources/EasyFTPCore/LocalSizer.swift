import Foundation

/// Sizes a set of Mac files and folders before an upload, so the user can see what a recursive
/// upload means and choose whether to include subfolders. Links are not followed.
public enum LocalSizer {
    public struct Measure: Sendable, Equatable {
        /// Everything, subfolders included.
        public var files = 0
        public var bytes: Int64 = 0
        /// Folders below the selected ones.
        public var subfolders = 0
        /// Only the selected files plus the files directly inside the selected folders.
        public var topLevelFiles = 0
        public var topLevelBytes: Int64 = 0
        public var selectedFolders = 0
        /// True when the walk stopped at `limit` items, so the totals are a lower bound.
        public var truncated = false
        public init() {}
    }

    public static func measure(_ paths: [String], limit: Int = 200_000) -> Measure {
        var m = Measure()
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]
        var seen = 0
        for p in paths {
            let url = URL(fileURLWithPath: p)
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isSymbolicLink != true else { continue }
            if v.isRegularFile == true {
                let n = Int64(v.fileSize ?? 0)
                m.files += 1; m.bytes += n; m.topLevelFiles += 1; m.topLevelBytes += n
                continue
            }
            guard v.isDirectory == true else { continue }
            m.selectedFolders += 1
            let rootDepth = url.standardizedFileURL.pathComponents.count
            guard let en = fm.enumerator(at: url, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true }) else { continue }
            while let item = en.nextObject() as? URL {
                seen += 1
                if seen > limit { m.truncated = true; return m }
                guard let rv = try? item.resourceValues(forKeys: Set(keys)), rv.isSymbolicLink != true else { continue }
                let direct = item.standardizedFileURL.pathComponents.count == rootDepth + 1
                if rv.isDirectory == true {
                    m.subfolders += 1
                } else if rv.isRegularFile == true {
                    let n = Int64(rv.fileSize ?? 0)
                    m.files += 1; m.bytes += n
                    if direct { m.topLevelFiles += 1; m.topLevelBytes += n }
                }
            }
        }
        return m
    }
}
