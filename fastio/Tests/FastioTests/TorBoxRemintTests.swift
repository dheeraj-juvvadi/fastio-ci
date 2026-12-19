import XCTest
@testable import Fastio

final class TorBoxRemintTests: XCTestCase {
    func testRemovedKeyFailsWithoutMinting() {
        do {
            _ = try DaemonPlaybackSession.torboxKeyForRemint(hadTorBox: true, current: "   ")
            XCTFail("a removed key must not produce a client")
        } catch DebridError.torboxKeyRemoved {
            // expected: no TorBox call is made with the stale key
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testReplacedKeyIsUsedAtMintTime() throws {
        let key = try XCTUnwrap(
            DaemonPlaybackSession.torboxKeyForRemint(hadTorBox: true, current: " new-key \n")
        )
        XCTAssertEqual(key, "new-key")
    }

    func testSessionsWithoutTorBoxNeverMint() throws {
        XCTAssertNil(try DaemonPlaybackSession.torboxKeyForRemint(hadTorBox: false, current: "unused"))
    }
}
