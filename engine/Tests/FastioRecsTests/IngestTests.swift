import Foundation
import Testing
@testable import FastioRecs

@Test func releaseNamePreservesYearEpisodeAndPremium() {
    let release = ReleaseName("The.Example.2024.S02E03.2160p.UHD.BluRay.REMUX")
    #expect(release?.title == "The Example")
    #expect(release?.year == 2024)
    #expect(release?.season == 2)
    #expect(release?.episode == 3)
    #expect(release?.premium == true)
}

@Test func releaseNameDropsArchivesHashesAndGames() {
    #expect(ReleaseName("abc0123456789abc0123456789abc0123456789") == nil)
    #expect(ReleaseName("Example.2025.1080p.rar") == nil)
    #expect(ReleaseName("Example 2025 [FitGirl Repack]") == nil)
}

@Test func csvParsesQuotedCommasAndMultilineReviews() {
    let rows = Letterboxd.parseCSV("A,B\r\nfilm,\"a, b\nwith \"\"quotes\"\"\"\r\n")
    #expect(rows == [["A", "B"], ["film", "a, b\nwith \"quotes\""]])
}

@Test func currentHistoryMakesZeroAndPartialProgressKnownToTheLiveEngine() async throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent("fastio-recs-history-\(UUID())")
    defer { try? files.removeItem(at: root) }
    let history = root.appendingPathComponent("history", isDirectory: true)
    try files.createDirectory(at: history, withIntermediateDirectories: true)
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    let stamp = now.addingTimeInterval(-86_400).formatted(.iso8601)
    let rows: [[String: Any]] = [
        ["id": "zero", "itemID": "tmdb:1", "updatedAt": stamp, "positionSeconds": 0, "durationSeconds": 120],
        ["id": "partial", "itemID": "tmdb:2", "updatedAt": stamp, "positionSeconds": 45, "durationSeconds": 120],
        ["id": "finished", "itemID": "tmdb:3", "updatedAt": stamp, "watched": true],
    ]
    try JSONSerialization.data(withJSONObject: rows).write(to: history.appendingPathComponent("fixture.json"))

    let store = try RecsStore(at: root.appendingPathComponent("recs.sqlite"))
    var titles = (1...35).map { id in
        var title = Title(id: TitleID(.movie, id), name: "Fixture \(id)", language: "en")
        title.release = now.addingTimeInterval(-864_000)
        title.vote = 8
        title.votes = 200
        return title
    }
    titles[32].certification = "TV-Y"
    titles[33].name = "Fixture Holiday Special"
    titles[34].vote = 3
    titles[34].votes = 4
    try await store.save(titles: titles)
    let pipeline = DataPipeline(store: store, cache: root.appendingPathComponent("providers"),
                                tmdbKey: root.appendingPathComponent("disabled"), nightlyBudget: 0)
    let ingest = try await pipeline.ingest(directory: root, personalProfile: nil)
    #expect(ingest.profiles["fixture"] == 3)
    let snapshot = try await store.rankingSnapshot(profile: "fixture")
    #expect(snapshot.events.contains { $0.title == titles[0].id && $0.signal == .progress && $0.value == 0 })
    #expect(snapshot.events.contains { $0.title == titles[1].id && $0.signal == .progress && $0.value == 0.375 })
    let output = try #require(try await RecommendationEngine(store: store, profile: "fixture").run(now: now))
    let known = Set(titles.prefix(3).map(\.id))
    let editorialExclusions = Set(titles.suffix(3).map(\.id))
    let recommendationRows = output.page.rows.filter { $0.template != "continue" }
    let top = try #require(recommendationRows.first { $0.template == "top" })
    #expect(top.titles.count == 20)
    #expect(Set(output.ranked.map { $0.title.id }).isDisjoint(with: known))
    #expect(Set(recommendationRows.flatMap(\.titles)).isDisjoint(with: known))
    #expect(output.page.hero.map { !known.contains($0) } == true)
    #expect(Set(output.ranked.map { $0.title.id }).isDisjoint(with: editorialExclusions))
    #expect(Set(recommendationRows.flatMap(\.titles)).isDisjoint(with: editorialExclusions))
    #expect(output.page.hero.map { !editorialExclusions.contains($0) } == true)
    #expect(Set(output.page.spotlights.map(\.title)).isDisjoint(with: known.union(editorialExclusions)))
}
