import XCTest
@testable import Fastio

@MainActor final class SourcePlaybackConfirmationTests: XCTestCase {
    func testFailedManualAndQuickStartCannotReplaceWorkingMemoryAcrossRelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = UUID(), session = UUID(), provider = UUID()
        let scope = PlaybackSourceAttempt.Scope(profile: profile, account: "fixture", resolverAccount: "fixture")
        let memory = StreamSourceMemory(directory: directory)
        let item = MediaItem(id: "movie", type: .movie, name: "Fixture")
        let mediaKey = WatchHistory.key(itemID: item.id, season: nil, episode: nil)
        func row(_ suffix: String) -> ScoredStream {
            ScoredStream(stream: Fastio.Stream(url: "https://example.invalid/" + suffix),
                         addonName: "Fixture", addonLogo: nil, addonBase: "https://addon.invalid/manifest.json", addonID: provider)
        }
        let old = row("working"), failed = row("bad"), chosen = row("chosen"), provisional = row("quick")
        let originalMint = Date().addingTimeInterval(-3600)
        await memory.remember(old, item: item, video: nil, profileID: profile, linkMintedAt: originalMint)
        func sample(_ row: ScoredStream?, _ position: Double, buffering: Bool = false) -> PlaybackTelemetry {
            PlaybackTelemetry(sessionID: session, itemID: item.id, mediaType: "movie", title: item.name, position: position,
                duration: 7200, paused: false, buffering: buffering, readySource: row.map { .init($0.stream, scope: scope) })
        }
        var save: Task<Void, Never>?
        var writes = 0
        func candidate(_ row: ScoredStream, _ generation: UInt64) -> SourcePlaybackConfirmation {
            .init(generation: generation, playbackKey: mediaKey, attempt: .init(row.stream, scope: scope)) {
                writes += 1
                save = Task { await memory.remember(row, item: item, video: nil, profileID: profile, linkMintedAt: originalMint) }
            }
        }
        var rejected = candidate(failed, 1)
        XCTAssertFalse(rejected.observe(sample(nil, 300), generation: 1, scope: scope))
        XCTAssertFalse(rejected.observe(sample(failed, 300, buffering: true), generation: 1, scope: scope))
        let stillWorking = await StreamSourceMemory(directory: directory).source(itemID: item.id, mediaType: "movie", profileID: profile)
        XCTAssertEqual(stillWorking?.stream.url, old.stream.url)

        var fallback = candidate(chosen, 2)
        XCTAssertFalse(fallback.observe(sample(provisional, 301), generation: 2, scope: scope))
        XCTAssertFalse(fallback.observe(sample(provisional, 302), generation: 2, scope: scope))
        XCTAssertFalse(rejected.observe(sample(failed, 303), generation: 2, scope: scope))
        let switched = PlaybackSourceAttempt.Scope(profile: UUID(), account: "fixture", resolverAccount: "fixture")
        XCTAssertFalse(fallback.observe(sample(chosen, 20), generation: 2, scope: switched))
        var otherMovie = sample(chosen, 21)
        otherMovie.itemID = "another"
        XCTAssertFalse(fallback.observe(otherMovie, generation: 2, scope: scope))
        XCTAssertEqual(writes, 0)
        XCTAssertFalse(fallback.observe(sample(chosen, 30), generation: 2, scope: scope))
        XCTAssertFalse(fallback.observe(sample(chosen, 140), generation: 2, scope: scope), "seek is not playback confirmation")
        XCTAssertTrue(fallback.observe(sample(chosen, 142), generation: 2, scope: scope))
        XCTAssertFalse(fallback.observe(sample(chosen, 144), generation: 2, scope: scope))
        await save?.value
        let persisted = await StreamSourceMemory(directory: directory).source(itemID: item.id, mediaType: "movie", profileID: profile)
        XCTAssertEqual(persisted?.stream.url, chosen.stream.url)
        XCTAssertEqual(try XCTUnwrap(persisted?.linkAt).timeIntervalSince1970, originalMint.timeIntervalSince1970, accuracy: 0.01)
        XCTAssertEqual(writes, 1)
    }
}
