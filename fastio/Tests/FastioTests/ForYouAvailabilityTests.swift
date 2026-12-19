import FastioRecs
import FastioRecsBridge
import Foundation
import XCTest
@testable import Fastio

final class ForYouAvailabilityTests: XCTestCase {
    private let first = String(repeating: "a", count: 40)
    private let second = String(repeating: "b", count: 40)
    private let owner = UUID()
    private let now = Date(timeIntervalSince1970: 1_760_000_000)
    private let remux = "Fixture.2025.2160p.UHDREMUX.mkv"
    private let ordinary = "Fixture.2025.2160p.DV.WEB-DL.mkv"

    private func target(id: String = "tmdb:41", type: MediaType = .movie, video: Video? = nil) -> DetailSourceTarget {
        DetailSourceTarget(item: MediaItem(id: id, type: type, name: "Fixture"), video: video, profile: owner)
    }

    private func row(_ hash: String, _ file: String, label: String = "[TB+] IMAX REMUX",
                     advertised: Bool = true, url: String? = nil) -> ScoredStream {
        var hints = BehaviorHints()
        hints.cached = advertised
        hints.filename = file
        let stream = Stream(url: url, infoHash: hash, fileIdx: 0, name: label, title: remux,
                            description: "IMAX offer", behaviorHints: hints)
        return ScoredStream(stream: stream, addonName: "Private Provider", addonLogo: nil)
    }

    func testCachedOrdinaryAndUncachedPremiumNeverCombine() throws {
        var observations = ForYouAvailability()
        let rows = [row(first, ordinary), row(second, remux)]
        let result = try XCTUnwrap(observations.observe(for: target(), streams: rows,
            verified: [first: true, second: false], complete: true, at: now))
        XCTAssertEqual(result.event.cached, true)
        XCTAssertEqual(result.event.premium, false)
        let gone = try XCTUnwrap(observations.observe(for: target(), streams: rows,
            verified: [first: false, second: false], complete: true, at: now.addingTimeInterval(1)))
        XCTAssertEqual(gone.event.cached, false)
        XCTAssertEqual(gone.event.premium, false)
    }

    func testSameVerifiedPlayableCopyProducesOnlyTitleFacts() throws {
        for file in [remux, "Fixture.2025.IMAX.1080p.mkv", "Fixture.2160p.IMAX-Enhanced.mp4"] {
            var observations = ForYouAvailability()
            let rows = [row(first.uppercased(), file, advertised: false)]
            let proof = try XCTUnwrap(observations.observe(for: target(id: "imdb:tt0000041"), streams: rows,
                verified: [first: true], complete: false, at: now))
            XCTAssertEqual(proof.media.imdb, "tt0000041")
            XCTAssertEqual(proof.event.profile, owner.uuidString.lowercased())
            XCTAssertEqual(proof.event.signal, .availability)
            XCTAssertEqual(proof.event.source, .app)
            XCTAssertEqual(proof.event.date, now)
            XCTAssertEqual(proof.event.cached, true)
            XCTAssertEqual(proof.event.premium, true)
            XCTAssertNil(proof.event.text)
            XCTAssertNil(proof.event.tags)
            let encoded = String(decoding: try JSONEncoder().encode(proof), as: UTF8.self)
            for privateValue in [first, first.uppercased(), file, "Private Provider", "IMAX offer", remux] {
                XCTAssertFalse(encoded.contains(privateValue))
            }
        }
    }

    func testUnsupportedRoutesAndUnverifiedClaimsDoNotCreateEvidence() {
        var observations = ForYouAvailability()
        let rows = [row(first, remux)]
        let facts = [first: true]
        let movie = MediaItem(id: "tmdb:41", type: .movie, name: "Fixture")
        let invalid = [target(type: .series), target(type: .channel), target(id: "title:41"),
                       target(video: Video(id: "tmdb:41:1:2")),
                       DetailSourceTarget(item: movie, video: nil, profile: nil)]
        for request in invalid {
            XCTAssertNil(observations.observe(for: request, streams: rows, verified: facts, complete: true, at: now))
        }
        for unsupported in [row(first, remux, label: "[TB⏳]"), row(first, remux, label: "[❌]"),
                            row(first, remux, url: "https://example.invalid/other"), row("bad", remux)] {
            XCTAssertNil(observations.observe(for: target(), streams: [unsupported],
                                             verified: facts, complete: true, at: now))
        }
        XCTAssertNil(observations.observe(for: target(), streams: rows, verified: [:], complete: true, at: now))
        XCTAssertNil(observations.observe(for: target(), streams: rows, verified: [second: true], complete: true, at: now))
    }

