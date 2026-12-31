import Dispatch
import Foundation
import XCTest
import os
@testable import Fastio

@MainActor
final class Wave10ScoringAndSearchTests: XCTestCase {
    private func row(_ stream: Fastio.Stream, provider: String = "Addon", order: Int = 0) -> ScoredStream {
        ScoredStream(stream: stream, addonName: provider, addonLogo: nil, sourceOrder: order)
    }

    func testScoreAndContributionsAgreeForEveryPreferenceCombination() {
        var cached = BehaviorHints()
        cached.cached = true
        cached.filename = "Film.2160p.REMUX.DV.HDR10+.TrueHD.Atmos.DTS-X.x265"
        let streams: [Fastio.Stream] = [
            .init(behaviorHints: cached),
            .init(name: "[TB+] 1080p", title: "Web-DL DoVi HDR10 SDR HEVC", description: "DDP5.1 DTS-HD MA"),
            .init(title: "720p WEB.Rip SDR DD+ H265"),
            .init(title: "4k BLU-RAY HDR10PLUS EAC3 DTS.X"),
            .init(title: "1080p BDRip TRUE-HD DTS.HD.MA"),
            .init(title: "FHD webdl telecine DTS DDP7"),
            .init(title: "CAM 480p Atmos"),
            .init()
        ]
        let weights: [[String: Int]?] = [
            nil, [:],
            ["2160p Remux": Int.max, "Dolby Vision": -600, "HDR10+": 0, "HDR": 500,
             "SDR": 15, "Camera / theatrical capture": Int.min, "Atmos": -5, "Confirmed cached": 0]
        ]
        var profile = StreamScoreProfile()
        for picture in StreamPicturePreference.allCases {
            profile.picture = picture
            for range in StreamRangePreference.allCases {
                profile.dynamicRange = range
                for theater in [false, true] {
                    profile.theaterAudio = theater
                    for cache in StreamCachePreference.allCases {
                        profile.cache = cache
                        for overrides in weights {
                            profile.overrides = overrides
                            for stream in streams {
                                let parts = profile.contributions(for: stream)
                                XCTAssertEqual(profile.total(for: stream), parts.reduce(0) { $0 + $1.points },
                                               "\(profile) — \(stream.hintText)")
                                XCTAssertFalse(parts.contains { $0.points == 0 })
                            }
                        }
                    }
                }
            }
        }
    }

    func testHDRWinnerUsesClampedWeightsStableTiesAndNoSDRFallback() {
        let stream = Fastio.Stream(title: "2160p REMUX Dolby Vision HDR10+ HDR SDR")
        var profile = StreamScoreProfile()
        func check(_ weights: [String: Int], _ expected: [StreamScoreContribution]) {
            profile.overrides = weights
            XCTAssertEqual(profile.contributions(for: stream), expected)
            XCTAssertEqual(profile.total(for: stream), expected.reduce(0) { $0 + $1.points })
        }
        check(["2160p Remux": Int.min, "Dolby Vision": Int.max, "HDR10+": 10_001, "HDR": 10_000],
              [.init(label: "2160p Remux", points: -10_000), .init(label: "Dolby Vision", points: 10_000)])
        check(["2160p Remux": 0, "Dolby Vision": -3, "HDR10+": -1, "HDR": -2],
              [.init(label: "HDR10+", points: -1)])
        check(["2160p Remux": 0, "Dolby Vision": 10, "HDR10+": 20, "HDR": 30],
              [.init(label: "HDR", points: 30)])
        profile.dynamicRange = .preferSDR
        check(["2160p Remux": 0, "HDR": -1, "SDR": 1_000], [])
        XCTAssertEqual(profile.total(for: .init(title: "SDR")), 1_000)
    }

    func testReleaseWeightsQualityAliasesAndPriorityMatchTheTitleParser() throws {
        let tables: [(StreamPicturePreference, [[Int]])] = [
            (.balanced, [[350, 900, 800, 700], [775, 600, 500, 400], [300, 200, 150, 100]]),
            (.fidelity, [[900, 800, 700, 600], [675, 500, 400, 300], [200, 150, 100, 50]]),
            (.compact, [[0, 50, 100, 150], [200, 700, 800, 900], [300, 600, 500, 400]])
        ]
        var profile = StreamScoreProfile()
        for (picture, table) in tables {
            profile.picture = picture
            for (i, quality) in ["UHD", "FHD", "720p"].enumerated() {
                for (j, release) in ["REMUX BluRay WebDL", "BDRip WEBRip", "web.dl webrip", "Web-Rip"].enumerated() {
                    XCTAssertEqual(profile.total(for: .init(title: "\(quality) \(release)")), table[i][j])
                }
            }
        }
        for title in ["4k 1440p", "4K", "SD 720p FHD 1440p", "1080p 720p", "SD 720p", "480p", "sd", "ts", "cam"] {
            let stream = Fastio.Stream(title: "\(title) REMUX")
            let quality = try XCTUnwrap(stream.quality)
            profile.overrides = ["\(quality) Remux": 9, "Camera / theatrical capture": 0]
            XCTAssertEqual(profile.contributions(for: stream), [.init(label: "\(quality) Remux", points: 9)])
        }
    }

