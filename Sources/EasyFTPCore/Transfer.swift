import CryptoKit
import Foundation

public enum TransferDirection: String, Codable, Sendable {
    case upload, download
    public var verb: String { self == .upload ? "Upload" : "Download" }
}

public enum JobState: String, Codable, Sendable, CaseIterable {
    case pending, scanning, connecting, waitingForDecision, transferring, verifying
    case completed, skipped, interrupted, failed, cancelled

    public var isTerminal: Bool {
        switch self {
        case .completed, .skipped, .failed, .cancelled, .interrupted: return true
        default: return false
        }
    }
    public var isActive: Bool {
        switch self {
        case .scanning, .connecting, .waitingForDecision, .transferring, .verifying: return true
        default: return false
        }
    }

    public var label: String {
        switch self {
        case .pending: return "Waiting"
        case .scanning: return "Scanning folder"
        case .connecting: return "Connecting"
        case .waitingForDecision: return "Needs your decision"
        case .transferring: return "Transferring"
        case .verifying: return "Verifying"
        case .completed: return "Done"
        case .skipped: return "Skipped"
        case .interrupted: return "Interrupted"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        }
    }
}

public enum ConflictPolicy: String, Codable, Sendable, CaseIterable, Identifiable {
    case ask, skip, rename, replace
    public var id: String { rawValue }
    public var name: String { rawValue.capitalized }
}

public enum ConflictDecision: String, Sendable, Codable {
    case skip, rename, replace, cancelBatch
}

public struct ConflictInfo: Sendable, Identifiable {
    public let id = UUID()
    public let direction: TransferDirection
    public let hostLabel: String
    public let sourcePath: String
    public let destinationPath: String
    public let sourceSize: Int64?
    public let sourceDate: Date?
    public let destinationSize: Int64?
    public let destinationDate: Date?
    public let destinationIsDirectory: Bool
    public let remaining: Int
}

/// Asks the person what to do about a file that already exists. One question at a time.
public protocol ConflictResolver: AnyObject, Sendable {
    func resolve(_ c: ConflictInfo) async -> (ConflictDecision, applyToBatch: Bool)
}

/// What the person asked for, captured at submission: the endpoints, paths and profile are
/// frozen here, so switching tabs, folders or editing the profile cannot redirect it.
public struct TransferPlan: Codable, Sendable {
    public var direction: TransferDirection
    public var profile: HostProfile
    public var sources: [String]
    public var destination: String
    public var submitted: Date
}

public struct TransferBatch: Codable, Sendable, Identifiable {
    public var id: UUID
    public var plan: TransferPlan
    public var policy: ConflictPolicy
    /// Symlinks and special files we did not follow, shown to the person.
    public var skippedLinks: [String]
    public var scanError: String?
    public var scanning: Bool
}

public struct TransferJob: Codable, Sendable, Identifiable, Equatable {
    public enum Kind: String, Codable, Sendable { case file, directory }

    public var id: UUID
    public var batchID: UUID
    public var direction: TransferDirection
    public var kind: Kind
    public var localPath: String
    public var remotePath: String
    public var profile: HostProfile
    /// Waits for this job (its parent folder) to finish first.
    public var dependsOn: UUID?
    public var state: JobState
    public var bytesDone: Int64
    public var totalBytes: Int64?
    public var bytesPerSecond: Double
    public var errorTitle: String?
    public var errorDetail: String?
    public var errorSuggestion: String?
    /// What was actually checked, e.g. "Size matched (3.1 MB)". Never claims a hash check
    /// that did not happen.
    public var verification: String?
    public var note: String?
    public var created: Date
    public var started: Date?
    public var finished: Date?
    public var attempts: Int
    /// Partial file kept for a resume, with the source identity it was taken from.
    public var partialPath: String?
    public var sourceSize: Int64?
    public var sourceModified: Date?
    /// When the person chose Replace (or Rename's new name) for this file.
    public var replaceApproved: Bool

    public var name: String {
        direction == .upload ? (localPath as NSString).lastPathComponent : RemotePath.name(remotePath)
    }
    public var sourcePath: String { direction == .upload ? localPath : remotePath }
    public var destinationPath: String { direction == .upload ? remotePath : localPath }

    public var fraction: Double? {
        guard let t = totalBytes, t > 0 else { return state == .completed ? 1 : nil }
        return min(1, Double(bytesDone) / Double(t))
    }

    public var eta: Double? {
        guard let t = totalBytes, bytesPerSecond > 0, state == .transferring else { return nil }
        return Double(t - bytesDone) / bytesPerSecond
    }
}

