import XCTest
@testable import EasyFTPCore

final class MirrorPlanTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_123)

    func testClassifiesNewChangedUnchangedAndDeleted() {
        let local: [String: MirrorNode] = [
            "a.txt": MirrorNode(kind: .file, size: 5, modified: t0),
            "same.txt": MirrorNode(kind: .file, size: 3, modified: t0),
            "changed.txt": MirrorNode(kind: .file, size: 9, modified: t0),
            "newdir": MirrorNode(kind: .directory),
            "newdir/b.txt": MirrorNode(kind: .file, size: 2, modified: t0),
            "clash": MirrorNode(kind: .file, size: 1, modified: t0),
        ]
        let remote: [String: MirrorNode] = [
            "same.txt": MirrorNode(kind: .file, size: 3, modified: t0.addingTimeInterval(1)),
            "changed.txt": MirrorNode(kind: .file, size: 4, modified: t0),
            "old.txt": MirrorNode(kind: .file, size: 7, modified: t0),
            "gone": MirrorNode(kind: .directory),
            "gone/x.txt": MirrorNode(kind: .file, size: 10, modified: t0),
            "gone/deep": MirrorNode(kind: .directory),
            "gone/deep/y.txt": MirrorNode(kind: .file, size: 20, modified: t0),
            "clash": MirrorNode(kind: .directory),
        ]
        let p = Mirror.plan(.toHost, local: local, remote: remote, localRoot: "/l", remoteRoot: "/r")
        XCTAssertEqual(p.newFiles.map(\.rel), ["a.txt", "newdir/b.txt"])
        XCTAssertEqual(p.newFolders.map(\.rel), ["newdir"])
        XCTAssertEqual(p.updated.map(\.rel), ["changed.txt"])
        XCTAssertEqual(p.updated.first?.destSize, 4)
        XCTAssertEqual(p.unchanged, 1)
        XCTAssertEqual(p.deleted.map(\.rel), ["gone", "old.txt"], "only the top-most of a deleted folder")
        let gone = p.deleted.first { $0.rel == "gone" }
        XCTAssertEqual(gone?.files, 2)
        XCTAssertEqual(gone?.bytes, 30)
        XCTAssertTrue(p.skipped.contains { $0.hasPrefix("clash") })
    }

    func testReverseDirectionSwapsSides() {
        let local = ["extra.txt": MirrorNode(kind: .file, size: 1, modified: t0)]
        let remote = ["fresh.txt": MirrorNode(kind: .file, size: 1, modified: t0)]
        let p = Mirror.plan(.toMac, local: local, remote: remote, localRoot: "/l", remoteRoot: "/r")
        XCTAssertEqual(p.newFiles.map(\.rel), ["fresh.txt"])
        XCTAssertEqual(p.deleted.map(\.rel), ["extra.txt"])
    }

    func testDateTolerance() {
        let s = MirrorNode(kind: .file, size: 1, modified: t0)
        XCTAssertFalse(Mirror.differs(source: s, dest: MirrorNode(kind: .file, size: 1, modified: t0.addingTimeInterval(-1.5))))
        XCTAssertTrue(Mirror.differs(source: s, dest: MirrorNode(kind: .file, size: 1, modified: t0.addingTimeInterval(-10))))
        XCTAssertFalse(Mirror.differs(source: s, dest: MirrorNode(kind: .file, size: 1, modified: t0.addingTimeInterval(3600))),
                       "a newer destination is not replaced on date alone")
        // FTP LIST keeps minutes only.
        let minute = Date(timeIntervalSince1970: 1_700_000_100)
        XCTAssertFalse(Mirror.differs(source: MirrorNode(kind: .file, size: 1, modified: minute.addingTimeInterval(40)),
                                      dest: MirrorNode(kind: .file, size: 1, modified: minute)))
    }

    func testSafetyFlags() {
        var remote: [String: MirrorNode] = [:]
        for i in 0..<60 { remote["f\(i)"] = MirrorNode(kind: .file, size: 1, modified: t0) }
        let empty = Mirror.plan(.toHost, local: [:], remote: remote, localRoot: "/l", remoteRoot: "/r")
        XCTAssertTrue(empty.sourceLooksMissing)
        XCTAssertTrue(empty.deletesAreLarge)
        var local = remote
        local["f0"] = nil
        let one = Mirror.plan(.toHost, local: local, remote: remote, localRoot: "/l", remoteRoot: "/r")
        XCTAssertFalse(one.sourceLooksMissing)
        XCTAssertFalse(one.deletesAreLarge)
        local = [:]
        for i in 0..<10 { local["f\(i)"] = remote["f\(i)"] }
        XCTAssertTrue(Mirror.plan(.toHost, local: local, remote: remote, localRoot: "/l", remoteRoot: "/r").deletesAreLarge, "50 of 60")
    }

    func testUnicodeFormsMatch() {
        let nfd = "caf\u{65}\u{301}.txt", nfc = "caf\u{e9}.txt"
        let local = [nfc: MirrorNode(kind: .file, size: 1, modified: t0, rel: nfd)]
        let remote = [nfc: MirrorNode(kind: .file, size: 1, modified: t0, rel: nfc)]
        let p = Mirror.plan(.toHost, local: local, remote: remote, localRoot: "/l", remoteRoot: "/r")
        XCTAssertTrue(p.isEmpty)
        XCTAssertEqual(p.unchanged, 1)
        let p2 = Mirror.plan(.toHost, local: local, remote: [:], localRoot: "/l", remoteRoot: "/r")
        XCTAssertEqual(p2.newFiles.first?.localRel, nfd)
    }

    func testExcludes() {
        let pats = Mirror.patterns(Mirror.defaultExcludes)
        XCTAssertTrue(Mirror.isExcluded(".DS_Store", pats))
        XCTAssertTrue(Mirror.isExcluded("._photo.jpg", pats))
        XCTAssertTrue(Mirror.isExcluded(".index.html.easyftp-1a2b.part", pats))
        XCTAssertTrue(Mirror.isExcluded(".git", pats))
        XCTAssertFalse(Mirror.isExcluded("index.html", pats))
        XCTAssertFalse(Mirror.isExcluded(".gitignore", pats))
    }
}

