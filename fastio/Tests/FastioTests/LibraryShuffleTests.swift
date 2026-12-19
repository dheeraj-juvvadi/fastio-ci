import XCTest
@testable import Fastio

final class LibraryShuffleTests: XCTestCase {
    func testSelectionReordersWithoutLosingTitlesOrMovingFilteredItems() throws {
        let titles = (0..<60).map { LibraryItem(id: "tt\($0)", type: "movie", name: "Title \($0)") }
        let first = sortLibraryItems(titles, option: .shuffle, shuffleSeed: 7).map(\.id)
        let next = sortLibraryItems(titles, option: .shuffle, shuffleSeed: 8).map(\.id)
        XCTAssertEqual(Set(first), Set(titles.map(\.id)))
        XCTAssertNotEqual(first, next)
        let subset = Array(titles.prefix(15))
        let ids = Set(subset.map(\.id))
        XCTAssertEqual(sortLibraryItems(subset.reversed(), option: .shuffle, shuffleSeed: 7).map(\.id),
                       first.filter(ids.contains))
        XCTAssertEqual(try JSONDecoder().decode(LibrarySortOption.self, from: JSONEncoder().encode(LibrarySortOption.shuffle)), .shuffle)
    }
}
