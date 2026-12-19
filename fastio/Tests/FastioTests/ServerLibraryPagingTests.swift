import XCTest
@testable import Fastio

final class ServerLibraryPagingTests: XCTestCase {
    func testOverlappingLibrariesCanEachAdvanceWithoutInflatingTitleCount() async throws {
        let libraries = ["a", "b"].map { MediaServerLibrary(id: $0, name: $0, type: "movie") }
        let server = MediaServerConnection(provider: .jellyfin, address: "https://example.invalid", userID: "u", name: "Test", libraries: libraries)
        var requests: [Int] = []
        let cache = try await MediaServerClient.assemble(server) { library, offset in
            requests.append(offset)
            let rows: [[String: Any]] = (offset..<min(offset + 200, 401)).map {
                ["Id": library.id + String($0), "Name": "Movie \($0)", "ProviderIds": ["Imdb": "tt\($0)"]]
            }
            return (rows, 401)
        }
        XCTAssertEqual(requests, [0, 200, 400, 0, 200, 400])
        XCTAssertEqual(cache.snapshot.items.count, 401)
        let movie = try XCTUnwrap(cache.snapshot.items.first)
        let selected = Set(["server:\(server.id):b"])
        XCTAssertEqual(cache.playableReference(for: movie, selected: selected)?.itemID, "b0")
        var legacy = cache
        legacy.references = [.init(mediaKey: movie.displayKey, itemID: "a0")]
        XCTAssertNil(legacy.playableReference(for: movie, selected: selected))
        XCTAssertEqual(legacy.playableReference(for: movie, selected: movie.listKeys)?.itemID, "a0")
        XCTAssertTrue(cache.snapshot.items.allSatisfy { $0.listKeys.count == 2 })
    }
}
