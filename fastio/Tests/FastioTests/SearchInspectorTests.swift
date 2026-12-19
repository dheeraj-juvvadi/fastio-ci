import XCTest
@testable import Fastio

final class SearchInspectorTests: XCTestCase {
    private let dune = MediaItem(id: "tmdb:438631", type: .movie, name: "Dune", year: 2021)
    private let second = MediaItem(id: "tmdb:693134", type: .movie, name: "Dune: Part Two", year: 2024)
    private let show = MediaItem(id: "tmdb:438631", type: .tv, name: "Dune: Prophecy")
    private let director = SearchPerson(tmdbID: 137427, name: "Denis Villeneuve", role: "Director")

    func testRankingChangesKeepTheExplicitSelectionAndDropMissingRows() {
        let titles = [second, dune, show]
        let projection = SearchProjection(items: titles, query: "dune", scope: .all, facts: [:])
        XCTAssertEqual(projection.selection(nil)?.item, second)
        let selected = projection.selection(SearchFactsLogic.key(dune))
        XCTAssertEqual(selected?.item, dune)
        let reordered = SearchProjection(items: [show] + titles.dropLast(), query: "dune", scope: .all, facts: [:])
        XCTAssertEqual(reordered.selection(nil)?.item, show)
        XCTAssertEqual(reordered.selection(selected?.id)?.item, dune)
        let filtered = SearchProjection(items: titles, query: "dune", scope: .type("series"), facts: [:])
        XCTAssertEqual(filtered.hits.map(\.item), [show])
        XCTAssertEqual(filtered.selection(selected?.id)?.item, show)
        XCTAssertEqual(filtered.counts.series, 1)
        XCTAssertEqual(filtered.counts.movies, 2)
        XCTAssertEqual(filtered.counts.all, 3)
    }

    func testPeopleAreRealCreditsDeduplicatedInKeyboardOrder() {
        let facts = SearchTitleFacts(languageCode: "en", people: [director, director])
        let keyed = [SearchFactsLogic.key(dune): facts]
        let result = SearchProjection(items: [dune, second], query: "dune", scope: .all, facts: keyed)
        XCTAssertEqual(result.hits.map(\.id), [SearchFactsLogic.key(dune), director.id, SearchFactsLogic.key(second)])
        XCTAssertEqual(result.counts.people, 1)
        XCTAssertEqual(result.counts.all, result.hits.count)
        XCTAssertEqual(result.counts.languages, ["en": 1])
        let name = SearchProjection(items: [], query: "villeneu", scope: .people, facts: keyed, known: [dune])
        XCTAssertEqual(name.hits.map(\.person), [director])
        let unrelated = SearchProjection(items: [], query: "brad", scope: .people, facts: keyed, known: [dune])
        XCTAssertTrue(unrelated.hits.isEmpty)
    }

    func testASingleTitleStaysFirstWhenCreditsArrive() {
        let facts = [SearchFactsLogic.key(dune): SearchTitleFacts(people: [director])]
        let loading = SearchProjection(items: [dune], query: "dune", scope: .all, facts: [:], loading: true)
        let settled = SearchProjection(items: [dune], query: "dune", scope: .all, facts: facts)
        XCTAssertEqual(loading.selection(nil)?.id, settled.selection(nil)?.id)
        XCTAssertEqual(settled.topHit?.item, dune)
        XCTAssertNil(settled.selection(nil)?.person)
        XCTAssertEqual(settled.hits.count, 2)
    }

    func testLanguageFilterNeverGuessesAndAlternateResultsAreExplicit() {
        let facts = [SearchFactsLogic.key(dune): SearchTitleFacts(languageCode: "en")]
        let filtered = SearchProjection(items: [dune, second, show], query: "dune", scope: .language("en"), facts: facts)
        XCTAssertEqual(filtered.hits.map(\.item), [dune])
        XCTAssertNil(filtered.fallbackMessage)
        let fallback = SearchProjection(items: [dune, second], query: "dune", scope: .language("te"), facts: facts)
        XCTAssertEqual(fallback.fallbackMessage, "No Telugu titles match “dune”. One match in English:")
        XCTAssertEqual(fallback.hits.map(\.item), [dune])
        let waiting = SearchProjection(items: [dune], query: "dune", scope: .language("te"), facts: facts, loading: true)
        XCTAssertNil(waiting.fallbackMessage)
        XCTAssertTrue(waiting.hits.isEmpty)
        XCTAssertEqual(SearchFactsLogic.chipLanguages(preferred: ["tel", "te-IN", "none"], counts: ["en": 4, "ta": 2]),
                       ["te", "en", "ta"])
    }