    func testLabelsFoldersNegationsAndNonMovieFilesDoNotQualify() {
        for file in [ordinary, "IMAX.Space.2025.1080p.mkv", "Fixture.2025.Non-IMAX.mkv",
                     "Fixture.No.REMUX.mkv", "REMUX/\(ordinary)", "Sample/\(remux)",
                     "Fixture.S01E02.REMUX.mkv", "Fixture.2025.IMAX.zip"] {
            var observations = ForYouAvailability()
            let result = observations.observe(for: target(), streams: [row(first, file)],
                                              verified: [first: true], complete: true, at: now)
            XCTAssertNotEqual(result?.event.premium, true, file)
        }
    }

    func testRefreshCoalescesPerProfileAndCompleteLossIsImmediate() throws {
        var observations = ForYouAvailability()
        let rows = [row(first, remux)]
        let facts = [first: true]
        let other = DetailSourceTarget(item: MediaItem(id: "tmdb:41", type: .movie, name: "Fixture"),
                                       video: nil, profile: UUID())
        let later = now.addingTimeInterval(1)
        XCTAssertNotNil(observations.observe(for: target(), streams: rows, verified: facts, complete: true, at: now))
        XCTAssertNil(observations.observe(for: target(), streams: rows, verified: facts, complete: true, at: later))
        XCTAssertNotNil(observations.observe(for: other, streams: rows, verified: facts, complete: true, at: later))
        XCTAssertNil(observations.observe(for: target(), streams: rows, verified: [first: false], complete: false, at: later))
        XCTAssertNil(observations.observe(for: target(), streams: rows + [row(second, remux)],
                                         verified: [first: false], complete: true, at: later))
        let lost = try XCTUnwrap(observations.observe(for: target(), streams: rows,
            verified: [first: false], complete: true, at: later))
        XCTAssertEqual(lost.event.premium, false)
        XCTAssertEqual(lost.event.cached, false)
        XCTAssertNil(observations.observe(for: target(), streams: rows, verified: facts, complete: true, at: now))
        let returned = later.addingTimeInterval(1)
        XCTAssertNotNil(observations.observe(for: target(), streams: rows, verified: facts, complete: true, at: returned))
        let renewed = returned.addingTimeInterval(CacheKind.checkCached.ttl)
        XCTAssertNotNil(observations.observe(for: target(), streams: rows, verified: facts, complete: true, at: renewed))
    }

    func testTruncationCannotRevokeOrPromoteAnUninspectedCopy() {
        var observations = ForYouAvailability()
        let rows = Array(repeating: row(first, ordinary), count: ForYouAvailability.streamLimit) + [row(second, remux)]
        XCTAssertNil(observations.observe(for: target(), streams: rows, verified: [first: true, second: true],
                                         complete: true, at: now))
    }

    func testMappedLossSurvivesReloadAndOnlyWithdrawsThatProfilesPremiumSlot() throws {
        var observations = ForYouAvailability()
        let premium = RecsPage.Card(id: TitleID(.movie, 41), name: "Film", poster: "/fixture.jpg",
            backdrop: nil, template: "premium-home", premiumUntil: now.addingTimeInterval(900))
        let hero = RecsPage.Card(id: TitleID(.tv, 41), name: "Show", poster: "/other.jpg", backdrop: nil, era: .current)
        let page = RecsPage(hero: hero, rows: [], spotlight: nil, premium: premium)
        let rows = [row(first, remux)]
        let ids = ["movie:tt0000041": 41, "tv:tt0000041": 99]
        let lost = try XCTUnwrap(observations.observe(for: target(id: "tt0000041"), streams: rows,
            verified: [first: false], complete: true, at: now, resolvedIDs: ids))
        XCTAssertEqual(lost.media.directID, 41)
        let key = owner.uuidString.lowercased()
        let filtered = try XCTUnwrap(observations.visiblePage(page, profile: key))
        XCTAssertNil(filtered.premium)
        XCTAssertEqual(filtered.hero, hero)
        XCTAssertEqual(observations.visiblePage(page, profile: UUID().uuidString.lowercased()), page)
        XCTAssertNil(observations.visiblePage(RecsPage(hero: nil, rows: [], spotlight: nil, premium: premium), profile: key))
        XCTAssertNotNil(observations.observe(for: target(), streams: rows, verified: [first: true],
                                             complete: true, at: now.addingTimeInterval(1)))
        XCTAssertEqual(observations.visiblePage(page, profile: key), page)
    }
}