/// The blocking, per-file work, run on a connection's own thread.
enum TransferEngine {
    static let partialMarker = ".easyftp-"

    static func tempName(for name: String, id: UUID) -> String {
        ".\(name)\(partialMarker)\(id.uuidString.prefix(8).lowercased()).part"
    }

    struct Progress {
        let report: (Int64) -> Void
    }

    // MARK: upload

    /// - Parameter temporaryName: write under a hidden temporary name and rename it into place
    ///   when complete (the default). False writes straight to the final name, for servers or
    ///   workflows where a rename is not allowed; a failed upload then leaves a partial file.
    static func upload(_ job: TransferJob, backend b: RemoteBackend, cancel: CancelToken, temporaryName: Bool = true, verifyHash: Bool = false,
                       progress: @escaping (Int64) -> Void,
                       phase: (JobState) -> Void) throws -> (verification: String, partial: String?) {
        let fm = FileManager.default
        let localURL = URL(fileURLWithPath: job.localPath)
        let attrs: [FileAttributeKey: Any]
        do { attrs = try fm.attributesOfItem(atPath: job.localPath) } catch { throw error.asFTPError }
        guard (attrs[.type] as? FileAttributeType) == .typeRegular else {
            throw FTPError.unsupported("\(localURL.lastPathComponent) is not a regular file.")
        }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = attrs[.modificationDate] as? Date
        if let s = job.sourceSize, let m = job.sourceModified, s != size || abs((mtime ?? .distantPast).timeIntervalSince(m)) > 1 {
            throw FTPError.sourceChanged("\(localURL.lastPathComponent) changed since it was queued (size or date differ). Retry to start over.")
        }
        let caps = b.capabilities
        let final = job.remotePath
        let dir = RemotePath.parent(final)
        let name = RemotePath.name(final)
        guard RemotePath.isSafeName(name) else { throw FTPError.invalidPath(name) }
        let safe = caps.contains(.safeCommit) && temporaryName
        let temp = safe ? (job.partialPath ?? RemotePath.join(dir, tempName(for: name, id: job.id))) : final

        // Resume only with an unchanged source and a partial no longer than it.
        var offset: Int64 = 0
        if safe, caps.contains(.resume), job.partialPath == temp, let p = try? b.exists(temp), let ps = p.size, ps <= size, ps > 0 {
            offset = ps
            Log.shared.info("transfer", "Resuming upload", ["file": .sensitive(name), "offset": .plain(String(ps))])
        }

        guard let fh = FileHandle(forReadingAtPath: job.localPath) else {
            throw FTPError.permissionDenied("Could not open \(localURL.lastPathComponent) for reading.")
        }
        defer { try? fh.close() }
        if offset > 0 { try fh.seek(toOffset: UInt64(offset)) }
        var sent = offset
        var lastReport = Date.distantPast
        progress(sent)
        phase(.transferring)
        do {
            try b.write(temp, offset: offset, size: size, mtime: mtime, cancel: cancel) { buf in
                // Straight into the backend's buffer: no Data allocated and copied per chunk.
                var n: Int
                repeat { n = Darwin.read(fh.fileDescriptor, buf.baseAddress, buf.count) } while n < 0 && errno == EINTR
                if n < 0 { throw FTPError.local("Could not read \(localURL.lastPathComponent): \(String(cString: strerror(errno))).") }
                sent += Int64(n)
                if Date().timeIntervalSince(lastReport) > 0.1 { lastReport = Date(); progress(sent) }
                return n
            }
        } catch {
            let e = error.asFTPError
            // A partial worth resuming is kept aside; anything else is removed.
            if safe && e.isTransient && caps.contains(.resume) { throw PartialKept(error: e, partial: temp) }
            if safe { try? b.remove(temp, isDirectory: false) }
            throw e
        }
        progress(sent)
        guard sent == size else {
            if safe { try? b.remove(temp, isDirectory: false) }
            throw FTPError.sourceChanged("\(name) changed while it was being read (\(sent) of \(size) bytes).")
        }

        phase(.verifying)
        var verification = "Sent \(ByteFormat.string(size)); server size not checkable"
        if caps.contains(.stat) {
            let st = try b.stat(temp)
            guard st.size == size else {
                if safe {
                    try? b.remove(temp, isDirectory: false)
                    throw FTPError.verificationFailed("The server has \(ByteFormat.string(st.size)) of \(ByteFormat.string(size)) for \(name). The partial file was removed and nothing was replaced.")
                }
                throw FTPError.verificationFailed("The server has \(ByteFormat.string(st.size)) of \(ByteFormat.string(size)) for \(name). It was written under its real name (temporary names are off), so the incomplete file is on the server. Retry the upload.")
            }
            verification = "Size matched (\(ByteFormat.string(size)))"
        }
        if verifyHash, let remote = b.remoteSHA256(temp, size: size, cancel: cancel) {
            try cancel.check()
            let local = try localSHA256(job.localPath, cancel: cancel)
            guard remote == local else {
                if safe {
                    try? b.remove(temp, isDirectory: false)
                    throw FTPError.verificationFailed("The SHA-256 of \(name) on the server does not match this Mac's copy. The upload was removed and nothing was replaced. Retry the upload.")
                }
                throw FTPError.verificationFailed("The SHA-256 of \(name) on the server does not match this Mac's copy. It was written under its real name (temporary names are off), so the damaged file is on the server. Retry the upload.")
            }
            verification = "SHA-256 matched (\(ByteFormat.string(size)))"
        } else if verifyHash, caps.contains(.verifyHash) {
            verification += "; host can’t compute SHA-256"
        }

        if temp != final {
            try commitRemote(temp: temp, final: final, approved: job.replaceApproved, backend: b, id: job.id)
        }
        if let mtime, caps.contains(.setTimes) { try? b.setModified(final, date: mtime) }
        return (verification, nil)
    }

