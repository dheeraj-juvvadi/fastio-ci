import XCTest
@testable import Fastio

@MainActor
final class ResumeSourceRepairTests: XCTestCase {
    let addon = InstalledAddon(name: "Fixture", manifestURL: "https://addon.invalid/manifest.json")

    private func fixtureStream(_ url: String, _ filename: String = "Fixture.Movie.PLAYER.mkv", name: String = "[TB⚡] Source") -> Fastio.Stream {
        var hints = BehaviorHints()
        hints.filename = filename
        hints.videoSize = 94_500_000_000
        return Stream(url: url, name: name, behaviorHints: hints)
    }

    func testIgnoresIdenticalTransportEvenWithNewLabelAndAppliesManualPolicy() {
        let bad = fixtureStream("https://cdn.invalid/file?key=old")
        let same = fixtureStream("HTTPS://CDN.INVALID:443/file?key=old#new", name: "Renamed")
        let fresh = fixtureStream("https://cdn.invalid/file?key=fresh")
        let alternate = fixtureStream("https://cdn.invalid/alternate", "Other.Remux.mkv")
        let pending = fixtureStream("https://cdn.invalid/pending", name: "[TB⏳] Pending")
        var selection = StreamSelectionSettings()
        func choose(_ rows: [Fastio.Stream], reject: String? = nil) -> Fastio.Stream? {
            ResumeSourceRepair.replacement(for: bad, in: rows, addon: addon, selection: selection) { $0.url == reject }
        }
        XCTAssertNil(choose([same, pending, alternate]))
        XCTAssertEqual(choose([same, pending, alternate, fresh]), fresh)
        XCTAssertNil(choose([fresh], reject: fresh.url))
        selection.autoplayMode = .firstStream
        XCTAssertNil(choose([alternate]))
        selection.retriesStartup = true
        selection.maximumAttempts = 2
        XCTAssertEqual(choose([alternate]), alternate)
        selection.sourceScope = .plugins
        XCTAssertNil(choose([alternate, fresh]))
    }

    func testPackAndOpaqueEpisodeCannotSelectDifferentFile() {
        var bad = fixtureStream("https://cdn.invalid/a")
        bad.infoHash = String(repeating: "a", count: 40)
        bad.fileIdx = 1
        var different = bad
        different.url = "https://cdn.invalid/b"
        different.fileIdx = 2
        XCTAssertNil(ResumeSourceRepair.replacement(for: bad, in: [different], addon: addon,
                                                   selection: StreamSelectionSettings()) { _ in false })
    }

    func testProfileSwitchInvalidatesManualRetryAndKeepsExactIntent() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("resume-slate-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = folder
        defer { Settings.shared.flushPersistence(); PersistenceWriter.shared.perform {}; try? FileManager.default.removeItem(at: folder) }
        let first = Profile(name: "A", avatarEmoji: "A", avatarColorHex: "#111111")
        let second = Profile(name: "B", avatarEmoji: "B", avatarColorHex: "#333333")
        Settings.shared.profiles = [first, second]
        Settings.shared.perProfile = [first.id.uuidString: ProfileData(addons: [addon]), second.id.uuidString: ProfileData()]
        Settings.shared.activateProfile(id: first.id)
        let entry = WatchHistoryEntry(id: "show:1:2", itemID: "show", mediaType: "series", title: "Show", positionSeconds: 642.125,
                                      durationSeconds: 720, season: 1, episode: 2)
        let video = Video(id: "provider:SPECIAL", season: 1, episode: 2)
        let item = MediaItem(id: "show", type: .series, name: "Show", videos: [video])
        let player = PlayerBridge(sessionHooks: PlaybackTestHooks(events: AsyncStream { $0.finish() }))
        for restart in [true, false] {
            let ctx = ResumeSourceRepair(entry: entry, item: item, video: video, originalVideoID: video.id,
                startOver: restart, addon: addon, nextEpisode: nil, scope: .current, timeline: nil)
            XCTAssertEqual(ctx.position, restart ? 0 : 642.125)
            let request = ResumeRepairAttempt(context: ctx, stream: fixtureStream("https://fixture.invalid/saved"), mintedAt: Date(), repairUsed: true)
            player.offerResumeSources(request)
            XCTAssertEqual(player.resumePicker?.context.video?.id, "provider:SPECIAL")
            if restart {
                player.stop()
                XCTAssertFalse(player.retryResumeRelease(request.id))
            } else {
                Settings.shared.activateProfile(id: second.id)
                XCTAssertFalse(ctx.canRetry)
                XCTAssertNil(player.resumePicker)
                XCTAssertFalse(player.retryResumeRelease(request.id))
            }
        }
    }
}
