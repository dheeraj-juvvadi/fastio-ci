import XCTest
@testable import Fastio

final class PictoriumEndpointTests: XCTestCase {
    func testPosterURLCarriesTheRevisionAndTitle() throws {
        let url = try XCTUnwrap(PictoriumEndpoint.make(
            instance: "https://pictorium.example/",
            type: "movie",
            tmdbID: 603,
            title: "The Matrix"
        ))
        XCTAssertEqual(url.path, "/api/poster/movie/603")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let values = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value) })
        XCTAssertEqual(values["rv"], "35c3221955")
        XCTAssertEqual(values["lang"], "en")
        XCTAssertEqual(values["region"], "US")
        XCTAssertEqual(values["ranking"], "0")
        XCTAssertEqual(values["title"], "The Matrix")
    }

    func testPosterURLNeverContainsTheAPIKey() throws {
        let url = try XCTUnwrap(PictoriumEndpoint.make(
            instance: "https://pictorium.example", type: "series", tmdbID: 1399, title: "Game of Thrones"
        ))
        XCTAssertEqual(url.path, "/api/poster/series/1399")
        XCTAssertFalse(url.absoluteString.contains("api_key"))
        XCTAssertNil(URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "key" }))
    }

    func testRetryAfterSeconds() throws {
        let response = try XCTUnwrap(HTTPURLResponse(
            url: URL(string: "https://pictorium.example")!,
            statusCode: 503,
            httpVersion: nil,
            headerFields: ["Retry-After": "120"]
        ))
        XCTAssertEqual(PictoriumPosterService.retryAfter(response), 120)
    }

    func testRetryAfterHTTPDate() throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let stamp = formatter.string(from: Date().addingTimeInterval(90))
        let response = try XCTUnwrap(HTTPURLResponse(
            url: URL(string: "https://pictorium.example")!,
            statusCode: 503,
            httpVersion: nil,
            headerFields: ["Retry-After": stamp]
        ))
        let value = try XCTUnwrap(PictoriumPosterService.retryAfter(response))
        XCTAssertEqual(value, 90, accuracy: 2)
    }
}
