import XCTest
@testable import Fastio

final class PersonCreditsAndRegexTests: XCTestCase {
    func testPopularityAndReleaseDatesAcrossMovieAndSeriesCredits() throws {
        let text = #"[{"id":1,"media_type":"movie","title":"Today","release_date":"2026-12-01","popularity":10},{"id":1,"media_type":"tv","name":"Soon","first_air_date":"2027-01-01","popularity":20},{"id":1,"media_type":"movie","title":"Duplicate"},{"id":3,"media_type":"movie","title":"Undated","popularity":30}]"#
        let rows = try JSONDecoder().decode([TMDBResult].self, from: Data(text.utf8))
        let sections = PersonCreditOrder.sections(rows, today: "2026-12-01")
        XCTAssertEqual(sections[.popular]?.map(\.name), ["Undated", "Soon", "Today"])
        XCTAssertEqual(sections[.latest]?.map(\.name), ["Today"])
        XCTAssertEqual(sections[.upcoming]?.map(\.type), [.series])
    }

    func testMixedExternalRatingsAndPerProfileOverrides() throws {
        let text = #"{"ratings":[{"source":"imdb","value":8.5},{"source":"popcorn","value":94},{"source":"tomatoesaudience","value":88},{"source":"letterboxd","value":80,"score":80},{"source":"mal","value":12},{"source":"new","value":10}]}"#
        let results = try TitleRating.decode(Data(text.utf8))
        XCTAssertEqual(results.map(\.source), [.imdb, .audience, .letterboxd])
        XCTAssertEqual(results.map(\.value), [8.5, 94, 4])
        XCTAssertTrue(try TitleRating.decode(Data("{}".utf8)).isEmpty)
        var a = MetaScreenSettings()
        let b = MetaScreenSettings()
        let legacy = EnrichmentSettings(mdblistEnabled: true, ratingSources: ["imdb", "tmdb"])
        a.externalRatingsEnabled = false
        a.externalRatingSources = []
        XCTAssertFalse(a.usesExternalRatings(legacy))
        XCTAssertEqual(a.ratingProviders(legacy), [])
        XCTAssertTrue(b.usesExternalRatings(legacy))
        XCTAssertEqual(b.ratingProviders(legacy), [.imdb, .tmdb])
        let saved = try JSONDecoder().decode(MetaScreenSettings.self, from: JSONEncoder().encode(a))
        XCTAssertEqual(saved.externalRatingSources, [])
        XCTAssertEqual(saved.externalRatingsEnabled, false)
    }

    func testChangingVideoSizingRestoresAllPreviousModeProperties() throws {
        var options = VideoSizing.stretch.playerProperties
        options.merge(VideoSizing.zoom.playerProperties) { _, value in value }
        XCTAssertEqual(options["keepaspect"], "yes")
        XCTAssertEqual(pow(2, Double(options["video-zoom"]!)!), 1.25, accuracy: 0.00001)
        options.merge(VideoSizing.fill.playerProperties) { _, value in value }
        XCTAssertEqual(options["panscan"], "1")
        XCTAssertEqual(options["video-zoom"], "0")
        options.merge(VideoSizing.fit.playerProperties) { _, value in value }
        XCTAssertEqual(options["panscan"], "0")
        XCTAssertEqual(try JSONDecoder().decode(PlaybackSettings.self, from: Data("{}".utf8)).videoSizing, .fit)
    }

    func testAllRegexPresetsUseTheEditableAutoplayExpression() throws {
        var settings = StreamSelectionSettings()
        XCTAssertEqual(Set(StreamRegexPreset.all.map(\.id)).count, 13)
        for preset in StreamRegexPreset.all {
            settings.autoplayRegex = preset.pattern
            XCTAssertTrue(settings.regexIsValid, preset.title)
        }
        let pattern = try XCTUnwrap(StreamRegexPreset.all.first { $0.title == "Exclude camera recordings" })
        let regex = try NSRegularExpression(pattern: pattern.pattern, options: .caseInsensitive)
        for (input, expected) in [("Title 1080p WEB-DL", true), ("Title HDCAM", false)] {
            XCTAssertEqual(regex.firstMatch(in: input, range: NSRange(input.startIndex..., in: input)) != nil, expected)
        }
    }
}
