import XCTest
@testable import EasyFTPCore

final class LocalSizerTests: XCTestCase {
    func testCountsTreeAndTopLevelSeparately() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sizer-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("site/css/deep"), withIntermediateDirectories: true)
        try Data(count: 100).write(to: root.appendingPathComponent("site/index.html"))
        try Data(count: 50).write(to: root.appendingPathComponent("site/css/a.css"))
        try Data(count: 7).write(to: root.appendingPathComponent("site/css/deep/b.css"))
        try Data(count: 3).write(to: root.appendingPathComponent("loose.txt"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("site/link"), withDestinationURL: URL(fileURLWithPath: "/etc"))
        defer { try? fm.removeItem(at: root) }

        let m = LocalSizer.measure([root.appendingPathComponent("site").path, root.appendingPathComponent("loose.txt").path])
        XCTAssertEqual(m.files, 4)
        XCTAssertEqual(m.bytes, 160)
        XCTAssertEqual(m.subfolders, 2)
        XCTAssertEqual(m.topLevelFiles, 2, "index.html and loose.txt")
        XCTAssertEqual(m.topLevelBytes, 103)
        XCTAssertEqual(m.selectedFolders, 1)
        XCTAssertFalse(m.truncated)

        let capped = LocalSizer.measure([root.appendingPathComponent("site").path], limit: 2)
        XCTAssertTrue(capped.truncated)
    }
}
