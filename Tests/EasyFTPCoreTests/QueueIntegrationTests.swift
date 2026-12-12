import CryptoKit
import XCTest
@testable import EasyFTPCore

final class ScriptedResolver: ConflictResolver, @unchecked Sendable {
    var answer: ConflictDecision
    var applyAll: Bool
    var asked = 0
    init(_ a: ConflictDecision, all: Bool = false) { answer = a; applyAll = all }
    func resolve(_ c: ConflictInfo) async -> (ConflictDecision, applyToBatch: Bool) {
        asked += 1
        return (answer, applyAll)
    }
}

/// The queue end to end against the SFTP and FTPS servers: folders, conflicts, cancel,
/// partial files, symlinks, hashes.
final class QueueIntegrationTests: XCTestCase {
    var tmp: URL!

    override func setUp() async throws {
        try TestEnv.requireServers()
        TestEnv.isolate()
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("easyftp-q-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    func sftpProfile() -> HostProfile {
        HostProfile(label: "Q-SFTP", host: "127.0.0.1", port: 2222, username: "tester", protocolKind: .sftp, auth: .publicKey, keyPath: TestEnv.key)
    }

    func ftpsProfile() throws -> HostProfile {
        let p = HostProfile(label: "Q-FTPS", host: "localhost", port: 2122, username: "ftpuser", protocolKind: .ftpsExplicit, customCAPath: TestEnv.ca)
        SessionSecrets.shared.set("easyftp-test-pw", p.id, .password)
        return p
    }

    func waitIdle(_ q: TransferQueue, timeout: TimeInterval = 60) async throws -> [TransferJob] {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let s = await q.snapshot()
            let scanning = s.batches.values.contains { $0.scanning }
            if !scanning, !s.jobs.isEmpty, s.jobs.allSatisfy({ $0.state.isTerminal }) {
                assertCounts(s)
                return s.jobs
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let s = await q.snapshot()
        XCTFail("queue did not finish: \(s.jobs.map { "\($0.name):\($0.state)" })")
        return s.jobs
    }

    /// The queue's running tallies must always agree with its job list.
    func assertCounts(_ s: TransferQueue.Snapshot, file: StaticString = #filePath, line: UInt = #line) {
        let j = s.jobs
        XCTAssertEqual(s.counts.total, j.count, file: file, line: line)
        XCTAssertEqual(s.counts.pending, j.filter { $0.state == .pending }.count, file: file, line: line)
        XCTAssertEqual(s.counts.running, j.filter { $0.state.isActive }.count, file: file, line: line)
        XCTAssertEqual(s.counts.completed, j.filter { $0.state == .completed }.count, file: file, line: line)
        XCTAssertEqual(s.counts.failed, j.filter { $0.state == .failed || $0.state == .interrupted }.count, file: file, line: line)
        XCTAssertEqual(s.counts.unfinished, j.filter { !$0.state.isTerminal }.count, file: file, line: line)
        let byProfile = Dictionary(grouping: j.filter { !$0.state.isTerminal }, by: \.profile.id).mapValues(\.count)
        XCTAssertEqual(s.activeByProfile, byProfile, file: file, line: line)
    }

    /// Cancelling a very large queue must not take time proportional to its size squared.
    func testCancelAllOnLargeQueueIsQuick() async throws {
        let root = tmp.appendingPathComponent("many")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for i in 0..<20_000 { FileManager.default.createFile(atPath: root.appendingPathComponent("f\(i).txt").path, contents: nil) }
        let q = TransferQueue(persist: false)
        await q.setLimits(perHost: 1, global: 1)
        await q.enqueueUpload(profile: sftpProfile(), localPaths: [root.path], remoteDir: "/upload/many-\(UUID().uuidString.prefix(6))")
        let deadline = Date().addingTimeInterval(60)
        while await q.snapshot().batches.values.contains(where: \.scanning), Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        let queued = await q.snapshot().jobs.count
        XCTAssertEqual(queued, 20_001)
        let started = Date()
        await q.cancelAll()
        let took = Date().timeIntervalSince(started)
        XCTAssertLessThan(took, 3, "Cancel All on 20,000 jobs took \(took)s")
        let jobs = try await waitIdle(q)
        // Whatever the folder job managed before the cancel, none of the files may have been sent.
        XCTAssertTrue(jobs.allSatisfy(\.state.isTerminal))
        XCTAssertLessThanOrEqual(jobs.filter { $0.state == .completed }.count, 1)
    }

    func makeTree() throws -> URL {
        let root = tmp.appendingPathComponent("tree ü")
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("sub/deeper"), withIntermediateDirectories: true)
        try TestEnv.randomData(1_500_000).write(to: root.appendingPathComponent("big.bin"))
        try Data().write(to: root.appendingPathComponent("empty.txt"))
        try Data("hello".utf8).write(to: root.appendingPathComponent("sub/a file.txt"))
        try TestEnv.randomData(70_000).write(to: root.appendingPathComponent("sub/deeper/日本.dat"))
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("link-to-etc").path, withDestinationPath: "/etc")
        return root
    }

