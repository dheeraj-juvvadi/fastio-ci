import XCTest
@testable import Fastio

final class PlayerMenuResetTests: XCTestCase {
    @MainActor
    func testClosedMenuCannotWriteOldTrackOrSubtitleSettings() throws {
        let model = PlayerMenuModel()
        var writes: [String] = []
        model.setProperty = { name, _ in writes.append(name) }
        let payload = #"{"session":1,"kind":"sub","origin":[0,0,1,1],"right":1,"bottom":1,"subs":[{"id":"7","name":"Old subtitle","meta":"","selected":false}],"audio":[],"speeds":[],"scale":1,"boxed":false,"delay":0}"#
        model.receive(payload)
        let entry = try XCTUnwrap(model.payload?.subs.first)
        // Reset closes the menu while its native collapse animation is active.
        model.receive("")
        model.select(entry)
        model.setScale(2)
        model.setBoxed(false)
        model.nudgeDelay(0.1)
        XCTAssertTrue(writes.isEmpty)

        // A later menu session can still control the replacement file.
        model.receive(payload.replacingOccurrences(of: "\"session\":1", with: "\"session\":2"))
        model.select(entry)
        XCTAssertEqual(writes, ["sid"])
    }

    @MainActor
    func testSecondTrackCarriesIndependentSelectionAndSync() throws {
        let model = PlayerMenuModel()
        var writes: [[String]] = []
        model.setProperty = { writes.append([$0, $1]) }
        model.receive(#"{"session":1,"kind":"sub","origin":[0,0,1,1],"right":1,"bottom":1,"subs":[{"id":"no","name":"Off","selected":false},{"id":"1","name":"English","selected":true},{"id":"2","name":"French","selected":false}],"audio":[],"speeds":[],"scale":1,"boxed":false,"delay":1.5,"secondaryID":"no","secondaryDelay":0,"secondaryPosition":0}"#)
        model.switchTab(.secondary)
        XCTAssertEqual(model.entries.compactMap(\.id), ["no", "2"])
        model.select(try XCTUnwrap(model.entries.last))
        model.nudgeDelay(-0.1)
        model.setSecondaryPosition(50)
        XCTAssertEqual(writes, [["secondary-sid","2"], ["secondary-sub-delay","-0.1"], ["secondary-sub-pos","50"]])
        XCTAssertEqual(model.payload?.delay, 1.5)
        XCTAssertEqual(model.entries.first(where: \.selected)?.id, "2")
        model.switchTab(.sub)
        XCTAssertEqual(model.entries.compactMap(\.id), ["no", "1"])
        XCTAssertEqual(model.entries.first(where: \.selected)?.id, "1")
        model.switchTab(.secondary)
        model.select(try XCTUnwrap(model.entries.first))
        model.nudgeDelay(0.1)
        model.setSecondaryPosition(100)
        XCTAssertEqual(writes.count, 4)
        XCTAssertEqual(writes.last, ["secondary-sid", "no"])
    }
}
