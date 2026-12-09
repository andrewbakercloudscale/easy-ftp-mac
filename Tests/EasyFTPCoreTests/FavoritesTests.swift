import XCTest
@testable import EasyFTPCore

/// Favourite folders: one set per session (host profile), kept per side, browser-bookmark style.
final class FavoritesTests: XCTestCase {
    func testToggleAddsThenRemoves() {
        var p = HostProfile(label: "x")
        XCTAssertTrue(p.toggleFavorite("/var/log", on: .remote))
        XCTAssertTrue(p.isFavorite("/var/log", on: .remote))
        XCTAssertFalse(p.isFavorite("/var/log", on: .local), "sides are separate")
        XCTAssertEqual(p.favorites(on: .remote).first?.name, "log")
        XCTAssertFalse(p.toggleFavorite("/var/log", on: .remote))
        XCTAssertTrue(p.favorites(on: .remote).isEmpty)
    }

    func testRootIsNamedSlash() {
        var p = HostProfile(label: "x")
        p.toggleFavorite("/", on: .remote)
        XCTAssertEqual(p.favorites(on: .remote).first?.name, "/")
    }

    func testUnsafeOrRelativePathsAreRefused() {
        var p = HostProfile(label: "x")
        XCTAssertFalse(p.toggleFavorite("relative/path", on: .remote))
        XCTAssertFalse(p.toggleFavorite("/a\r\nDELE x", on: .remote))
        XCTAssertFalse(p.toggleFavorite("/tmp\nx", on: .local))
        XCTAssertNil(p.favorites.flatMap { $0.isEmpty ? nil : $0 })
    }

    func testLimitPerSide() {
        var p = HostProfile(label: "x")
        for i in 0..<HostProfile.maxFavoritesPerSide { XCTAssertTrue(p.toggleFavorite("/d\(i)", on: .remote)) }
        XCTAssertFalse(p.toggleFavorite("/one-too-many", on: .remote))
        XCTAssertTrue(p.toggleFavorite("/Users", on: .local), "the limit is per side")
    }

    func testRenameAndMoveStayOnTheirSide() {
        var p = HostProfile(label: "x")
        p.toggleFavorite("/a", on: .remote)
        p.toggleFavorite("/m", on: .local)
        p.toggleFavorite("/b", on: .remote)
        let b = p.favorites(on: .remote)[1].id
        p.moveFavorite(b, by: -1)
        XCTAssertEqual(p.favorites(on: .remote).map(\.path), ["/b", "/a"])
        p.moveFavorite(b, by: -1)
        XCTAssertEqual(p.favorites(on: .remote).map(\.path), ["/b", "/a"], "no move past the start")
        XCTAssertEqual(p.favorites(on: .local).map(\.path), ["/m"])
        p.renameFavorite(b, to: "  Builds  ")
        XCTAssertEqual(p.favorites(on: .remote)[0].name, "Builds")
        p.renameFavorite(b, to: "bad\nname")
        XCTAssertEqual(p.favorites(on: .remote)[0].name, "Builds")
        p.removeFavorite(b)
        XCTAssertEqual(p.favorites(on: .remote).map(\.path), ["/a"])
    }

    func testOldProfilesWithoutFavoritesStillDecode() throws {
        let json = #"{"id":"6F1F0C0A-0000-4000-8000-000000000001","label":"Old","host":"h","port":22,"username":"u","protocolKind":"sftp","auth":"password","color":"blue","scpOnly":false,"plainFTPAcknowledged":false,"linkedNavigation":false,"notes":"","created":0}"#
        let p = try JSONDecoder().decode(HostProfile.self, from: Data(json.utf8))
        XCTAssertNil(p.favorites)
        XCTAssertTrue(p.favorites(on: .remote).isEmpty)
    }

    func testExportKeepsHostFoldersOnlyAndImportRevalidates() throws {
        var p = HostProfile(label: "x", host: "h")
        p.toggleFavorite("/srv/www", on: .remote)
        p.toggleFavorite("/Users/someone/Secret", on: .local)
        let data = try ProfileStore.export([p])
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("someone"), "Mac paths never leave this Mac")
        let back = try ProfileStore.importProfiles(data)
        XCTAssertEqual(back.first?.favorites?.map(\.path), ["/srv/www"])

        // A hand-edited file cannot smuggle in unsafe host paths or Mac paths.
        var evil = HostProfile(label: "e", host: "h")
        evil.favorites = [FavoriteFolder(side: .remote, path: "/ok"),
                          FavoriteFolder(side: .remote, path: "/x\r\nDELE y"),
                          FavoriteFolder(side: .remote, path: "../etc"),
                          FavoriteFolder(side: .local, path: "/Users/victim")]
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        let env = JSONStore.Envelope(schema: ProfileStore.schema, saved: Date(), items: [evil])
        let imported = try ProfileStore.importProfiles(try e.encode(env))
        XCTAssertEqual(imported.first?.favorites?.map(\.path), ["/ok"])
    }
}