    func hashTree(_ root: URL) throws -> [String: String] {
        var out: [String: String] = [:]
        let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])!
        while let u = en.nextObject() as? URL {
            let v = try u.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard v.isRegularFile == true, v.isSymbolicLink != true else { continue }
            let rel = String(u.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count))
            out[rel] = SHA256.hash(data: try Data(contentsOf: u)).map { String(format: "%02x", $0) }.joined()
        }
        return out
    }

    /// "Top level only": the folder and its own files go up; subfolders are left out entirely.
    func testUploadTopLevelOnlySkipsSubfolders() async throws {
        let profile = sftpProfile()
        let q = TransferQueue(persist: false)
        let prompter = ScriptedPrompter()
        await q.configure(prompter: prompter, resolver: ScriptedResolver(.skip)) { _ in }
        let tree = try makeTree()
        let remoteDir = "/home/tester/upload/top-\(UUID().uuidString.prefix(6))"
        let conn = RemoteConnection(target: try ConnectionTarget.from(profile))
        try await conn.connect(prompter: prompter)
        defer { conn.close() }
        try await conn.run { b, _ in try b.mkdir(remoteDir) }

        await q.enqueueUpload(profile: profile, localPaths: [tree.path], remoteDir: remoteDir, includeSubfolders: false)
        let jobs = try await waitIdle(q)
        XCTAssertTrue(jobs.allSatisfy { $0.state == .completed }, "\(jobs.map { "\($0.name):\($0.state)" })")
        let names = try await conn.run { b, c in try b.list(RemotePath.join(remoteDir, "tree ü"), cancel: c) }.map(\.name).sorted()
        XCTAssertEqual(names, ["big.bin", "empty.txt"])

        try await conn.run { b, c in
            let e = try b.stat(remoteDir)
            func rm(_ e: DirectoryEntry) throws {
                if e.kind == .directory { for x in try b.list(e.path, cancel: c) { try rm(x) } }
                try b.remove(e.path, isDirectory: e.kind == .directory)
            }
            try rm(e)
        }
    }

    func roundTripFolder(_ profile: HostProfile, remoteBase: String) async throws {
        let q = TransferQueue(persist: false)
        let prompter = ScriptedPrompter()
        let resolver = ScriptedResolver(.skip)
        await q.configure(prompter: prompter, resolver: resolver) { _ in }
        let tree = try makeTree()
        let remoteDir = RemotePath.join(remoteBase, "q-\(UUID().uuidString.prefix(6))")
        let conn = RemoteConnection(target: try ConnectionTarget.from(profile))
        try await conn.connect(prompter: prompter)
        defer { conn.close() }
        try await conn.run { b, _ in try b.mkdir(remoteDir) }

        let batch = await q.enqueueUpload(profile: profile, localPaths: [tree.path], remoteDir: remoteDir)
        var jobs = try await waitIdle(q)
        XCTAssertTrue(jobs.allSatisfy { $0.state == .completed }, "\(jobs.map { "\($0.name):\($0.state):\($0.errorDetail ?? "")" })")
        let skipped = await q.snapshot().batches[batch]?.skippedLinks ?? []
        XCTAssertTrue(skipped.contains { $0.hasSuffix("link-to-etc") }, "symlink not reported: \(skipped)")
        XCTAssertTrue(jobs.contains { $0.verification?.hasPrefix("Size matched") == true || $0.verification?.hasPrefix("SHA-256 matched") == true })

        // No partial files left behind.
        let listing = try await conn.run { b, c in try b.list(RemotePath.join(remoteDir, "tree ü"), cancel: c) }
        XCTAssertFalse(listing.contains { $0.name.contains(".easyftp-") }, "\(listing.map(\.name))")

        // Download it back into another folder and compare every hash.
        let back = tmp.appendingPathComponent("back")
        try FileManager.default.createDirectory(at: back, withIntermediateDirectories: true)
        let folder = try await conn.run { b, _ in try b.stat(RemotePath.join(remoteDir, "tree ü")) }
        await q.enqueueDownload(profile: profile, entries: [folder], localDir: back)
        jobs = try await waitIdle(q)
        XCTAssertTrue(jobs.allSatisfy { $0.state == .completed }, "\(jobs.map { "\($0.name):\($0.state):\($0.errorDetail ?? "")" })")
        XCTAssertEqual(try hashTree(back.appendingPathComponent("tree ü")), try hashTree(tree))

        // Upload again: every file conflicts; the resolver says skip for all.
        resolver.answer = .skip
        resolver.applyAll = true
        await q.clearFinished()
        await q.enqueueUpload(profile: profile, localPaths: [tree.path], remoteDir: remoteDir)
        jobs = try await waitIdle(q)
        XCTAssertEqual(resolver.asked, 1, "apply-to-batch should ask once")
        XCTAssertEqual(jobs.filter { $0.kind == .file }.map(\.state), Array(repeating: .skipped, count: jobs.filter { $0.kind == .file }.count))

        // Rename: new copy beside the old one.
        resolver.answer = .rename
        resolver.applyAll = false
        resolver.asked = 0
        await q.clearFinished()
        await q.enqueueUpload(profile: profile, localPaths: [tree.appendingPathComponent("empty.txt").path], remoteDir: RemotePath.join(remoteDir, "tree ü"))
        jobs = try await waitIdle(q)
        XCTAssertEqual(jobs.first?.state, .completed)
        XCTAssertTrue(jobs.first?.remotePath.hasSuffix("empty (2).txt") == true, jobs.first?.remotePath ?? "")

        // Replace: the remote file gets the new content.
        try Data("changed".utf8).write(to: tree.appendingPathComponent("empty.txt"))
        resolver.answer = .replace
        await q.clearFinished()
        await q.enqueueUpload(profile: profile, localPaths: [tree.appendingPathComponent("empty.txt").path], remoteDir: RemotePath.join(remoteDir, "tree ü"))
        jobs = try await waitIdle(q)
        XCTAssertEqual(jobs.first?.state, .completed, jobs.first?.errorDetail ?? "")
        let replaced = try await conn.run { b, c -> Data in
            var d = Data(); try b.read(RemotePath.join(remoteDir, "tree ü/empty.txt"), offset: 0, cancel: c) { d.append(contentsOf: $0) }; return d
        }
        XCTAssertEqual(String(decoding: replaced, as: UTF8.self), "changed")
    }

    func testSFTPFolderRoundTripAndConflicts() async throws {
        try await roundTripFolder(sftpProfile(), remoteBase: "/home/tester/upload")
    }

    func testFTPSFolderRoundTripAndConflicts() async throws {
        try await roundTripFolder(try ftpsProfile(), remoteBase: "/upload")
    }

    func testCancelLeavesNoFinalFile() async throws {
        let q = TransferQueue(persist: false)
        await q.configure(prompter: ScriptedPrompter(), resolver: ScriptedResolver(.skip)) { _ in }
        let big = tmp.appendingPathComponent("huge.bin")
        try TestEnv.randomData(120_000_000).write(to: big)
        let profile = sftpProfile()
        let remoteDir = "/home/tester/upload/cancel-\(UUID().uuidString.prefix(6))"
        let conn = RemoteConnection(target: try ConnectionTarget.from(profile))
        try await conn.connect(prompter: ScriptedPrompter())
        defer { conn.close() }
        try await conn.run { b, _ in try b.mkdir(remoteDir) }
        await q.enqueueUpload(profile: profile, localPaths: [big.path], remoteDir: remoteDir)
        // Wait until bytes are flowing, then cancel.
        for _ in 0..<200 {
            if let j = await q.snapshot().jobs.first, j.bytesDone > 0 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let firstID = await q.snapshot().jobs.first?.id
        let id = try XCTUnwrap(firstID)
        await q.cancel(id)
        let jobs = try await waitIdle(q)
        XCTAssertEqual(jobs.first?.state, .cancelled)
        let listing = try await conn.run { b, c in try b.list(remoteDir, cancel: c) }
        XCTAssertFalse(listing.contains { $0.name == "huge.bin" }, "a cancelled upload must never produce the final file")
    }

    func testDownloadRefusesPathEscape() async throws {
        let q = TransferQueue(persist: false)
        await q.configure(prompter: ScriptedPrompter(), resolver: ScriptedResolver(.skip)) { _ in }
        let evil = DirectoryEntry(name: "../escape.txt", path: "/home/tester/upload/x", kind: .file, size: 1)
        let batch = await q.enqueueDownload(profile: sftpProfile(), entries: [evil], localDir: tmp)
        let s = await q.snapshot()
        XCTAssertTrue(s.jobs.isEmpty)
        XCTAssertEqual(s.batches[batch]?.skippedLinks.count, 1)
    }

    /// Edit-on-save and drag-to-Finder wait on one batch: its result must say done or why not.
    func testBatchResultAndWait() async throws {
        let q = TransferQueue(persist: false)
        await q.configure(prompter: ScriptedPrompter(), resolver: ScriptedResolver(.replace)) { _ in }
        let p = sftpProfile()
        let file = tmp.appendingPathComponent("edited.txt")
        try Data("v1".utf8).write(to: file)
        let dir = "/home/tester/upload/wait-\(UUID().uuidString.prefix(6))"
        let conn = RemoteConnection(target: try ConnectionTarget.from(p))
        try await conn.connect(prompter: ScriptedPrompter())
        defer { conn.close() }
        try await conn.run { b, _ in try b.mkdir(dir) }

        let up = await q.enqueueUpload(profile: p, localPaths: [file.path], remoteDir: dir, policy: .replace)
        let r1 = await q.wait(for: up)
        XCTAssertEqual(r1, .completed)

        // A second save replaces the first without asking.
        try Data("v2 longer".utf8).write(to: file)
        let up2 = await q.enqueueUpload(profile: p, localPaths: [file.path], remoteDir: dir, policy: .replace)
        let r2 = await q.wait(for: up2)
        XCTAssertEqual(r2, .completed)
        let st = try await conn.run { b, _ in try b.stat(RemotePath.join(dir, "edited.txt")) }
        XCTAssertEqual(st.size, 9)

        let missing = DirectoryEntry(name: "nope.bin", path: dir + "/nope.bin", kind: .file, size: 10)
        let down = await q.enqueueDownload(profile: p, entries: [missing], localDir: tmp, policy: .replace)
        let r3 = await q.wait(for: down)
        guard case .failed = r3 else { return XCTFail("missing file reported \(r3)") }

        try await conn.run { b, _ in try b.remove(RemotePath.join(dir, "edited.txt"), isDirectory: false); try b.remove(dir, isDirectory: true) }
    }
}
