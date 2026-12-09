import Foundation

/// "Download to the Bin before deleting": copies what is about to be deleted on a host into a
/// local folder, which the app then moves to the macOS Bin. The delete goes ahead only if every
/// file was copied in full, so a failed backup never loses data.
public enum RemoteBackup {
    public struct Summary: Sendable, Equatable {
        public var files = 0
        public var folders = 0
        public var bytes: Int64 = 0
        /// Links are not followed (they could point anywhere); they are deleted, not copied.
        public var skippedLinks = 0
        public init() {}
    }

    /// The folder the backup is staged in before it goes to the Bin.
    public static var stagingRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CloudScale Easy FTP/Deleted", isDirectory: true)
    }

    /// A new, empty staging folder named after the host and time, e.g.
    /// "Deleted from Build server 2026-12-09 10.42.07".
    public static func makeStagingFolder(host: String, prefix: String = "Deleted from") throws -> URL {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        var safeHost = host.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != "/" && $0 != ":" }
            .map(String.init).joined()
        if safeHost.isEmpty { safeHost = "host" }
        let dir = stagingRoot.appendingPathComponent("\(prefix) \(safeHost.prefix(60)) \(f.string(from: Date()))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Copies `entry` (a file, or a folder and everything in it) into `dir`.
    /// - Parameter maxBytes: refuse (throws) once more than this would be copied.
    public static func copy(_ entry: DirectoryEntry, backend b: RemoteBackend, cancel: CancelToken,
                            into dir: URL, maxBytes: Int64, summary: inout Summary, depth: Int = 0) throws {
        try cancel.check()
        guard depth < 64 else { throw FTPError.unsupported("The folder is nested too deeply to back up safely.") }
        guard RemotePath.isSafeName(entry.name) else {
            throw FTPError.invalidPath("“\(entry.name)” cannot be saved on this Mac, so it was not backed up.")
        }
        let dest = dir.appendingPathComponent(entry.name, isDirectory: entry.kind == .directory)
        guard LocalPath.isInside(dest, root: dir) else { throw FTPError.invalidPath("Refusing to write outside the backup folder.") }
        switch entry.kind {
        case .directory:
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: false)
            summary.folders += 1
            for child in try b.list(entry.path, cancel: cancel) {
                try copy(child, backend: b, cancel: cancel, into: dest, maxBytes: maxBytes, summary: &summary, depth: depth + 1)
            }
        case .symlink:
            summary.skippedLinks += 1
        default:
            guard FileManager.default.createFile(atPath: dest.path, contents: nil) else {
                throw FTPError.local("Could not create \(dest.lastPathComponent) in the backup folder.")
            }
            let h = try FileHandle(forWritingTo: dest)
            defer { try? h.close() }
            var written: Int64 = 0
            try b.read(entry.path, offset: 0, cancel: cancel) { buf in
                written += Int64(buf.count)
                if summary.bytes + written > maxBytes {
                    throw FTPError.unsupported("The backup would be larger than \(ByteFormat.string(maxBytes)), so nothing was deleted.")
                }
                try h.write(contentsOf: Data(buf))
            }
            if let expected = entry.size, written != expected {
                throw FTPError.verificationFailed("Backed up \(written) of \(expected) bytes of \(entry.name), so nothing was deleted.")
            }
            summary.files += 1
            summary.bytes += written
        }
    }
}