/// End to end against the local SFTP container, with a stand-in for the Bin.
final class MirrorIntegrationTests: XCTestCase {
    override func setUp() async throws {
        try TestEnv.requireServers()
        TestEnv.isolate()
    }

    private func profile() -> HostProfile {
        HostProfile(label: "Mirror", host: "127.0.0.1", port: 2222, username: "tester", protocolKind: .sftp, auth: .publicKey, keyPath: TestEnv.key)
    }

    private func write(_ text: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func put(_ conn: RemoteConnection, _ path: String, _ text: String, mtime: Date? = nil) async throws {
        let data = Data(text.utf8)
        try await conn.run { b, c in
            var off = 0
            try b.write(path, offset: 0, size: Int64(data.count), mtime: nil, cancel: c) { buf in
                let n = min(buf.count, data.count - off)
                data.copyBytes(to: buf.bindMemory(to: UInt8.self), from: off..<(off + n))
                off += n
                return n
            }
            if let mtime { try b.setModified(path, date: mtime) }
        }
    }

    private func get(_ conn: RemoteConnection, _ path: String) async throws -> String {
        let d = try await conn.run { b, c -> Data in
            var out = Data()
            try b.read(path, offset: 0, cancel: c) { out.append(contentsOf: $0) }
            return out
        }
        return String(decoding: d, as: UTF8.self)
    }

    func testMirrorToHostBacksUpThenReplacesAndDeletes() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("mirror-\(UUID().uuidString)")
        let localRoot = base.appendingPathComponent("site")
        let bin = base.appendingPathComponent("bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try write("new", localRoot.appendingPathComponent("new.txt"))
        try write("nested", localRoot.appendingPathComponent("dir ü/inner.txt"))
        try write("v2 longer", localRoot.appendingPathComponent("changed.txt"))
        try write("same", localRoot.appendingPathComponent("same.txt"))
        try write("x", localRoot.appendingPathComponent(".DS_Store"))
        let sameDate = try XCTUnwrap(fm.attributesOfItem(atPath: localRoot.appendingPathComponent("same.txt").path)[.modificationDate] as? Date)

        let conn = RemoteConnection(target: try ConnectionTarget.from(profile()))
        try await conn.connect(prompter: ScriptedPrompter())
        defer { conn.close() }
        let remoteRoot = "/home/tester/upload/mirror-\(UUID().uuidString.prefix(6))"
        try await conn.run { b, _ in try b.mkdir(remoteRoot); try b.mkdir(remoteRoot + "/gone") }
        try await put(conn, remoteRoot + "/changed.txt", "v1")
        try await put(conn, remoteRoot + "/same.txt", "same", mtime: sameDate)
        try await put(conn, remoteRoot + "/old.txt", "old")
        try await put(conn, remoteRoot + "/gone/x.txt", "gone x")

        let excludes = Mirror.patterns(Mirror.defaultExcludes)
        let l = try Mirror.scanLocal(localRoot, excludes: excludes, cancel: CancelToken())
        let r = try await conn.run { b, c in try Mirror.scanRemote(remoteRoot, backend: b, excludes: excludes, cancel: c) }
        let plan = Mirror.plan(.toHost, local: l.nodes, remote: r.nodes, localRoot: localRoot.path, remoteRoot: remoteRoot)
        XCTAssertEqual(plan.newFiles.map(\.rel).sorted(), ["dir ü/inner.txt", "new.txt"])
        XCTAssertEqual(plan.updated.map(\.rel), ["changed.txt"])
        XCTAssertEqual(plan.deleted.map(\.rel), ["gone", "old.txt"])
        XCTAssertEqual(plan.unchanged, 1)

        let q = TransferQueue(persist: false)
        await q.configure(prompter: ScriptedPrompter(), resolver: ScriptedResolver(.skip)) { _ in }
        let sel = MirrorSelection(copyNew: true, updated: Set(plan.updated.map(\.rel)), deleted: Set(plan.deleted.map(\.rel)))
        let out = try await MirrorRunner.run(plan, sel, profile: profile(), connection: conn, queue: q, backupLimit: 10_000_000,
                                             trash: { url in
                                                 let dest = bin.appendingPathComponent(url.lastPathComponent)
                                                 try FileManager.default.moveItem(at: url, to: dest)
                                                 return dest
                                             }, status: { _ in })
        XCTAssertTrue(out.failures.isEmpty, "\(out.failures)")
        XCTAssertEqual(out.copied, 2)
        XCTAssertEqual(out.replaced, 1)
        XCTAssertEqual(out.deleted, 2)

        // The host now matches the Mac.
        let changedNow = try await get(conn, remoteRoot + "/changed.txt")
        XCTAssertEqual(changedNow, "v2 longer")
        let names = try await conn.run { b, c in try b.list(remoteRoot, cancel: c) }.map(\.name).sorted()
        // macOS hands out decomposed names; compare in one form.
        XCTAssertEqual(names.map { $0.precomposedStringWithCanonicalMapping }, ["changed.txt", "dir ü", "new.txt", "same.txt"])
        let dirName = try XCTUnwrap(names.first { $0.hasPrefix("dir") })
        let innerNow = try await get(conn, remoteRoot + "/" + dirName + "/inner.txt")
        XCTAssertEqual(innerNow, "nested")

        // What was replaced or deleted is in the "Bin", with its folders.
        let saved = try XCTUnwrap(out.binFolder)
        XCTAssertEqual(try String(contentsOf: saved.appendingPathComponent("changed.txt"), encoding: .utf8), "v1")
        XCTAssertEqual(try String(contentsOf: saved.appendingPathComponent("old.txt"), encoding: .utf8), "old")
        XCTAssertEqual(try String(contentsOf: saved.appendingPathComponent("gone/x.txt"), encoding: .utf8), "gone x")

        // Mirroring again finds nothing to do.
        let l2 = try Mirror.scanLocal(localRoot, excludes: excludes, cancel: CancelToken())
        let r2 = try await conn.run { b, c in try Mirror.scanRemote(remoteRoot, backend: b, excludes: excludes, cancel: c) }
        let again = Mirror.plan(.toHost, local: l2.nodes, remote: r2.nodes, localRoot: localRoot.path, remoteRoot: remoteRoot)
        XCTAssertTrue(again.isEmpty, "new \(again.newFiles.map(\.rel)) upd \(again.updated.map(\.rel)) del \(again.deleted.map(\.rel))")

        try await conn.run { b, c in try MirrorRunner.deleteTree(DirectoryEntry(name: "m", path: remoteRoot, kind: .directory), backend: b, cancel: c, depth: 0) }
    }

    func testMirrorToMacMovesExtrasToTheBin() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("mirror-\(UUID().uuidString)")
        let localRoot = base.appendingPathComponent("copy")
        let bin = base.appendingPathComponent("bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try write("mine", localRoot.appendingPathComponent("extra.txt"))
        try write("local old", localRoot.appendingPathComponent("doc.txt"))

        let conn = RemoteConnection(target: try ConnectionTarget.from(profile()))
        try await conn.connect(prompter: ScriptedPrompter())
        defer { conn.close() }
        let remoteRoot = "/home/tester/upload/mirror-\(UUID().uuidString.prefix(6))"
        try await conn.run { b, _ in try b.mkdir(remoteRoot) }
        try await put(conn, remoteRoot + "/doc.txt", "host version, longer")
        try await put(conn, remoteRoot + "/fresh.txt", "fresh")

        let l = try Mirror.scanLocal(localRoot, excludes: [], cancel: CancelToken())
        let r = try await conn.run { b, c in try Mirror.scanRemote(remoteRoot, backend: b, excludes: [], cancel: c) }
        let plan = Mirror.plan(.toMac, local: l.nodes, remote: r.nodes, localRoot: localRoot.path, remoteRoot: remoteRoot)
        let q = TransferQueue(persist: false)
        await q.configure(prompter: ScriptedPrompter(), resolver: ScriptedResolver(.skip)) { _ in }
        // Review: the delete is unticked this time, so extra.txt stays.
        let sel = MirrorSelection(copyNew: true, updated: ["doc.txt"], deleted: [])
        let out = try await MirrorRunner.run(plan, sel, profile: profile(), connection: conn, queue: q, backupLimit: 10_000_000,
                                             trash: { url in
                                                 let dest = bin.appendingPathComponent(url.lastPathComponent)
                                                 try FileManager.default.moveItem(at: url, to: dest)
                                                 return dest
                                             }, status: { _ in })
        XCTAssertTrue(out.failures.isEmpty, "\(out.failures)")
        XCTAssertEqual(try String(contentsOf: localRoot.appendingPathComponent("doc.txt"), encoding: .utf8), "host version, longer")
        XCTAssertEqual(try String(contentsOf: localRoot.appendingPathComponent("fresh.txt"), encoding: .utf8), "fresh")
        XCTAssertTrue(fm.fileExists(atPath: localRoot.appendingPathComponent("extra.txt").path), "an unticked delete is left alone")
        let saved = try XCTUnwrap(out.binFolder)
        XCTAssertEqual(try String(contentsOf: saved.appendingPathComponent("doc.txt"), encoding: .utf8), "local old")

        // Now with the delete ticked: it goes to the Bin, not away.
        let l2 = try Mirror.scanLocal(localRoot, excludes: [], cancel: CancelToken())
        let plan2 = Mirror.plan(.toMac, local: l2.nodes, remote: r.nodes, localRoot: localRoot.path, remoteRoot: remoteRoot)
        XCTAssertEqual(plan2.deleted.map(\.rel), ["extra.txt"])
        let out2 = try await MirrorRunner.run(plan2, MirrorSelection(copyNew: false, updated: [], deleted: ["extra.txt"]), profile: profile(),
                                              connection: conn, queue: q, backupLimit: 10_000_000,
                                              trash: { url in
                                                  let dest = bin.appendingPathComponent(url.lastPathComponent + "-2")
                                                  try FileManager.default.moveItem(at: url, to: dest)
                                                  return dest
                                              }, status: { _ in })
        XCTAssertFalse(fm.fileExists(atPath: localRoot.appendingPathComponent("extra.txt").path))
        XCTAssertEqual(try String(contentsOf: try XCTUnwrap(out2.binFolder).appendingPathComponent("extra.txt"), encoding: .utf8), "mine")
        try await conn.run { b, c in try MirrorRunner.deleteTree(DirectoryEntry(name: "m", path: remoteRoot, kind: .directory), backend: b, cancel: c, depth: 0) }
    }
}