    /// Renames the finished temporary file into place. An existing file is moved aside first and
    /// restored if the rename fails, so a failed replacement never loses the original.
    static func commitRemote(temp: String, final: String, approved: Bool, backend b: RemoteBackend, id: UUID) throws {
        if let existing = try b.exists(final) {
            // Revalidated immediately before overwriting.
            guard approved else {
                throw FTPError.alreadyExists("\(RemotePath.name(final)) appeared on the server while uploading. The upload is kept as \(RemotePath.name(temp)).")
            }
            guard existing.kind != .directory else {
                try? b.remove(temp, isDirectory: false)
                throw FTPError.alreadyExists("A folder named \(RemotePath.name(final)) is in the way.")
            }
            let aside = RemotePath.join(RemotePath.parent(final), ".\(RemotePath.name(final))\(partialMarker)old-\(id.uuidString.prefix(8).lowercased())")
            try b.rename(final, aside)
            do {
                try b.rename(temp, final)
            } catch {
                do { try b.rename(aside, final) } catch {
                    Log.shared.fault("transfer", "Could not restore the original after a failed replace", ["original": .sensitive(aside)])
                    throw FTPError.verificationFailed("Replacing failed and the original could not be put back; it is kept as \(RemotePath.name(aside)).")
                }
                throw error.asFTPError
            }
            do { try b.remove(aside, isDirectory: false) } catch {
                Log.shared.warning("transfer", "Replaced, but the old copy could not be removed", ["old": .sensitive(aside)])
            }
        } else {
            try b.rename(temp, final)
        }
    }

    // MARK: download

