import FastioRecs
import Foundation
import XCTest
@testable import Fastio
@testable import FastioRecsBridge

final class HomeCatalogArtworkTests: XCTestCase {
    private let first = UUID(), other = UUID()
    private let base = "https://images.metahub.space/"
    private let imdb = "tt0000049"

    private func address(_ role: String, _ size: String = "medium") -> String {
        "\(base)\(role)/\(size)/\(imdb)/img"
    }

    private var film: MediaItem {
        MediaItem(id: imdb, type: .movie, name: "Film", poster: address("poster", "small"),
                  background: address("background"), logo: address("logo"))
    }

    func testAlreadyDownloadedResolutionsServeAnUnsavedMovieWithoutExtraLookups() async throws {
        var shelf = ForYouSpotlight.ShelfArtwork(owner: first)
        shelf.record([film], profile: first)
        let input = ForYouSpotlight(series: [:], library: [], recent: [], page: nil,
                                    shelfArt: shelf.snapshot(for: first))
        let details = ForYouSpotlightCache(settings: EnrichmentSettings(tmdbModules: [.artwork]))
        let art = await input.metadata(resolved: ["movie:" + imdb: 49], cache: details) { _ in
            XCTFail("Adding a film should not trigger an extra details lookup")
            return nil
        }
        let metadata = try XCTUnwrap(art.first)
        let id = TitleID(.movie, 49)
        XCTAssertEqual(metadata.id, id)
        let keys: Set = [address("poster"), address("background", "large"), address("logo")]
        let cache = RecsArtworkCache { key, _ in keys.contains(key) }
        let candidate = Page.Spotlight(template: "film-title-art", title: id, subject: "Film")
        let card = try XCTUnwrap(cache.spotlight(candidate, title: Title(id: id, name: "Film"),
                                                 metadata: metadata))
        XCTAssertEqual(card.poster, address("poster"))
        XCTAssertEqual(card.backdrop, address("background", "large"))
        XCTAssertEqual(card.logo, address("logo"))
        XCTAssertEqual(card.spotlightStyle, .filmTitleArt)

        // A later disk trim can remove one variant without losing the pick.
        let remaining: Set = [address("poster", "large"), address("background"), address("logo", "small")]
        let revised = RecsArtworkCache { key, _ in remaining.contains(key) }
        let page = RecsPage(hero: nil, rows: [], spotlight: card)
        let pick = try XCTUnwrap(revised.prepare(page, now: .now)?.spotlight)
        XCTAssertEqual(pick.poster, address("poster", "large"))
        XCTAssertEqual(pick.backdrop, address("background"))
        XCTAssertEqual(pick.logo, address("logo", "small"))
        XCTAssertEqual(pick.id, id)
    }

    func testNoMatchFromADifferentTitleProfileOrMediaKind() async {
        var shelf = ForYouSpotlight.ShelfArtwork(owner: first)
        shelf.record([film], profile: other)
        XCTAssertTrue(shelf.snapshot(for: first).isEmpty)
        shelf.record([film, film], profile: first)
        XCTAssertTrue(shelf.snapshot(for: other).isEmpty)
        XCTAssertEqual(shelf.snapshot(for: first).count, 1)
        let input = ForYouSpotlight(series: [:], library: [], recent: [], page: nil,
                                    shelfArt: shelf.snapshot(for: first))
        let unresolved = await input.metadata(resolved: ["tv:" + imdb: 49],
            cache: ForYouSpotlightCache(settings: EnrichmentSettings())) { _ in nil }
        XCTAssertTrue(unresolved.isEmpty)
        let keys: Set = [address("poster", "large"), address("logo"),
                         address("background").replacingOccurrences(of: imdb, with: "tt0000031")]
        let cache = RecsArtworkCache { key, _ in keys.contains(key) }
        let card = RecsPage.Card(id: TitleID(.movie, 49), name: "Film", poster: film.poster,
            backdrop: film.background, template: "film-title-art", logo: film.logo)
        XCTAssertNil(cache.prepare(RecsPage(hero: nil, rows: [], spotlight: card), now: .now))
    }

    func testNoPrivateOrMismatchedKeysAndNoUnboundedShelfRetention() {
        var shelf = ForYouSpotlight.ShelfArtwork(owner: first)
        let invalid = [
            address("logo") + "?stale=1", address("logo") + "#old",
            address("poster"), address("logo", "other"),
            address("logo").replacingOccurrences(of: imdb, with: "tt0000012"),
            "https://other.invalid/title.png"
        ]
        let bad = invalid.map { MediaItem(id: imdb, type: .movie, name: "Film", logo: $0) }
        shelf.record(bad, profile: first)
        XCTAssertTrue(shelf.snapshot(for: first).isEmpty)
        for start in [100, 200, 300] {
            let items = (start..<(start + 60)).map {
                MediaItem(id: "tmdb:\($0)", type: .movie, name: "Item", logo: "https://image.tmdb.org/t/p/w300/logo\($0).png")
            }
            shelf.record(items, profile: first)
        }
        XCTAssertEqual(shelf.snapshot(for: first).count, 36)
        XCTAssertEqual(shelf.snapshot(for: first).first?.id, "tmdb:300")
        XCTAssertEqual(shelf.snapshot(for: first).last?.id, "tmdb:217")
    }
}
