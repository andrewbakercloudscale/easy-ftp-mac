@testable import EasyFTPCore
import XCTest

final class FolderSyncTests: XCTestCase {
    func testBaseItselfIsEmpty() {
        XCTAssertEqual(FolderSync.relative("/var/www", base: "/var/www"), "")
    }

    func testBelowBase() {
        XCTAssertEqual(FolderSync.relative("/var/www/site/assets", base: "/var/www"), "site/assets")
        XCTAssertEqual(FolderSync.relative("/srv", base: "/"), "srv")
    }

    func testSiblingWithSharedPrefixIsOutside() {
        XCTAssertNil(FolderSync.relative("/var/www2/x", base: "/var/www"))
        XCTAssertNil(FolderSync.relative("/Users/me/site-old", base: "/Users/me/site"))
    }

    func testAboveBaseIsOutside() {
        XCTAssertNil(FolderSync.relative("/var", base: "/var/www"))
    }

    func testClimbingOutIsRefused() {
        XCTAssertNil(FolderSync.relative("/var/www/../etc", base: "/var/www"))
    }
}
