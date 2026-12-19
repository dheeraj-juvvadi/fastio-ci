import XCTest
@testable import Fastio

final class TMDBFindResponseTests: XCTestCase {
    /// TMDB sends snake_case keys. Without the mapping every IMDb lookup
    /// decoded as empty, so Pictorium never got a TMDB id.
    func testDecodesSnakeCaseResults() throws {
        let json = #"{"movie_results":[{"id":603}],"tv_results":[{"id":1399}],"person_results":[]}"#
        let decoded = try JSONDecoder().decode(TMDBFindResponse.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.movieResults?.first?.id, 603)
        XCTAssertEqual(decoded.tvResults?.first?.id, 1399)
    }
}
