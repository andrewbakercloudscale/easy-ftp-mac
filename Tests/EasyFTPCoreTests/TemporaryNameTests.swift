@testable import EasyFTPCore
import Foundation
import XCTest

/// An in-memory server that records every path written and renamed.
private final class MemoryBackend: RemoteBackend {
    var files: [String: Data] = [:]
    var written: [String] = []
    var renames: [(String, String)] = []
    var capabilities: Capabilities = [.list, .stat, .read, .write, .rename, .remove, .resume, .safeCommit]
    var protocolDescription: String { "Memory" }

    func open(cancel: CancelToken) throws -> HostKeyInfo? { nil }
    func authenticate(_ c: Credentials, cancel: CancelToken) throws {}
    func home() throws -> String { "/" }
    func list(_ path: String, cancel: CancelToken) throws -> [DirectoryEntry] { [] }
    func stat(_ path: String) throws -> DirectoryEntry {
        guard let d = files[path] else { throw FTPError.notFound(path) }
        return DirectoryEntry(name: RemotePath.name(path), path: path, kind: .file, size: Int64(d.count))
    }
    func read(_ path: String, offset: Int64, cancel: CancelToken, sink: (UnsafeRawBufferPointer) throws -> Void) throws {}
    func write(_ path: String, offset: Int64, size: Int64?, mtime: Date?, cancel: CancelToken,
               source: (UnsafeMutableRawBufferPointer) throws -> Int) throws {
        written.append(path)
        var data = Data()
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: 4096, alignment: 1)
        defer { buf.deallocate() }
        while true {
            let n = try source(buf)
            if n == 0 { break }
            data.append(contentsOf: UnsafeRawBufferPointer(rebasing: buf[0..<n]))
        }
        files[path] = data
    }
    func mkdir(_ path: String) throws {}
    func rename(_ from: String, _ to: String) throws {
        renames.append((from, to))
        files[to] = files.removeValue(forKey: from)
    }
    func remove(_ path: String, isDirectory: Bool) throws { files[path] = nil }
    func setModified(_ path: String, date: Date) throws {}
    func close() {}
}

final class TemporaryNameTests: XCTestCase {
    private func job(_ local: String) -> TransferJob {
        TransferJob(id: UUID(), batchID: UUID(), direction: .upload, kind: .file, localPath: local, remotePath: "/site/index.html",
                    profile: HostProfile(label: "t", host: "h", username: "u"), dependsOn: nil, state: .pending, bytesDone: 0,
                    totalBytes: nil, bytesPerSecond: 0, created: Date(), attempts: 0, sourceSize: nil, sourceModified: nil,
                    replaceApproved: false)
    }

    private func sample() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tmpname-\(UUID().uuidString).html")
        try Data(repeating: 65, count: 10_000).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url.path
    }

    func testUploadWritesHiddenPartThenRenames() throws {
        let b = MemoryBackend()
        _ = try TransferEngine.upload(job(try sample()), backend: b, cancel: CancelToken(), temporaryName: true, progress: { _ in }, phase: { _ in })
        XCTAssertEqual(b.written.count, 1)
        let temp = try XCTUnwrap(b.written.first)
        XCTAssertNotEqual(temp, "/site/index.html", "the bytes must never be written under the real name")
        XCTAssertTrue(RemotePath.name(temp).hasPrefix(".index.html.easyftp-"))
        XCTAssertTrue(temp.hasSuffix(".part"))
        XCTAssertEqual(b.renames.map(\.1), ["/site/index.html"])
        XCTAssertEqual(b.files["/site/index.html"]?.count, 10_000)
        XCTAssertNil(b.files[temp])
    }

    func testOptionOffWritesStraightToTheRealName() throws {
        let b = MemoryBackend()
        _ = try TransferEngine.upload(job(try sample()), backend: b, cancel: CancelToken(), temporaryName: false, progress: { _ in }, phase: { _ in })
        XCTAssertEqual(b.written, ["/site/index.html"])
        XCTAssertTrue(b.renames.isEmpty)
        XCTAssertEqual(b.files["/site/index.html"]?.count, 10_000)
    }

    func testQueueDefaultsToTemporaryNames() async {
        let on = await TransferQueue.shared.temporaryUploadNames
        XCTAssertTrue(on)
    }
}