    static func download(_ job: TransferJob, backend b: RemoteBackend, root: URL?, cancel: CancelToken, verifyHash: Bool = false,
                         progress: @escaping (Int64) -> Void, phase: (JobState) -> Void) throws -> (verification: String, partial: String?) {
        let fm = FileManager.default
        let finalURL = URL(fileURLWithPath: job.localPath)
        let name = finalURL.lastPathComponent
        guard RemotePath.isSafeName(name) else { throw FTPError.invalidPath(name) }
        if let root, !LocalPath.isInside(finalURL.deletingLastPathComponent(), root: root) {
            throw FTPError.invalidPath("\(name) would be written outside the folder you chose.")
        }
        let caps = b.capabilities
        var remoteSize = job.sourceSize
        var remoteDate = job.sourceModified
        if caps.contains(.stat) {
            let st = try b.stat(job.remotePath)
            guard st.kind == .file || (st.kind == .symlink && !st.targetIsDirectory) else {
                throw FTPError.unsupported("\(RemotePath.name(job.remotePath)) is not a regular file.")
            }
            if let s = job.sourceSize, let ss = st.size, s != ss {
                throw FTPError.sourceChanged("\(name) changed on the server since it was queued. Retry to start over.")
            }
            remoteSize = st.size ?? remoteSize
            remoteDate = st.modified ?? remoteDate
        }
        let dir = finalURL.deletingLastPathComponent()
        let temp = job.partialPath.map { URL(fileURLWithPath: $0) } ?? dir.appendingPathComponent(tempName(for: name, id: job.id))
        var offset: Int64 = 0
        if caps.contains(.resume), job.partialPath != nil, let a = try? fm.attributesOfItem(atPath: temp.path),
           let ps = (a[.size] as? NSNumber)?.int64Value, let rs = remoteSize, ps <= rs, ps > 0 {
            offset = ps
            Log.shared.info("transfer", "Resuming download", ["file": .sensitive(name), "offset": .plain(String(ps))])
        } else {
            try? fm.removeItem(at: temp)
            guard fm.createFile(atPath: temp.path, contents: nil) else {
                throw FTPError.permissionDenied("Could not create a file in \(dir.lastPathComponent).")
            }
        }
        guard let fh = FileHandle(forWritingAtPath: temp.path) else { throw FTPError.permissionDenied("Could not write in \(dir.lastPathComponent).") }
        var got = offset
        var lastReport = Date.distantPast
        progress(got)
        phase(.transferring)
        do {
            if offset > 0 { try fh.truncate(atOffset: UInt64(offset)) }
            let limit = remoteSize
            try b.read(job.remotePath, offset: offset, cancel: cancel) { buf in
                // A server that keeps sending past the size it reported (or a link to
                // /dev/zero) must not fill the disk.
                if let limit, got + Int64(buf.count) > limit {
                    throw FTPError.verificationFailed("\(name) sent more data than its size on the server. The download was stopped.")
                }
                try fh.write(contentsOf: buf)
                got += Int64(buf.count)
                if Date().timeIntervalSince(lastReport) > 0.1 { lastReport = Date(); progress(got) }
            }
            try fh.synchronize()
            try fh.close()
        } catch {
            try? fh.close()
            let e = error.asFTPError
            if e.isTransient && caps.contains(.resume) { throw PartialKept(error: e, partial: temp.path) }
            try? fm.removeItem(at: temp)
            throw e
        }
        progress(got)
        phase(.verifying)
        var verification = "Received \(ByteFormat.string(got)); server size unknown"
        if let rs = remoteSize {
            guard got == rs else {
                try? fm.removeItem(at: temp)
                throw FTPError.verificationFailed("Received \(ByteFormat.string(got)) of \(ByteFormat.string(rs)) for \(name). Nothing was replaced.")
            }
            verification = "Size matched (\(ByteFormat.string(rs)))"
        }
        if verifyHash, let remote = b.remoteSHA256(job.remotePath, size: remoteSize, cancel: cancel) {
            try cancel.check()
            let local = try localSHA256(temp.path, cancel: cancel)
            guard remote == local else {
                try? fm.removeItem(at: temp)
                throw FTPError.verificationFailed("The SHA-256 of the downloaded \(name) does not match the server's. The download was removed and nothing was replaced. Retry the download.")
            }
            verification = "SHA-256 matched (\(ByteFormat.string(got)))"
        } else if verifyHash, remoteSize != nil, caps.contains(.verifyHash) {
            verification += "; host can’t compute SHA-256"
        }
        do {
            if fm.fileExists(atPath: finalURL.path) {
                guard job.replaceApproved else {
                    throw FTPError.alreadyExists("\(name) appeared on this Mac while downloading. The download is kept as \(temp.lastPathComponent).")
                }
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: finalURL.path, isDirectory: &isDir), isDir.boolValue {
                    throw FTPError.alreadyExists("A folder named \(name) is in the way.")
                }
                // Atomic: the original stays if the swap fails.
                _ = try fm.replaceItemAt(finalURL, withItemAt: temp, backupItemName: nil, options: [])
            } else {
                try fm.moveItem(at: temp, to: finalURL)
            }
        } catch let e as FTPError { throw e } catch { throw error.asFTPError }
        if let remoteDate { try? fm.setAttributes([.modificationDate: remoteDate], ofItemAtPath: finalURL.path) }
        return (verification, nil)
    }

    /// SHA-256 of a local file, read in 1 MB pieces.
    static func localSHA256(_ path: String, cancel: CancelToken) throws -> String {
        guard let fh = FileHandle(forReadingAtPath: path) else {
            throw FTPError.permissionDenied("Could not read \((path as NSString).lastPathComponent) to check it.")
        }
        defer { try? fh.close() }
        var h = SHA256()
        while true {
            try cancel.check()
            let d = try fh.read(upToCount: 1 << 20) ?? Data()
            if d.isEmpty { break }
            h.update(data: d)
        }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// A transient failure after which a resumable partial file was kept.
    struct PartialKept: Error {
        let error: FTPError
        let partial: String
    }
}
