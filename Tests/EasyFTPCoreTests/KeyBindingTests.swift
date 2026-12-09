import XCTest
@testable import EasyFTPCore

final class KeyBindingTests: XCTestCase {
    func testParseAndFormatRoundTrip() {
        let b = KeyBinding(string: "shift+cmd+T")
        XCTAssertEqual(b?.key, "t")
        XCTAssertEqual(b?.modifiers, [.cmd, .shift])
        XCTAssertEqual(b?.description, "shift+cmd+t")
        XCTAssertEqual(b?.display, "⇧⌘T")
        XCTAssertEqual(KeyBinding(string: b!.description), b)
    }

    func testAliasesNamedKeysAndPlus() {
        XCTAssertEqual(KeyBinding(string: "control+alt+left")?.display, "⌃⌥←")
        XCTAssertEqual(KeyBinding(string: "ctrl+delete")?.display, "⌃⌫")
        XCTAssertEqual(KeyBinding(string: "cmd++")?.key, "+")
        XCTAssertEqual(KeyBinding(string: "cmd+]")?.key, "]")
    }

    func testRejectsJunk() {
        for bad in ["", "cmd+", "hyper+k", "cmd+leftt", "cmd+ab", "cmd+\n", "cmd+ "] {
            XCTAssertNil(KeyBinding(string: bad), bad)
        }
        XCTAssertFalse(KeyBinding(string: "shift+k")!.isUsable, "would steal typing")
        XCTAssertTrue(KeyBinding(string: "ctrl+1")!.isUsable)
    }

    func testFileParsingReportsProblemsAndKeepsGoodLines() throws {
        let json = #"{"newTab":"cmd+shift+n","closeTab":null,"bogus":"cmd+x","upload":"cmd+nope","refresh":"k"}"#
        let r = ShortcutFile.parse(Data(json.utf8), knownIDs: ["newTab", "closeTab", "upload", "refresh"])
        XCTAssertEqual(r.bindings["newTab"]!, KeyBinding("n", [.cmd, .shift]))
        XCTAssertNotNil(r.bindings["closeTab"])
        XCTAssertNil(r.bindings["closeTab"]!, "null switches a shortcut off")
        XCTAssertNil(r.bindings["upload"])
        XCTAssertNil(r.bindings["refresh"])
        XCTAssertEqual(r.problems.count, 3)

        let out = try ShortcutFile.encode(r.bindings)
        let again = ShortcutFile.parse(out, knownIDs: ["newTab", "closeTab"])
        XCTAssertEqual(again.bindings.count, 2)
        XCTAssertTrue(again.problems.isEmpty)
    }

    func testNotJSONIsAProblemNotACrash() {
        XCTAssertEqual(ShortcutFile.parse(Data("nope".utf8), knownIDs: []).problems.count, 1)
    }
}