    func testRecentPlaybackIsProfileLocalAndRespectsOptOut() {
        let old = WatchHistoryEntry(id: "1", itemID: dune.id, mediaType: "movie", title: dune.name,
                                    background: "movie-art", updatedAt: Date(timeIntervalSince1970: 100))
        var latest = old
        latest.id = "2"
        latest.updatedAt = Date(timeIntervalSince1970: 200)
        latest.background = "new-art"
        let recent = SearchProjection.recent(entries: [old, latest], saved: [dune], enabled: true)
        XCTAssertEqual(recent.count, 1)
        XCTAssertEqual(recent.first?.year, dune.year)
        XCTAssertEqual(recent.first?.background, "new-art")
        XCTAssertTrue(SearchProjection.recent(entries: [latest], saved: [dune], enabled: false).isEmpty)
    }

    func testStatusPrioritiesAndRemotePercentage() {
        let progress = PlayProgress(minutesLeft: 95, fraction: 0.43)
        let state = SearchListModel.status(for: dune, progress: progress, watched: true)
        XCTAssertEqual(state.text, "1h 35m left")
        XCTAssertFalse(state.watched)
        XCTAssertEqual(SearchListModel.status(for: dune, progress: PlayProgress(fraction: 0.3), watched: false).text, "30%")
        let next = PlayProgress(lastEpisodeFinished: true, nextSeason: 2, nextEpisode: 3)
        XCTAssertEqual(SearchListModel.status(for: show, progress: next, watched: true).text, "S2 E3 next")
        XCTAssertEqual(SearchListModel.status(for: dune, progress: PlayProgress(), watched: true).text, "Watched")
    }

    func testKeyboardBoundariesAndWrapping() {
        XCTAssertNil(SearchListModel.step(from: 0, by: -1, count: 3))
        XCTAssertEqual(SearchListModel.step(from: 2, by: 1, count: 3), 2)
        XCTAssertEqual(SearchListModel.step(from: nil, by: 1, count: 3), 0)
        XCTAssertNil(SearchListModel.step(from: nil, by: 1, count: 0))
        let order: [SearchScope] = [.all, .type("movie"), .people, .language("ta")]
        XCTAssertEqual(SearchListModel.nextScope(.all, in: order, forward: false), .language("ta"))
        XCTAssertEqual(SearchListModel.nextScope(.language("ta"), in: order, forward: true), .all)
    }

    func testCachedCreditsRespectConfiguredModulesAndExactMediaIdentity() async {
        let settings = EnrichmentSettings(tmdbAPIKey: "fixture", tmdbModules: [.credits, .details])
        let cache = SearchFactCache(settings: settings) { key in
            guard key == "tmdb:v1:movie/438631?append_to_response=credits,release_dates,external_ids&language=en-US" else {
                return nil
            }
            return Data(#"{"id":438631,"runtime":155,"original_language":"en","credits":{"crew":[{"id":137427,"name":"Denis Villeneuve","job":"Director"},{"id":947,"name":"Hans Zimmer","job":"Original Music Composer"}]}}"#.utf8)
        }
        let facts = await cache.read(query: "dune", items: [dune, show], sections: [])
        XCTAssertEqual(facts.count, 1)
        XCTAssertEqual(facts[SearchFactsLogic.key(dune)]?.director, director.name)
        XCTAssertEqual(facts[SearchFactsLogic.key(dune)]?.music, "Hans Zimmer")
        XCTAssertEqual(facts[SearchFactsLogic.key(dune)]?.runtimeMinutes, 155)
        var disabled = settings
        disabled.tmdbEnabled = false
        let disabledCache = SearchFactCache(settings: disabled) { _ in
            XCTFail("Disabled provider cache was accessed")
            return nil
        }
        let disabledFacts = await disabledCache.read(query: "dune", items: [dune], sections: [])
        XCTAssertTrue(disabledFacts.isEmpty)
    }

    func testAddonFactsComeFromTheExistingPageWithoutSendingAnotherQuery() async {
        let section = DiscoverSearchSection(id: "movie:films", title: "Films", addonName: "Fixture",
                                            type: "movie", catalogID: "films", manifestURL: "https://example.invalid/manifest.json",
                                            items: [dune])
        let cache = SearchFactCache(settings: EnrichmentSettings()) { key in
            guard key == "https://example.invalid/catalog/movie/films/search=dune.json" else { return nil }
            return Data(#"{"metas":[{"id":"tmdb:438631","type":"movie","originalLanguage":"English","director":["Denis Villeneuve"]}]}"#.utf8)
        }
        let result = await cache.read(query: "dune", items: [dune], sections: [section])
        XCTAssertEqual(result[SearchFactsLogic.key(dune)]?.director, director.name)
        XCTAssertEqual(result[SearchFactsLogic.key(dune)]?.languageCode, "en")
    }
}
