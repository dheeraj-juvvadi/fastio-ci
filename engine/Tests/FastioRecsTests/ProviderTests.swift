import Foundation
import Testing
@testable import FastioRecs

@Test func letterboxdDiaryAndPosterCarryDateRatingAndRewatch() throws {
    let html = """
        <tr class="diary-entry-row" data-viewing-date="2026-03-15">
        <td><div data-item-link="/film/comfort/" data-film-name="Comfort (2020)" data-tmdb-id="991"></div></td>
        <td><span class="rating rated-9"></span></td><td><i class="icon-rewatch"></i></td></tr>
        """
    let entry = try #require(Letterboxd.diary(html).first)
    #expect(entry.id == TitleID(.movie, 991))
    #expect(entry.name == "Comfort")
    #expect(entry.year == 2020)
    #expect(entry.rating == 4.5)
    #expect(entry.watched == parseDate("2026-03-15"))
    #expect(entry.rewatch)
}

@Test func letterboxdTasteTwinsAgreeOnBothEndsOfTheScale() {
    let a = TitleID(.movie, 11)
    let b = TitleID(.movie, 12)
    let c = TitleID(.movie, 13)
    let ratings = [a: 5.0, b: 1, c: 4]
    let twin = Letterboxd.agreement(ratings, [a: 4.5, b: 0.5, c: 3.5])
    let reverse = Letterboxd.agreement(ratings, [a: 1, b: 5, c: 2])
    #expect(twin.overlap == 3)
    #expect(twin.score > 0.35)
    #expect(reverse.score < 0)
}

@Test func moctaleImportsOwnStructuredRowsAndMapsVerdicts() throws {
    let importer = VisibleMoctaleImport()
    let page = """
        <div data-own-rating="true" data-title="Warm &amp; Bright" data-language="ml" data-year="2026"
            data-verdict="Go for it" data-date="2026-08-31" data-review="Good"></div>
        <div data-own-rating="false" data-title="Another User's Film" data-language="en" data-year="2025"
            data-verdict="Perfection"></div>
        <div data-own-rating="true" data-title="Unknown verdict" data-language="en" data-year="2025"
            data-verdict="Unknown"></div>
        """
    let rows = importer.ratings(in: page)
    let first = try #require(rows.first)
    #expect(rows.count == 1)
    #expect(first.title == "Warm & Bright")
    #expect(first.language == "ml")
    #expect(first.date == parseDate("2026-08-31"))
    #expect(importer.rating(for: first.verdict) == 4)
    #expect(importer.rating(for: "Timepass") == 2.5)
    #expect(importer.rating(for: "Skip") == 1)
    #expect(importer.rating(for: "Perfection") == 5)
}

@Test @MainActor func moctaleDoesNotOpenWithoutPresentUser() {
    #expect(throws: RecsError.self) { try VisibleMoctaleImport().openOwnRatingsWithPresentUser(confirmed: false) }
}

private struct MusicFixture: MusicSignalSource {
    let signalsForTest: [MusicSignal]
    func signals() async throws -> [MusicSignal] { signalsForTest }
}

@Test func optionalMusicFixtureBoostsComposerAndMatchingNewAlbum() async throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let movie = TitleID(.movie, 10)
    var title = Title(id: movie, name: "The Film", language: "en")
    title.credits = [Credit(id: 555, name: "Example Composer", role: .composer)]
    let fixture = MusicFixture(signalsForTest: [
        MusicSignal(artist: "Example Composer", album: "The Film (Original Soundtrack)", plays: 44, lastPlayed: now,
                    albumRelease: now.addingTimeInterval(-8 * 86_400))
    ])
    let signals = try await fixture.signals()
    let taste = MusicAffinity(signals).fit(title, now: now)
    #expect(taste.affinity > 0)
    #expect(taste.timing > 0)
    title.credits[0].role = .cast
    #expect(MusicAffinity(signals).fit(title, now: now).affinity == 0)
    #expect(try await LibraryMusicSource().signals().isEmpty)
}

@Test func letterboxdCurrentDiaryMarkupDoesNotTreatOffStatusAsARewatch() throws {
    let html = """
        <tr class="diary-entry-row viewing-poster-container">
        <td><a href="/someone/diary/films/for/2025/03/15/">15</a></td>
        <td><div data-item-name="Comfort" data-item-full-display-name="Comfort (2016)" data-item-link="/film/comfort/"></div></td>
        <td><input class="rateit-field diary-rating-1" type="range" min="0" max="10" step="1" value="4" /></td>
        <td class="col-rewatch js-td-rewatch icon-status-off"><span class="has-icon icon-rewatch icon-16"></span></td>
        </tr>
        """
    let row = try #require(Letterboxd.diary(html).first)
    #expect(row.rating == 2)
    #expect(row.year == 2016)
    #expect(!row.rewatch)
}

@Test func torboxReleaseNamesHandleIndexerPrefixesAndWrittenSeasons() throws {
    let release = try #require(ReleaseName("www.example.com - [Team] Example Show (2024) Season 02 2160p WEB-DL DV"))
    #expect(release.title == "Example Show")
    #expect(release.season == 2)
    #expect(release.year == 2024)
    #expect(release.premium)
}

@Test func letterboxdPublicQualityRequiresBothAggregateValueAndVoteCount() throws {
    let body = #"<script type="application/ld+json">{"aggregateRating":{"ratingValue":4.2,"ratingCount":4500}}</script>"#
    let rating = try #require(Letterboxd.publicQuality(body))
    #expect(rating.vote == 4.2)
    #expect(rating.votes == 4_500)
    #expect(Letterboxd.publicQuality(#"{"aggregateRating":{"ratingValue":4.5}}"#) == nil)
}
