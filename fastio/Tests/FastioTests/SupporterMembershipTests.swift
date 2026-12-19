import XCTest
@testable import Fastio

final class SupporterMembershipTests: XCTestCase {
    func testBackendTierRequiresActiveMembership() throws {
        func label(_ json: String) throws -> String { try SupporterMembership.decode(Data(json.utf8)).label }
        XCTAssertEqual(try label("[]"), "No active membership")
        XCTAssertEqual(try label(#"[{"tier":"SUPPORTER_PLUS","status":"active"}]"#), "Supporter Plus")
        XCTAssertEqual(try label(#"[{"tier":"SUPPORTER","status":"inactive","provider_connected":true}]"#), "Connected · no active membership")
        XCTAssertThrowsError(try label(#"{"error":"unauthorized"}"#))
    }
}
