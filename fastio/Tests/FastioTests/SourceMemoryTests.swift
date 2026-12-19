import XCTest
@testable import Fastio

final class SourceMemoryTests: XCTestCase {
    private func candidate(_ name: String = "Film.1080p.AAC", provider: UUID = UUID()) -> ScoredStream {
        var hints = BehaviorHints()
        hints.filename = name
        hints.videoSize = 1_000_000
        return ScoredStream(stream: Stream(name: "Provider", behaviorHints: hints), addonName: "Provider",
                            addonLogo: nil, addonBase: "provider/manifest.json", addonID: provider)
    }

    func testFingerprintMatchesReleaseAndProviderWithoutLinks() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = UUID(), provider = UUID()
        let memory = StreamSourceMemory(directory: directory)
        let picked = candidate(provider: provider)
        await memory.remember(picked, item: MediaItem(id: "film", type: .movie, name: "Film"), video: nil, profileID: profile)
        let saved = await memory.source(itemID: "film", mediaType: "movie", profileID: profile)
        let remembered = try XCTUnwrap(saved)
        XCTAssertNotNil(remembered.preferred(in: [picked], season: nil, episode: nil))
        XCTAssertNil(remembered.preferred(in: [candidate(provider: UUID())], season: nil, episode: nil))
        XCTAssertFalse(remembered.matches(Stream())) // Two absent links are never a match.
        var changed = picked.stream
        changed.behaviorHints?.videoSize = 2_000_000
        XCTAssertFalse(remembered.matches(changed))
        let restored = StreamSourceMemory(directory: directory)
        let restoredSource = await restored.source(itemID: "film", mediaType: "movie", profileID: profile)
        XCTAssertEqual(restoredSource?.fingerprint, remembered.fingerprint)
        let otherProfile = await restored.source(itemID: "film", mediaType: "movie", profileID: UUID())
        XCTAssertNil(otherProfile)
    }

    func testLRUPersistsAcrossReloadAndExpiresAfter180Days() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = UUID(), date = Date(timeIntervalSince1970: 1_000_000)
        let memory = StreamSourceMemory(directory: directory, now: { date })
        for index in 0..<200 {
            await memory.remember(candidate(), item: MediaItem(id: "\(index)", type: .movie, name: "Film"),
                                  video: nil, profileID: profile)
        }
        let later = date.addingTimeInterval(10)
        let reloaded = StreamSourceMemory(directory: directory, now: { later })
        _ = await reloaded.source(itemID: "0", mediaType: "movie", profileID: profile)
        await reloaded.remember(candidate(), item: MediaItem(id: "new", type: .movie, name: "Film"), video: nil, profileID: profile)
        let retained = await reloaded.source(itemID: "0", mediaType: "movie", profileID: profile)
        XCTAssertNotNil(retained)
        let evicted = await reloaded.source(itemID: "1", mediaType: "movie", profileID: profile)
        XCTAssertNil(evicted)
        let data = try Data(contentsOf: directory.appendingPathComponent("profiles/\(profile.uuidString)/stream-sources.json"))
        XCTAssertEqual(try JSONDecoder().decode([RememberedStreamSource].self, from: data).count, 200)
        let expiredAt = date.addingTimeInterval(180 * 24 * 3600)
        let expired = StreamSourceMemory(directory: directory, now: { expiredAt })
        let old = await expired.source(itemID: "0", mediaType: "movie", profileID: profile)
        XCTAssertNil(old) // LRU reads do not silently extend the retention deadline.
    }

    func testLegacyJSONAndEpisodePreference() throws {
        let picked = candidate()
        let saved = RememberedStreamSource(itemID: "show", mediaType: "series", season: 1, episode: 1,
            addonID: picked.addonID, addonManifest: "provider/manifest.json", addonName: "Provider",
            stream: picked.stream, rememberedAt: Date(), linkAt: nil)
        let restored = try JSONDecoder().decode(RememberedStreamSource.self, from: JSONEncoder().encode(saved))
        XCTAssertNil(restored.fingerprint)
        XCTAssertTrue(restored.matches(picked.stream))
        let next = candidate("Show.S01E02.1080p.AAC", provider: picked.addonID!)
        XCTAssertNotNil(restored.preferred(in: [next], season: 1, episode: 2))
        XCTAssertNil(restored.preferred(in: [candidate("Show.720p.AAC", provider: picked.addonID!)], season: 1, episode: 2))
    }
}