    func testCacheBadgesAndOverridesRespectAvailability() {
        var profile = StreamScoreProfile()
        let cached = Fastio.Stream(name: "  [TB+] Example")
        profile.cache = .none
        XCTAssertEqual(profile.total(for: cached), 0)
        profile.overrides = ["Confirmed cached": 55]
        XCTAssertEqual(profile.total(for: cached), 55)
        var hints = BehaviorHints()
        hints.cached = true
        XCTAssertEqual(profile.total(for: .init(name: "[TB⏳] Pending", behaviorHints: hints)), 0)
        profile.overrides = nil
        profile.cache = .strong
        XCTAssertEqual(profile.total(for: cached), 100)
    }

    func testHintBoundariesAndCompoundAudioTags() {
        var filename = BehaviorHints()
        filename.filename = "MA DD+ x265"
        let stream = Fastio.Stream(name: "[TB+] Café 1080p WeB", title: "DL Dolby",
                                   description: "Vision True-HD DTS-HD", behaviorHints: filename)
        let profile = StreamScoreProfile()
        XCTAssertEqual(profile.contributions(for: stream), [
            .init(label: "1080p WEB-DL", points: 500), .init(label: "Dolby Vision", points: 25),
            .init(label: "TrueHD", points: 8), .init(label: "DTS-HD MA", points: 6),
            .init(label: "Dolby Digital Plus", points: 3), .init(label: "HEVC", points: 10),
            .init(label: "Confirmed cached", points: 50)
        ])
        XCTAssertEqual(profile.total(for: .init(title: "1080p ExtraLongPrefixWEB-DLWithLongSuffix DTS-HD.MA DTS:X")), 510)
        XCTAssertEqual(profile.total(for: .init(title: "1080p WEB--DL Dolby-Vision Camera πHEVC DDP2")), 0)
        XCTAssertEqual(profile.total(for: .init(name: "1080p WEB", title: "", description: "DL")), 0)
        for camera in ["CAM", "HDCAM", "CAMRIP", "HDTS", "TELESYNC", "TELECINE"] {
            XCTAssertEqual(profile.total(for: .init(title: camera)), -3_000)
        }
        for audio in ["EAC3", "DDP", "DDP5", "DDP7", "DD+"] {
            XCTAssertEqual(profile.total(for: .init(title: audio)), 3)
        }
        for codec in ["HEVC", "H265", "x265"] {
            XCTAssertEqual(profile.total(for: .init(title: codec)), 10)
        }
    }

