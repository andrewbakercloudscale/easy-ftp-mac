import Foundation

/// The transfer queue: an actor that owns every job, runs at most `perHost` per host and
/// `global` overall, retries transient network errors with bounded backoff, asks about
/// conflicts one at a time, and keeps a record so interrupted work can be reviewed after a
/// restart. It never replays work on its own after a restart.
public actor TransferQueue {
    public static let shared = TransferQueue()
    public static let schema = 1

    public struct Snapshot: Sendable {
        public var jobs: [TransferJob]
        public var batches: [UUID: TransferBatch]
        /// Kept as the queue changes, so the UI never has to count the jobs itself.
        public var counts = QueueCounts()
        /// Unfinished jobs per host profile.
        public var activeByProfile: [UUID: Int] = [:]
        /// Jobs that completed since the previous snapshot was delivered.
        public var landed: [TransferJob] = []
        /// Batches whose last job finished since the previous delivery; true when it went cleanly.
        public var finishedBatches: [UUID: Bool] = [:]
    }

    public struct QueueCounts: Sendable, Equatable {
        public var total = 0, running = 0, pending = 0, completed = 0, failed = 0, unfinished = 0
        public init() {}
        mutating func apply(_ s: JobState, _ sign: Int) {
            total += sign
            if s.isActive { running += sign }
            if s == .pending { pending += sign }
            if s == .completed { completed += sign }
            if s == .failed || s == .interrupted { failed += sign }
            if !s.isTerminal { unfinished += sign }
        }
    }

    /// Indexes kept in step with `jobs` by add, update and drop, so scheduling and the
    /// questions the UI asks cost the same with 10 jobs or 100,000.
    private struct Books {
        var counts = QueueCounts()
        var batchTally: [UUID: BatchTally] = [:]
        var pendingByHost: [UUID: Int] = [:]
        var unfinishedByHost: [UUID: Int] = [:]
        var children: [UUID: [UUID]] = [:]

        mutating func added(_ j: TransferJob) {
            tally(j, +1)
            if let parent = j.dependsOn { children[parent, default: []].append(j.id) }
        }

        mutating func removed(_ j: TransferJob) {
            tally(j, -1)
            children[j.id] = nil
            if batchTally[j.batchID]?.total == 0 { batchTally[j.batchID] = nil }
        }

        mutating func tally(_ j: TransferJob, _ sign: Int) {
            let s = j.state
            counts.apply(s, sign)
            batchTally[j.batchID, default: BatchTally()].apply(s, sign)
            if s == .pending { pendingByHost[j.profile.id, default: 0] += sign }
            if !s.isTerminal { unfinishedByHost[j.profile.id, default: 0] += sign }
        }
    }

    private struct BatchTally {
        var total = 0, unfinished = 0, pending = 0, completed = 0, failed = 0, cancelled = 0
        mutating func apply(_ s: JobState, _ sign: Int) {
            total += sign
            if !s.isTerminal { unfinished += sign }
            if s == .pending { pending += sign }
            if s == .completed { completed += sign }
            if s == .failed || s == .interrupted { failed += sign }
            if s == .cancelled { cancelled += sign }
        }
    }

    public var perHost = 2
    public var global = 4
    public var maxRetries = 3
    /// Uploads are written as `.name.easyftp-xxxx.part` and renamed into place when complete,
    /// so nothing watching the folder picks up a half-written file. On by default.
    public var temporaryUploadNames = true
    /// Compare SHA-256 with the server after each transfer, where the host can compute one.
    public var verifyChecksums = true

    private var jobs: [UUID: TransferJob] = [:]
    private var order: [UUID] = []
    private var batches: [UUID: TransferBatch] = [:]
    private var tokens: [UUID: CancelToken] = [:]
    private var running: Set<UUID> = []
    private var scanning: Set<UUID> = []
    private var localRoots: [UUID: URL] = [:]
    private var interruptedBySystem: Set<UUID> = []

    private var books = Books()
    /// Everything in `order` before this index is known not to be pending.
    private var cursor = 0
    private var landed: [TransferJob] = []
    private var finishedBatches: [UUID: Bool] = [:]

    /// The folder a download batch was aimed at. Survives a restart through the saved plan,
    /// so a retried download is still held inside it.
    private func downloadRoot(_ batch: UUID) -> URL? {
        if let r = localRoots[batch] { return r }
        guard let b = batches[batch], b.plan.direction == .download, !b.plan.destination.isEmpty else { return nil }
        return URL(fileURLWithPath: b.plan.destination)
    }

    private weak var prompter: ConnectionPrompter?
    private weak var resolver: ConflictResolver?
    private var onChange: (@Sendable (Snapshot) -> Void)?
    private var notifyScheduled = false
    private var saveScheduled = false
    private let persist: Bool

    // One conflict question at a time.
    private var decisionBusy = false
    private var decisionWaiters: [CheckedContinuation<Void, Never>] = []

    public init(persist: Bool = true) {
        self.persist = persist
        if persist, let saved = JSONStore.load(SavedState.self, from: AppPaths.queue, schema: Self.schema) {
            for var j in saved.jobs {
                // Anything unfinished is shown for review, never restarted automatically.
                if !j.state.isTerminal {
                    j.state = .interrupted
                    j.note = "Easy FTP closed before this finished. Review, then Retry."
                    j.bytesPerSecond = 0
                }
                jobs[j.id] = j
                order.append(j.id)
                books.added(j)
            }
            for b in saved.batches { var c = b; c.scanning = false; batches[b.id] = c }
        }
    }

    struct SavedState: Codable {
        var jobs: [TransferJob]
        var batches: [TransferBatch]
    }

    public func configure(prompter: ConnectionPrompter?, resolver: ConflictResolver?, onChange: @escaping @Sendable (Snapshot) -> Void) {
        self.prompter = prompter
        self.resolver = resolver
        self.onChange = onChange
        notify()
    }

    public func setLimits(perHost: Int, global: Int) {
        self.perHost = max(1, min(perHost, 8))
        self.global = max(1, min(global, 16))
        pump()
    }

    public func setTemporaryUploadNames(_ on: Bool) {
        temporaryUploadNames = on
        Log.shared.info("queue", "Upload naming", ["temporaryNames": .plain(String(on))])
    }

    public func setVerifyChecksums(_ on: Bool) {
        verifyChecksums = on
        Log.shared.info("queue", "Checksum verification", ["sha256": .plain(String(on))])
    }

    public func snapshot() -> Snapshot {
        Snapshot(jobs: order.compactMap { jobs[$0] }, batches: batches, counts: books.counts,
                 activeByProfile: books.unfinishedByHost.filter { $0.value > 0 }, landed: landed, finishedBatches: finishedBatches)
    }

    // MARK: submission

    /// Queues local files and folders to upload into `remoteDir` on `profile`'s host.
    @discardableResult
    /// - Parameter includeSubfolders: false copies only the files directly inside each selected
    ///   folder (the folder itself is still created on the host); true copies the whole tree.
    public func enqueueUpload(profile: HostProfile, localPaths: [String], remoteDir: String, policy: ConflictPolicy = .ask,
                              includeSubfolders: Bool = true) -> UUID {
        let plan = TransferPlan(direction: .upload, profile: profile, sources: localPaths, destination: remoteDir, submitted: Date())
        let batch = TransferBatch(id: UUID(), plan: plan, policy: policy, skippedLinks: [], scanError: nil, scanning: true)
        batches[batch.id] = batch
        Log.shared.info("queue", "Upload queued", ["items": .plain(String(localPaths.count)), "profile": .sensitive(profile.displayName),
                                                   "to": .sensitive(remoteDir), "subfolders": .plain(String(includeSubfolders))])
        scanLocal(batch: batch.id, paths: localPaths, remoteDir: remoteDir, profile: profile, includeSubfolders: includeSubfolders)
        return batch.id
    }

    /// Queues remote entries to download into `localDir`.
    @discardableResult
    public func enqueueDownload(profile: HostProfile, entries: [DirectoryEntry], localDir: URL, policy: ConflictPolicy = .ask) -> UUID {
        let plan = TransferPlan(direction: .download, profile: profile, sources: entries.map(\.path), destination: localDir.path, submitted: Date())
        let batch = TransferBatch(id: UUID(), plan: plan, policy: policy, skippedLinks: [], scanError: nil, scanning: false)
        batches[batch.id] = batch
        localRoots[batch.id] = localDir
        Log.shared.info("queue", "Download queued", ["items": .plain(String(entries.count)), "profile": .sensitive(profile.displayName), "to": .sensitive(localDir.path)])
        var folders: [(DirectoryEntry, UUID)] = []
        for e in entries {
            guard RemotePath.isSafeName(e.name) else { batches[batch.id]?.skippedLinks.append(e.path + " (unsafe name)"); continue }
            let local = localDir.appendingPathComponent(e.name).path
            switch e.kind {
            case .file:
                add(job(batch.id, .download, .file, local: local, remote: e.path, profile: profile, size: e.size, mtime: e.modified))
            case .directory:
                let j = job(batch.id, .download, .directory, local: local, remote: e.path, profile: profile)
                add(j)
                folders.append((e, j.id))
            case .symlink, .other:
                batches[batch.id]?.skippedLinks.append(e.path)
            }
        }
        if !folders.isEmpty {
            batches[batch.id]?.scanning = true
            scanRemote(batch: batch.id, folders: folders, localDir: localDir, profile: profile)
        }
        notify()
        pump()
        return batch.id
    }

    private func job(_ batch: UUID, _ dir: TransferDirection, _ kind: TransferJob.Kind, local: String, remote: String, profile: HostProfile,
                     size: Int64? = nil, mtime: Date? = nil, dependsOn: UUID? = nil) -> TransferJob {
        TransferJob(id: UUID(), batchID: batch, direction: dir, kind: kind, localPath: local, remotePath: remote, profile: profile,
                    dependsOn: dependsOn, state: .pending, bytesDone: 0, totalBytes: kind == .file ? size : nil, bytesPerSecond: 0,
                    created: Date(), attempts: 0, sourceSize: size, sourceModified: mtime, replaceApproved: false)
    }

    private func add(_ j: TransferJob) {
        jobs[j.id] = j
        order.append(j.id)
        books.added(j)
    }

    /// Removes jobs and their bookkeeping; `order` is rebuilt by the caller.
    private func drop(_ ids: Set<UUID>) {
        for id in ids {
            guard let j = jobs.removeValue(forKey: id) else { continue }
            books.removed(j)
        }
        cursor = 0
    }


    // MARK: scanning (folders), off the actor's hot path and bounded

    static let maxScanEntries = 100_000

    private func scanLocal(batch: UUID, paths: [String], remoteDir: String, profile: HostProfile, includeSubfolders: Bool = true) {
        Task.detached(priority: .userInitiated) { [weak self] in
            var count = 0
            let fm = FileManager.default
            var pendingJobs: [TransferJob] = []
            var skipped: [String] = []
            var error: String?

            func flush(_ final: Bool) async {
                guard let self else { return }
                let js = pendingJobs, sk = skipped
                pendingJobs = []; skipped = []
                await self.scanned(batch: batch, jobs: js, skipped: sk, done: final, error: error)
            }
            func mk(_ kind: TransferJob.Kind, _ local: String, _ remote: String, _ size: Int64?, _ mtime: Date?, _ parent: UUID?) -> TransferJob {
                TransferJob(id: UUID(), batchID: batch, direction: .upload, kind: kind, localPath: local, remotePath: remote, profile: profile,
                            dependsOn: parent, state: .pending, bytesDone: 0, totalBytes: kind == .file ? size : nil, bytesPerSecond: 0,
                            created: Date(), attempts: 0, sourceSize: size, sourceModified: mtime, replaceApproved: false)
            }

            for p in paths {
                let url = URL(fileURLWithPath: p)
                let name = url.lastPathComponent
                guard RemotePath.isSafeName(name) else { skipped.append(p + " (name not allowed on servers)"); continue }
                guard let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]) else {
                    skipped.append(p + " (unreadable)"); continue
                }
                if v.isSymbolicLink == true { skipped.append(p); continue }
                let remote = RemotePath.join(remoteDir, RemotePath.serverName(name))
                if v.isRegularFile == true {
                    pendingJobs.append(mk(.file, p, remote, Int64(v.fileSize ?? 0), v.contentModificationDate, nil))
                    count += 1
                    continue
                }
                guard v.isDirectory == true else { skipped.append(p); continue }
                let root = mk(.directory, p, remote, nil, nil, nil)
                pendingJobs.append(root)
                // Local folder path -> (its job, its remote path), so children know where to go.
                var parents: [String: (UUID, String)] = [url.standardizedFileURL.path: (root.id, remote)]
                let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
                // The enumerator reports symlinks as links and never descends into them.
                guard let en = fm.enumerator(at: url, includingPropertiesForKeys: keys,
                                             options: includeSubfolders ? [] : [.skipsSubdirectoryDescendants], errorHandler: { u, e in
                    skipped.append(u.path + " (\(e.localizedDescription))"); return true
                }) else { continue }
                while let item = en.nextObject() as? URL {
                    if Task.isCancelled { return }
                    count += 1
                    if count > TransferQueue.maxScanEntries {
                        error = "Stopped after \(TransferQueue.maxScanEntries) items. Upload smaller folders."
                        break
                    }
                    let local = item.standardizedFileURL.path
                    guard let (parentID, parentRemote) = parents[item.deletingLastPathComponent().standardizedFileURL.path] else { continue }
                    guard RemotePath.isSafeName(item.lastPathComponent) else {
                        skipped.append(local + " (name not allowed on servers)"); en.skipDescendants(); continue
                    }
                    let rv = try? item.resourceValues(forKeys: Set(keys))
                    let r = RemotePath.join(parentRemote, RemotePath.serverName(item.lastPathComponent))
                    if rv?.isSymbolicLink == true { skipped.append(local); continue }
                    if rv?.isDirectory == true {
                        if !includeSubfolders { continue }
                        let d = mk(.directory, local, r, nil, nil, parentID)
                        parents[local] = (d.id, r)
                        pendingJobs.append(d)
                    } else if rv?.isRegularFile == true {
                        pendingJobs.append(mk(.file, local, r, Int64(rv?.fileSize ?? 0), rv?.contentModificationDate, parentID))
                    } else {
                        skipped.append(local)
                    }
                    if pendingJobs.count >= 500 { await flush(false) }
                }
            }
            await flush(true)
        }
    }
    private func scanned(batch: UUID, jobs js: [TransferJob], skipped: [String], done: Bool, error: String?) {
        for j in js { add(j) }
        batches[batch]?.skippedLinks.append(contentsOf: skipped)
        if done {
            batches[batch]?.scanning = false
            batches[batch]?.scanError = error
            let total = books.batchTally[batch]?.total ?? 0
            Log.shared.info("queue", "Folder scan finished", ["jobs": .plain(String(total)), "skipped": .plain(String(batches[batch]?.skippedLinks.count ?? 0))])
            if let error { Log.shared.warning("queue", "Scan stopped early", ["reason": .plain(error)]) }
        }
        notify()
        pump()
    }

    private func scanRemote(batch: UUID, folders: [(DirectoryEntry, UUID)], localDir: URL, profile: HostProfile) {
        let prompter = self.prompter
        Task { [weak self] in
            guard let self else { return }
            let target: ConnectionTarget
            do { target = try ConnectionTarget.from(profile) } catch {
                await self.scanned(batch: batch, jobs: [], skipped: [], done: true, error: error.asFTPError.detail); return
            }
            let conn: RemoteConnection
            do { conn = try await ConnectionPool.shared.checkout(target, prompter: prompter) } catch {
                await self.scanned(batch: batch, jobs: [], skipped: [], done: true, error: error.asFTPError.detail); return
            }
            var healthy = true
            var count = 0
            var stack: [(String, String, UUID)] = folders.map { ($0.0.path, localDir.appendingPathComponent($0.0.name).path, $0.1) }
            var errorText: String?
            while let (remote, local, parent) = stack.popLast() {
                if await self.batchCancelled(batch) { break }
                let entries: [DirectoryEntry]
                do { entries = try await conn.run { b, c in try b.list(remote, cancel: c) } } catch {
                    let e = error.asFTPError
                    if e.isTransient { healthy = false }
                    errorText = "Could not list \(remote): \(e.detail)"
                    await self.scanned(batch: batch, jobs: [], skipped: [remote + " (could not list)"], done: false, error: nil)
                    continue
                }
                var js: [TransferJob] = []
                var skipped: [String] = []
                for e in entries.sorted(by: { NaturalSort.less($0.name, $1.name) }) {
                    count += 1
                    if count > TransferQueue.maxScanEntries { errorText = "Stopped after \(TransferQueue.maxScanEntries) items."; break }
                    let l = URL(fileURLWithPath: local).appendingPathComponent(e.name).path
                    switch e.kind {
                    case .file:
                        js.append(await self.job(batch, .download, .file, local: l, remote: e.path, profile: profile, size: e.size, mtime: e.modified, dependsOn: parent))
                    case .directory:
                        let d = await self.job(batch, .download, .directory, local: l, remote: e.path, profile: profile, dependsOn: parent)
                        js.append(d)
                        stack.append((e.path, l, d.id))
                    case .symlink, .other:
                        skipped.append(e.path)
                    }
                }
                await self.scanned(batch: batch, jobs: js, skipped: skipped, done: false, error: nil)
                if count > TransferQueue.maxScanEntries { break }
            }
            await ConnectionPool.shared.checkin(conn, healthy: healthy)
            await self.scanned(batch: batch, jobs: [], skipped: [], done: true, error: errorText)
        }
    }

    private func batchCancelled(_ id: UUID) -> Bool {
        guard let t = books.batchTally[id] else { return false }
        return t.unfinished == 0 && t.cancelled > 0
    }

    // MARK: scheduling

    private func hostKey(_ j: TransferJob) -> UUID { j.profile.id }

    private func pump() {
        var active = running.count
        var perHostCount: [UUID: Int] = [:]
        for id in running { if let j = jobs[id] { perHostCount[hostKey(j), default: 0] += 1 } }
        // Start from the first job that may still be pending, and stop once every host with
        // waiting work is at its limit: a 100,000-file queue is not rescanned per finished file.
        let hostsWaiting = books.pendingByHost.values.filter { $0 > 0 }.count
        var full: Set<UUID> = []
        var i = cursor
        var inPrefix = true
        while i < order.count, active < global, full.count < hostsWaiting {
            let id = order[i]
            i += 1
            guard let j = jobs[id], j.state == .pending else {
                if inPrefix { cursor = i }
                continue
            }
            inPrefix = false
            if let dep = j.dependsOn, let d = jobs[dep] {
                if d.state == .failed || d.state == .cancelled || d.state == .skipped || d.state == .interrupted {
                    update(id) {
                        $0.state = d.state == .cancelled ? .cancelled : .skipped
                        $0.note = "Its folder \(d.name) was not \(d.direction == .upload ? "created" : "created") (\(d.state.label.lowercased()))."
                    }
                    continue
                }
                if d.state != .completed { continue }
            }
            let host = hostKey(j)
            guard perHostCount[host, default: 0] < perHost else { full.insert(host); continue }
            perHostCount[host, default: 0] += 1
            active += 1
            start(id)
        }
        notify()
    }

    private func start(_ id: UUID) {
        guard let j = jobs[id] else { return }
        running.insert(id)
        let token = CancelToken()
        tokens[id] = token
        update(id) { $0.state = .connecting; $0.started = $0.started ?? Date(); $0.errorTitle = nil; $0.errorDetail = nil; $0.errorSuggestion = nil }
        Task { [weak self] in
            await self?.execute(j, token: token)
        }
    }

    private func finish(_ id: UUID) {
        running.remove(id)
        tokens[id] = nil
        pump()
        scheduleSave()
    }

    private func execute(_ initial: TransferJob, token: CancelToken) async {
        let id = initial.id
        let target: ConnectionTarget
        do { target = try ConnectionTarget.from(initial.profile) } catch {
            fail(id, error.asFTPError); finish(id); return
        }
        var attempt = 0
        while true {
            attempt += 1
            update(id) { $0.attempts += 1; $0.state = .connecting }
            var conn: RemoteConnection?
            do {
                try token.check()
                let c = try await ConnectionPool.shared.checkout(target, prompter: prompter)
                conn = c
                try token.check()
                let outcome = try await runOnce(id, conn: c, token: token)
                await ConnectionPool.shared.checkin(c, healthy: true)
                switch outcome {
                case .done(let verification):
                    update(id) {
                        $0.state = .completed; $0.finished = Date(); $0.verification = verification
                        $0.partialPath = nil; $0.bytesPerSecond = 0
                        if let t = $0.totalBytes { $0.bytesDone = t }
                    }
                    Log.shared.info("transfer", "Completed", ["file": .sensitive(jobs[id]?.name ?? ""), "direction": .plain(initial.direction.rawValue),
                                                              "bytes": .plain(String(jobs[id]?.bytesDone ?? 0)), "verification": .plain(verification)])
                case .skipped(let why):
                    update(id) { $0.state = .skipped; $0.finished = Date(); $0.note = why; $0.bytesPerSecond = 0 }
                }
                finish(id)
                return
            } catch let kept as TransferEngine.PartialKept {
                if let conn { await ConnectionPool.shared.checkin(conn, healthy: false) }
                update(id) { $0.partialPath = kept.partial }
                if await retryAfter(kept.error, attempt: attempt, id: id, token: token) { continue }
                return
            } catch {
                let e = error.asFTPError
                if let conn { await ConnectionPool.shared.checkin(conn, healthy: !e.isTransient && !e.isSecurity) }
                if await retryAfter(e, attempt: attempt, id: id, token: token) { continue }
                return
            }
        }
    }

    /// True to try again. Only transient network errors, a bounded number of times.
    private func retryAfter(_ e: FTPError, attempt: Int, id: UUID, token: CancelToken) async -> Bool {
        if case .cancelled = e {
            if interruptedBySystem.remove(id) != nil {
                update(id) { $0.state = .interrupted; $0.note = "Interrupted (sleep or network change). Partial data kept where safe; Retry to continue."; $0.bytesPerSecond = 0 }
            } else {
                update(id) { $0.state = .cancelled; $0.finished = Date(); $0.bytesPerSecond = 0 }
                Log.shared.info("transfer", "Cancelled", ["file": .sensitive(jobs[id]?.name ?? "")])
            }
            finish(id)
            return false
        }
        if e.isTransient && attempt <= maxRetries && !token.isCancelled {
            let delay = min(30.0, pow(2.0, Double(attempt)))
            update(id) {
                $0.state = .connecting
                $0.note = "Network problem (\(e.title.lowercased())). Retrying in \(Int(delay))s (attempt \(attempt + 1) of \(self.maxRetries + 1))…"
            }
            Log.shared.warning("transfer", "Transient failure; will retry", ["file": .sensitive(jobs[id]?.name ?? ""), "attempt": .plain(String(attempt)),
                                                                             "delay": .plain(String(Int(delay))), "reason": .plain(e.detail)])
            let deadline = Date().addingTimeInterval(delay)
            while Date() < deadline {
                if token.isCancelled { return await retryAfter(.cancelled, attempt: attempt, id: id, token: token) }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            return true
        }
        fail(id, e)
        finish(id)
        return false
    }

    private func fail(_ id: UUID, _ e: FTPError) {
        update(id) {
            $0.state = e.isTransient ? .interrupted : .failed
            $0.finished = Date()
            $0.errorTitle = e.title
            $0.errorDetail = e.detail
            $0.errorSuggestion = e.suggestion
            $0.bytesPerSecond = 0
        }
        Log.shared.error("transfer", "Failed", error: e, ["file": .sensitive(jobs[id]?.name ?? ""), "source": .sensitive(jobs[id]?.sourcePath ?? ""),
                                                          "destination": .sensitive(jobs[id]?.destinationPath ?? "")])
    }

    enum Outcome { case done(String), skipped(String) }

    private func runOnce(_ id: UUID, conn: RemoteConnection, token: CancelToken) async throws -> Outcome {
        guard var j = jobs[id] else { throw FTPError.cancelled }
        let caps = conn.capabilities

        // Folders: create the destination, accept an existing folder, refuse a file in the way.
        if j.kind == .directory {
            if j.direction == .upload {
                guard caps.contains(.mkdir) else {
                    throw FTPError.unsupported("This server cannot create folders here (\(conn.protocolDescription)). Folder uploads to SCP-only servers are not in this version.")
                }
                let path = j.remotePath
                try await conn.run(token) { b, _ in
                    if let e = try b.exists(path) {
                        if e.kind == .directory || e.targetIsDirectory { return }
                        throw FTPError.alreadyExists("A file named \(e.name) is where the folder should go.")
                    }
                    try b.mkdir(path)
                }
            } else {
                var isDir: ObjCBool = false
                let fm = FileManager.default
                if fm.fileExists(atPath: j.localPath, isDirectory: &isDir) {
                    if !isDir.boolValue { throw FTPError.alreadyExists("A file named \(j.name) is where the folder should go.") }
                } else {
                    if let root = downloadRoot(j.batchID), !LocalPath.isInside(URL(fileURLWithPath: j.localPath).deletingLastPathComponent(), root: root) {
                        throw FTPError.invalidPath("\(j.name) would be created outside the folder you chose.")
                    }
                    do { try fm.createDirectory(atPath: j.localPath, withIntermediateDirectories: false) } catch { throw error.asFTPError }
                }
            }
            return .done("Folder ready")
        }

        // Conflicts: check the destination, ask if needed.
        if !j.replaceApproved {
            let existing = try await destinationInfo(j, conn: conn)
            if let existing {
                let decision = try await decide(j, existing: existing)
                switch decision {
                case .skip: return .skipped("Already exists; skipped by your choice.")
                case .cancelBatch:
                    cancelBatch(j.batchID)
                    throw FTPError.cancelled
                case .replace:
                    update(id) { $0.replaceApproved = true }
                case .rename:
                    let newPath = try await freeName(j, conn: conn)
                    update(id) {
                        if $0.direction == .upload { $0.remotePath = newPath } else { $0.localPath = newPath }
                        $0.note = "Saved as \(($0.direction == .upload ? RemotePath.name(newPath) : (newPath as NSString).lastPathComponent))"
                    }
                }
                j = jobs[id] ?? j
            }
        }

        update(id) { $0.state = .transferring }
        let started = Date()
        let progress: @Sendable (Int64) -> Void = { [weak self] bytes in
            Task { await self?.progress(id, bytes: bytes, started: started) }
        }
        let snapshot = j
        let useTemp = temporaryUploadNames
        let useHash = verifyChecksums
        let root = downloadRoot(j.batchID)
        if j.direction == .download && root == nil {
            throw FTPError.invalidPath("This download no longer knows which folder it belongs in. Queue it again.")
        }
        let result = try await conn.run(token) { b, c in
            if snapshot.direction == .upload {
                return try TransferEngine.upload(snapshot, backend: b, cancel: c, temporaryName: useTemp, verifyHash: useHash, progress: progress) { phase in
                    Task { [weak self] in await self?.setPhase(id, phase) }
                }
            } else {
                return try TransferEngine.download(snapshot, backend: b, root: root, cancel: c, verifyHash: useHash, progress: progress) { phase in
                    Task { [weak self] in await self?.setPhase(id, phase) }
                }
            }
        }
        return .done(result.verification)
    }

    private struct Existing: Sendable { var size: Int64?; var date: Date?; var isDirectory: Bool }

    private func destinationInfo(_ j: TransferJob, conn: RemoteConnection) async throws -> Existing? {
        if j.direction == .upload {
            guard conn.capabilities.contains(.stat) else { return nil }
            let path = j.remotePath
            let e = try await conn.run { b, _ in try b.exists(path) }
            return e.map { Existing(size: $0.size, date: $0.modified, isDirectory: $0.isDirectory) }
        }
        let fm = FileManager.default
        guard let a = try? fm.attributesOfItem(atPath: j.localPath) else { return nil }
        return Existing(size: (a[.size] as? NSNumber)?.int64Value, date: a[.modificationDate] as? Date,
                        isDirectory: (a[.type] as? FileAttributeType) == .typeDirectory)
    }

    private func decide(_ j: TransferJob, existing: Existing) async throws -> ConflictDecision {
        if existing.isDirectory { throw FTPError.alreadyExists("A folder named \(j.name) is in the way.") }
        if let p = batches[j.batchID]?.policy, p != .ask { return ConflictDecision(rawValue: p.rawValue) ?? .skip }
        // One question at a time; the answer may set a policy that settles the rest.
        while decisionBusy { await withCheckedContinuation { decisionWaiters.append($0) } }
        decisionBusy = true
        defer {
            decisionBusy = false
            if !decisionWaiters.isEmpty { decisionWaiters.removeFirst().resume() }
        }
        if let p = batches[j.batchID]?.policy, p != .ask { return ConflictDecision(rawValue: p.rawValue) ?? .skip }
        guard let resolver else { return .skip }
        update(j.id) { $0.state = .waitingForDecision }
        let remaining = books.batchTally[j.batchID]?.pending ?? 0
        let info = ConflictInfo(direction: j.direction, hostLabel: j.profile.displayName, sourcePath: j.sourcePath, destinationPath: j.destinationPath,
                                sourceSize: j.sourceSize, sourceDate: j.sourceModified, destinationSize: existing.size, destinationDate: existing.date,
                                destinationIsDirectory: existing.isDirectory, remaining: remaining)
        let (d, all) = await resolver.resolve(info)
        Log.shared.info("queue", "Conflict decided", ["decision": .plain(d.rawValue), "applyToBatch": .plain(String(all)), "file": .sensitive(j.name)])
        if all, d != .cancelBatch, let p = ConflictPolicy(rawValue: d.rawValue) { batches[j.batchID]?.policy = p }
        update(j.id) { $0.state = .connecting }
        return d
    }

    /// "name (2).ext", the first that does not exist at the destination.
    private func freeName(_ j: TransferJob, conn: RemoteConnection) async throws -> String {
        let dest = j.destinationPath
        let dir = j.direction == .upload ? RemotePath.parent(dest) : (dest as NSString).deletingLastPathComponent
        let name = j.direction == .upload ? RemotePath.name(dest) : (dest as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        for i in 2...999 {
            let candidate = ext.isEmpty ? "\(stem) (\(i))" : "\(stem) (\(i)).\(ext)"
            if j.direction == .upload {
                let p = RemotePath.join(dir, candidate)
                let found = try await conn.run(nil) { b, _ in try b.exists(p) }
                if found == nil { return p }
            } else {
                let p = (dir as NSString).appendingPathComponent(candidate)
                if !FileManager.default.fileExists(atPath: p) { return p }
            }
        }
        throw FTPError.alreadyExists("Could not find a free name for \(name).")
    }

    private func progress(_ id: UUID, bytes: Int64, started: Date) {
        guard let j = jobs[id], !j.state.isTerminal else { return }
        let elapsed = Date().timeIntervalSince(started)
        update(id) {
            $0.bytesDone = bytes
            if elapsed > 0.5 { $0.bytesPerSecond = Double(bytes) / elapsed }
        }
    }

    private func setPhase(_ id: UUID, _ phase: JobState) {
        guard let j = jobs[id], !j.state.isTerminal else { return }
        update(id) { $0.state = phase }
    }

    private func update(_ id: UUID, _ f: (inout TransferJob) -> Void) {
        guard var j = jobs[id] else { return }
        let before = j.state
        f(&j)
        jobs[id] = j
        if j.state != before {
            var old = j
            old.state = before
            books.tally(old, -1)
            books.tally(j, +1)
            if j.state == .pending { cursor = 0 }
            if onChange != nil {
                if j.state == .completed { landed.append(j) }
                if !before.isTerminal, j.state.isTerminal, let t = books.batchTally[j.batchID], t.unfinished == 0 {
                    finishedBatches[j.batchID] = t.completed > 0 && t.failed == 0
                }
            }
        }
        notify()
    }

    // MARK: control

    public func cancel(_ id: UUID) {
        cancelOne(id)
        pump()
    }

    private func cancelOne(_ id: UUID) {
        guard let j = jobs[id] else { return }
        if let t = tokens[id] { t.cancel() } else if !j.state.isTerminal {
            update(id) { $0.state = .cancelled; $0.finished = Date() }
        }
        // Children that never started go with it.
        for c in books.children[id] ?? [] where jobs[c]?.state == .pending { cancelOne(c) }
    }

    public func cancelBatch(_ batch: UUID) {
        for j in jobs.values where j.batchID == batch && !j.state.isTerminal { cancelOne(j.id) }
        pump()
    }

    public func cancelAll() {
        for j in jobs.values where !j.state.isTerminal { cancelOne(j.id) }
        pump()
    }

    /// Stops running work as "interrupted" (sleep, network loss), keeping resumable partials.
    public func interruptAll(reason: String) {
        Log.shared.notice("queue", "Interrupting running transfers", ["reason": .plain(reason), "running": .plain(String(running.count))])
        for id in running {
            interruptedBySystem.insert(id)
            tokens[id]?.cancel()
        }
        for j in jobs.values where j.state == .pending {
            update(j.id) { $0.state = .interrupted; $0.note = "Held: \(reason). Retry when ready." }
        }
    }

    /// Puts failed, interrupted or cancelled jobs back in the queue under their original plan.
    public func retry(_ id: UUID) {
        guard let j = jobs[id], j.state.isTerminal, j.state != .completed else { return }
        retryOne(id)
        Log.shared.info("queue", "Retry requested", ["file": .sensitive(j.name)])
        pump()
    }

    private func retryOne(_ id: UUID) {
        guard let j = jobs[id], j.state.isTerminal, j.state != .completed else { return }
        update(id) {
            $0.state = .pending; $0.errorTitle = nil; $0.errorDetail = nil; $0.errorSuggestion = nil
            $0.note = $0.partialPath != nil ? "Will resume if the source is unchanged." : nil
            $0.finished = nil; $0.bytesPerSecond = 0
            if $0.partialPath == nil { $0.bytesDone = 0 }
        }
        // Children skipped because this folder failed get another chance too.
        for c in books.children[id] ?? [] {
            guard let s = jobs[c]?.state, s == .skipped || s == .cancelled || s == .interrupted else { continue }
            retryOne(c)
        }
    }

    public func retryAllFailed() {
        let ids = order.filter { jobs[$0].map { $0.state == .failed || $0.state == .interrupted } ?? false }
        for id in ids { retryOne(id) }
        Log.shared.info("queue", "Retry requested", ["jobs": .plain(String(ids.count))])
        pump()
    }

    public func clearFinished() {
        var gone: Set<UUID> = []
        let keep = order.filter { id in
            let k = jobs[id].map { !$0.state.isTerminal || $0.state == .failed || $0.state == .interrupted } ?? false
            if !k { gone.insert(id) }
            return k
        }
        drop(gone)
        order = keep
        let live = Set(jobs.values.map(\.batchID))
        batches = batches.filter { live.contains($0.key) }
        notify()
        scheduleSave()
    }

    public func remove(_ id: UUID) {
        guard let j = jobs[id], j.state.isTerminal else { return }
        drop([id])
        order.removeAll { $0 == id }
        notify()
        scheduleSave()
    }

    public var hasActiveWork: Bool { books.counts.unfinished > 0 }

    public enum BatchResult: Equatable, Sendable {
        case running
        case completed
        /// The first failure's title and detail, or why nothing finished.
        case failed(String)
    }

    /// Where a batch stands: running while it is scanning or any job is unfinished.
    /// A batch whose jobs were all cleared counts as failed.
    public func result(of batch: UUID) -> BatchResult {
        if batches[batch]?.scanning == true || (books.batchTally[batch]?.unfinished ?? 0) > 0 { return .running }
        let js = jobs.values.filter { $0.batchID == batch }
        if let err = batches[batch]?.scanError { return .failed(err) }
        if let bad = js.first(where: { [.failed, .interrupted, .cancelled].contains($0.state) }) {
            let why = [bad.errorTitle, bad.errorDetail].compactMap { $0 }.joined(separator: ": ")
            return .failed(why.isEmpty ? bad.state.label : why)
        }
        return js.isEmpty ? .failed("Nothing was transferred.") : .completed
    }

    /// Waits for `batch` to finish, polling the queue. Cancelling the calling task stops the wait.
    public func wait(for batch: UUID) async -> BatchResult {
        while !Task.isCancelled {
            let r = result(of: batch)
            if r != .running { return r }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return .failed("Cancelled.")
    }

    public func activeCount(profile: UUID) -> Int {
        books.unfinishedByHost[profile] ?? 0
    }

    // MARK: notifications and persistence

    private func notify() {
        guard !notifyScheduled, onChange != nil else { return }
        notifyScheduled = true
        Task {
            try? await Task.sleep(nanoseconds: 80_000_000)
            self.deliver()
        }
    }

    private func deliver() {
        notifyScheduled = false
        let snap = snapshot()
        landed = []
        finishedBatches = [:]
        onChange?(snap)
    }

    private func scheduleSave() {
        guard persist, !saveScheduled else { return }
        saveScheduled = true
        Task {
            // A big batch finishes files many times a second; writing the record every few
            // seconds is plenty, and quitting saves straight away.
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            self.save()
        }
    }

    public func save() {
        saveScheduled = false
        guard persist else { return }
        // The most recent 2,000 jobs; older finished history is dropped.
        let list = order.suffix(2000).compactMap { jobs[$0] }
        let ids = Set(list.map(\.batchID))
        do {
            try JSONStore.save(SavedState(jobs: list, batches: batches.values.filter { ids.contains($0.id) }), to: AppPaths.queue,
                               schema: Self.schema, compact: true)
        } catch {
            Log.shared.error("queue", "Could not save the queue", error: error)
        }
    }
}
