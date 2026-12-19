import FastioRecs
import Foundation
import XCTest
@testable import Fastio
@testable import FastioRecsBridge

final class RecsSpotlightCandidatesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)
    private let poster = "https://art.fixture.invalid/poster.jpg"
    private let backdrop = "https://art.fixture.invalid/backdrop.jpg"
    private let logo = "https://art.fixture.invalid/logo.png"

    private func film(_ id: Int, lane: Lane = .love, era: TastePeriod = .current) -> RecsPage.Card {
        RecsPage.Card(id: TitleID(.movie, id), name: "Film \(id)", poster: poster, backdrop: backdrop,
                      lane: lane, propensity: 0.6, template: "film-title-art", logo: logo, era: era)
    }

    private func episode(_ id: Int, age: TimeInterval) -> RecsPage.Card {
        RecsPage.Card(id: TitleID(.tv, id), name: "Series \(id)", poster: poster, backdrop: backdrop,
                      template: "new-episode", season: 2, episode: 4, episodeID: "tmdb:\(id):2:4",
                      episodeRelease: now.addingTimeInterval(-age))
    }

    func testLegacyV2SinglePickKeepsItsWireShapeAndMetadataFallback() throws {
        let json = Data("""
        {"version":2,"rows":[],"spotlight":{"id":{"kind":"movie","tmdb":41},"name":"Legacy",
        "poster":"\(poster)","backdrop":"\(backdrop)"}}
        """.utf8)
        let page = try JSONDecoder().decode(RecsPage.self, from: json)
        let original = try XCTUnwrap(page.spotlight)
        XCTAssertEqual(page.spotlights, [original])
        XCTAssertEqual(page, RecsPage(hero: nil, rows: [], spotlight: original))
        XCTAssertEqual(page, RecsArtworkCache { _, _ in true }.prepare(page, now: now))
        let encoded = try JSONEncoder().encode(page)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["version", "rows", "spotlight"])
        XCTAssertEqual(object["version"] as? Int, 2)
        let empty = try JSONDecoder().decode(RecsPage.self, from: Data(#"{"version":2,"rows":[]}"#.utf8))
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(empty.spotlights, [])
        XCTAssertNil(empty.spotlight)
    }

    func testOrderedPicksKeepFirstPerMediaKindAndEncodeOnlyTheBoundedTail() throws {
        let first = film(41)
        let series = episode(41, age: 0)
        let films = (1...20).map { film($0) }
        let input = [first, film(41, lane: .event), series, first] + films
        let expected = [first, series] + Array(films.prefix(10))
        let page = RecsPage(hero: nil, rows: [], spotlights: input)
        XCTAssertEqual(page.spotlights, expected)
        XCTAssertEqual(page.spotlight, first)
        let data = try JSONEncoder().encode(page)
        struct LegacyReader: Decodable { let spotlight: RecsPage.Card? }
        XCTAssertEqual(try JSONDecoder().decode(LegacyReader.self, from: data).spotlight, first)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tail = try XCTUnwrap(object["moreSpotlights"] as? [[String: Any]])
        XCTAssertEqual(tail.count, 11)
        XCTAssertEqual(tail.compactMap { $0["name"] as? String }, expected.dropFirst().map(\.name))
        XCTAssertEqual(try JSONDecoder().decode(RecsPage.self, from: data), page)

        // A saved page also enforces the bound and identity rules on input.
        object["moreSpotlights"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(input))
        let oversized = try JSONSerialization.data(withJSONObject: object)
        XCTAssertEqual(try JSONDecoder().decode(RecsPage.self, from: oversized), page)
        object["version"] = 99
        let future = try JSONDecoder().decode(RecsPage.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(RecsArtworkCache { _, _ in true }.prepare(future, now: now))
    }

    func testFilteredCandidatesPromoteTheNextEligibleTitleAndKeepEpisodeAgeBounds() throws {
        let day: TimeInterval = 86_400
        let missing = RecsPage.Card(id: TitleID(.movie, 80), name: "Evicted", poster: poster,
            backdrop: "https://art.fixture.invalid/gone.jpg", template: "film-title-art", logo: logo)
        let collision = RecsPage.Card(id: TitleID(.movie, 81), name: "Invalid", poster: poster,
            backdrop: backdrop, template: "film-title-art", logo: poster)
        let first = film(7)
        let last = episode(7, age: 14 * day)
        let page = RecsPage(hero: nil, rows: [], spotlights: [
            missing, episode(8, age: 14 * day + 1), film(9, lane: .event), episode(10, age: -1),
            first, film(11, era: .nostalgia), collision, last
        ])
        let keys: Set<String> = [poster, backdrop, logo]
        let cache = RecsArtworkCache { key, _ in keys.contains(key) }
        let prepared = try XCTUnwrap(cache.prepare(page, now: now))
        XCTAssertEqual(prepared.spotlight, first)
        XCTAssertEqual(prepared.spotlights, [first, last])
        XCTAssertEqual(cache.prepare(prepared, now: now.addingTimeInterval(1))?.spotlights, [first])
        XCTAssertNil(RecsArtworkCache { _, _ in false }.prepare(page, now: now))
    }

    func testDiskRevalidationAndPremiumWithdrawalRetainAllOtherPicks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pixel = try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAkQBADs="))
        for key in [poster, backdrop, logo] {
            try pixel.write(to: root.appendingPathComponent(RecsPage.artworkCacheKey(key)))
        }
        let premium = RecsPage.Card(id: TitleID(.movie, 50), name: "Premium", poster: poster,
            backdrop: backdrop, template: "premium-home", premiumUntil: now.addingTimeInterval(60))
        let picks = [film(1), episode(1, age: 0), film(2)]
        let page = RecsPage(hero: nil, rows: [], spotlights: picks, premium: premium)
        let saved = try JSONDecoder().decode(RecsPage.self, from: JSONEncoder().encode(page))
        let prepared = try XCTUnwrap(saved.cached(in: root, now: now))
        XCTAssertEqual(prepared, page)
        let withdrawn = try XCTUnwrap(ForYouAvailability.withoutPremium(prepared))
        XCTAssertEqual(withdrawn.spotlights, picks)
        XCTAssertNil(withdrawn.premium)
        XCTAssertEqual(prepared.cached(in: root, now: now.addingTimeInterval(60)), withdrawn)
        try FileManager.default.removeItem(at: root.appendingPathComponent(RecsPage.artworkCacheKey(logo)))
        XCTAssertEqual(saved.cached(in: root, now: now)?.spotlights, [picks[1]])
    }
}