    func testIdentityPreservesExactUTF8BytesAndBranchPrecedence() throws {
        func check(_ row: ScoredStream, _ expected: String, line: UInt = #line) {
            XCTAssertTrue(row.id.utf8.elementsEqual(expected.utf8), "\(row.id) != \(expected)", line: line)
        }
        var hints = BehaviorHints()
        hints.fileIdx = 7
        hints.videoSize = 1_234_567_890
        hints.filename = "🎬.mkv"
        let hash = Fastio.Stream(url: "https://a.invalid", infoHash: "AbCDEF", fileIdx: 12, behaviorHints: hints)
        check(row(hash, provider: "Café|🎬"), "10:Café|🎬|6:abcdef|2:12|10:1234567890")
        check(row(.init(infoHash: "ABC")), "5:Addon|3:abc|1:-|1:-")
        check(row(.init(infoHash: "abc", fileIdx: 0)), "5:Addon|3:abc|1:0|1:-")
        check(row(.init(infoHash: "İ")), "5:Addon|3:i\u{307}|1:-|1:-")
        var direct = row(.init(url: "https://a.invalid/雪|x", infoHash: "", externalUrl: "ignored", behaviorHints: hints))
        direct.addonBase = "Other"
        direct.addonID = try XCTUnwrap(UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF"))
        check(direct, "36:01234567-89AB-CDEF-0123-456789ABCDEF|23:https://a.invalid/雪|x")
        var external = row(.init(externalUrl: "https://b.invalid/é", behaviorHints: hints))
        external.addonBase = "外"
        check(external, "3:外|20:https://b.invalid/é")
        hints.videoSize = 90
        check(row(.init(fileIdx: -1, name: "Å", title: "海|x", behaviorHints: hints), provider: "外"),
              "3:外|8:Å|海|x|1:7|2:90|8:🎬.mkv")
        check(row(.init(ytId: "é", title: "2.5 GB")), "5:Addon|5:yt:é|1:-|10:2500000000|0:")
        check(row(.init(), provider: ""), "0:|1:||1:-|1:-|0:")
    }

    func testRankabilityMatchesURLParsingAndTiesKeepSourceOrder() {
        for raw in ["HTTP://a.invalid", "hTTps:relative", "FiLe:///media.mkv", "MAGNET:?x=1",
                    "https://[broken", "ftp://a.invalid", "httpsx:wrong", "relative", ""] {
            let parsed = URL(string: raw)?.scheme?.lowercased() ?? ""
            XCTAssertEqual(row(.init(url: raw)).canRankForPlayback, ["http", "https", "file", "magnet"].contains(parsed), raw)
        }
        let manual = row(.init(externalUrl: "https://a.invalid", title: "2160p BluRay"), order: 0)
        let first = row(.init(infoHash: "ABC", title: "1080p webdl"), order: 1)
        let second = row(.init(url: "https://a.invalid", title: "1080p webdl"), order: 2)
        XCTAssertEqual(StreamScoreProfile().ranked([manual, second, first]), [first, second, manual])
        XCTAssertTrue(StreamOrdering.sorted([]).isEmpty)
        XCTAssertEqual(StreamOrdering.sorted([manual]), [manual])
    }

    private func withSearchFiles(_ body: @MainActor (URL, UserDefaults) async throws -> Void) async throws {
        let suite = "com.fastio.tests.search.\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        try await body(directory, defaults)
    }

    func testSearchHistoryNormalizesRemovesClearsAndRestores() async throws {
        try await withSearchFiles { directory, defaults in
            let store = SearchHistoryStore(profileID: nil, directory: directory, defaults: defaults)
            store.record("   \n")
            XCTAssertTrue(store.recent.isEmpty)
            store.record("   Café \n")
            store.record("Second")
            store.record("CAFÉ")
            XCTAssertEqual(store.visible, ["CAFÉ", "Second"])
            store.remove("second")
            XCTAssertEqual(store.recent, ["CAFÉ", "Second"])
            store.remove("Second")
            store.clear()
            XCTAssertTrue(store.recent.isEmpty)
            XCTAssertTrue(store.canUndoClear)
            store.record("New")
            store.undoClear()
            XCTAssertEqual(store.recent, ["New", "CAFÉ"])
            XCTAssertFalse(store.canUndoClear)
            store.enabled = false
            store.record("Ignored")
            XCTAssertTrue(store.visible.isEmpty)
            XCTAssertEqual(store.recent, ["New", "CAFÉ"])
            store.enabled = true
            for i in 1...12 { store.record("Item \(i)") }
            let expected = (3...12).reversed().map { "Item \($0)" }
            XCTAssertEqual(store.recent, expected)
            await store.flushForTests()
            let reloaded = SearchHistoryStore(profileID: nil, directory: directory, defaults: defaults)
            XCTAssertEqual(reloaded.recent, expected)
        }
    }

    func testSearchHistoryCoalescesChangesDuringAnOffMainWrite() async throws {
        try await withSearchFiles { directory, defaults in
            let started = expectation(description: "First write started")
            let release = DispatchSemaphore(value: 0)
            let writes = OSAllocatedUnfairLock(initialState: [[String]]())
            let store = SearchHistoryStore(profileID: UUID(), directory: directory, defaults: defaults) { _, values in
                XCTAssertFalse(Thread.isMainThread)
                let first = writes.withLock { records in
                    records.append(values)
                    return records.count == 1
                }
                if first {
                    started.fulfill()
                    XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
                }
            }
            store.record("One")
            store.record("Two")
            await fulfillment(of: [started], timeout: 3)
            store.record("Three")
            store.clear()
            store.record("Final")
            release.signal()
            await store.flushForTests()
            XCTAssertEqual(writes.withLock { $0 }, [["Two", "One"], ["Final"]])
        }
    }

    func testSearchHistoryProfileSwitchSeesPendingClearAndIsolatesFiles() async throws {
        try await withSearchFiles { directory, defaults in
            let a = UUID(), b = UUID()
            let store = SearchHistoryStore(profileID: a, directory: directory, defaults: defaults)
            store.record("Old A")
            await store.flushForTests()
            store.clear()
            store.enabled = false
            store.syncProfile(b)
            XCTAssertFalse(store.canUndoClear)
            XCTAssertTrue(store.enabled)
            XCTAssertTrue(store.recent.isEmpty)
            store.record("Only B")
            store.syncProfile(a)
            XCTAssertFalse(store.enabled)
            XCTAssertTrue(store.recent.isEmpty)
            XCTAssertFalse(store.canUndoClear)
            store.enabled = true
            store.record("New A")
            store.syncProfile(b)
            XCTAssertEqual(store.recent, ["Only B"])
            await store.flushForTests()
            func persisted(_ id: UUID) throws -> [String] {
                let url = ProfileLibraryStorage.file("search-history", profileID: id, in: directory)
                return try JSONDecoder().decode([String].self, from: Data(contentsOf: url))
            }
            XCTAssertEqual(try persisted(a), ["New A"])
            XCTAssertEqual(try persisted(b), ["Only B"])
            store.clear()
            await store.flushForTests()
            XCTAssertEqual(try persisted(b), [])
            XCTAssertEqual(try persisted(a), ["New A"])
        }
    }
}
