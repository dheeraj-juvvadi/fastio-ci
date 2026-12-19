import XCTest
@testable import Fastio

@MainActor
final class UpNextRuntimeTests: XCTestCase {
    var folder: URL!
    var profile: Profile!
    var addon: InstalledAddon!
    var plan: NextEpisodePlan!
    var identity: PlaybackIdentity!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("up-next-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = folder
        ResponseCache.diskDirectoryOverride = folder
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        HTTP.sessionOverride = URLSession(configuration: config)
        profile = Profile(name: "Fixture", avatarEmoji: "F", avatarColorHex: "#123456")
        addon = InstalledAddon(name: "Fixture", manifestURL: "https://\(UUID()).invalid/manifest.json")
        Settings.shared.profiles = [profile]
        Settings.shared.perProfile = [profile.id.uuidString: ProfileData(addons: [addon])]
        Settings.shared.activateProfile(id: profile.id)
        Settings.shared.playback = PlaybackSettings()
        Settings.shared.streamSelection = StreamSelectionSettings()
        let episodes = [Video(id: "one", title: "First", season: 1, episode: 1),
                        Video(id: "two", title: "Second", season: 1, episode: 2),
                        Video(id: "three", title: "Third", season: 2, episode: 1)]
        let item = MediaItem(id: "series-fixture", type: .series, name: "Series", videos: episodes)
        plan = NextEpisodePlan.make(videos: episodes, matchingID: "one", season: 1, episode: 1, item: item, manifests: [addon.manifestURL])
        identity = PlaybackIdentity(itemID: item.id, mediaType: .series, title: item.name, season: 1, episode: 1,
                                   resumeSeconds: 0, nextEpisode: plan, durationSeconds: 2400)
        StubURLProtocol.install { _ in .init(body: Data(#"{"streams":[{"url":"https://media.invalid/next","behaviorHints":{"bingeGroup":"release"}}]}"#.utf8)) }
    }

    override func tearDown() async throws {
        HTTP.sessionOverride?.invalidateAndCancel()
        HTTP.sessionOverride = nil
        StubURLProtocol.uninstall()
        Settings.shared.flushPersistence()
        PersistenceWriter.shared.perform {}
        try? FileManager.default.removeItem(at: folder)
    }

    private func row(_ group: String?, source: UUID, path: String, label: String = "Ready") -> ScoredStream {
        var hints = BehaviorHints()
        hints.bingeGroup = group
        return ScoredStream(stream: Stream(url: "https://media.invalid/" + path, name: label, behaviorHints: hints),
                            addonName: "Source", addonLogo: nil, addonID: source)
    }

    func testMatchingRequiresProviderGroupAndEligibilityWithManualFallback() {
        let good = row("release", source: addon.id, path: "good")
        let alien = row("release", source: UUID(), path: "alien")
        let pending = row("release", source: addon.id, path: "pending", label: "[TB⏳] Building")
        let other = row("different", source: addon.id, path: "other")
        let group = EpisodeReleaseGroup(stream: good.stream, provider: good.providerID)
        var settings = PlaybackSettings()
        var selection = StreamSelectionSettings()
        func pick(_ rows: [ScoredStream], reject: String = "") -> [String] {
            NextEpisodePrefetcher.candidates(rows, selection: selection, playback: settings, release: group) {
                $0.url == reject
            }.compactMap { $0.stream.url }
        }
        XCTAssertEqual(EpisodeReleaseGroup.pickerCandidates([other, good], selection: selection, group: group,
                                                           explicitSelection: false).first?.stream, good.stream)
        XCTAssertTrue(EpisodeReleaseGroup.pickerCandidates([alien, other], selection: selection, group: group,
                                                           explicitSelection: false).isEmpty)
        XCTAssertTrue(EpisodeReleaseGroup.pickerCandidates([good], selection: selection, group: group,
                                                           explicitSelection: true).isEmpty)
        settings.upNext.allowManualFallback = false
        XCTAssertEqual(pick([alien, pending, other, good]), [good.stream.url!])
        XCTAssertTrue(pick([alien, pending, good], reject: good.stream.url!).isEmpty)
        settings.upNext.allowManualFallback = true
        selection.autoplayAddonIDs = [addon.id]
        XCTAssertEqual(pick([alien, pending, other, good]), [good.stream.url!, other.stream.url!])
        settings.autoplayNextEpisode = false
        XCTAssertTrue(pick([good]).isEmpty)
        selection.autoplayMode = .firstStream
        selection.sourceScope = .plugins
        XCTAssertTrue(pick([good]).isEmpty)
    }

    func testThresholdPresentationMigrationAndNextSeasonChain() throws {
        let legacy = try JSONDecoder().decode(PlaybackSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(legacy.upNext.cardPosition(duration: 2400), 2376)
        XCTAssertNil(legacy.upNext.cardPosition(duration: 30))
        var settings = legacy.upNext
        settings.mode = .minutes
        settings.minutes = 3.5
        XCTAssertEqual(settings.cardPosition(duration: 2400), 2190)
        XCTAssertFalse(settings.shouldPreload(position: 2179, duration: 2400, wait: 3))
        XCTAssertTrue(settings.shouldPreload(position: 2180, duration: 2400, wait: 3))
        settings.minutes = 0
        XCTAssertEqual(settings.cardPosition(duration: 2400), 2400)
        settings.mode = .percentage
        settings.percentage = 100
        XCTAssertEqual(settings.cardPosition(duration: 2400), 2400)
        let following = try XCTUnwrap(plan.following)
        XCTAssertEqual(following.videoID, "three")
        XCTAssertNil(following.following)
        let token = UUID()
        XCTAssertEqual(plan.oscPayload(duration: 2400, preferences: settings, session: token), "1.0\nS1E2\nSecond\n" + token.uuidString)
        var videos = plan.remainingVideos
        videos[1].released = "2999-12-01"
        XCTAssertNil(NextEpisodePlan.make(videos: videos, matchingID: "two", season: 1, episode: 2,
                                         item: plan.item, manifests: [addon.manifestURL]))
    }

    func testPreloadUsesOneNextEpisodeListAndZeroPlaybackRequests() async throws {
        let coordinator = NextEpisodePrefetcher()
        var sample = PlaybackTelemetry(sessionID: UUID(), itemID: identity.itemID, mediaType: "series", title: "Series", position: 2367,
                                       duration: 2400, paused: true, buffering: false)
        coordinator.update(identity: identity, sample: sample)
        sample.paused = false; sample.buffering = true
        coordinator.update(identity: identity, sample: sample)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
        sample.buffering = false
        coordinator.update(identity: identity, sample: sample)
        coordinator.update(identity: identity, sample: sample)
        let picked = await coordinator.choose(plan, prior: nil)
        XCTAssertEqual(picked?.stream.url, "https://media.invalid/next")
        XCTAssertEqual(StubURLProtocol.requests.map { $0.url?.path }, ["/stream/series/two.json"])
        coordinator.reset()
    }

    func testStoredGroupRequiresOptInAndTheActualPreviousEpisode() async throws {
        let memory = StreamSourceMemory(directory: folder)
        let previous = Video(id: "one", season: 1, episode: 1)
        var confirmed = row("release", source: addon.id, path: "old-episode")
        confirmed.addonBase = addon.manifestURL
        await memory.remember(confirmed, item: plan.item, video: previous, profileID: profile.id)
        Settings.shared.playback.upNext.allowManualFallback = false
        let coordinator = NextEpisodePrefetcher(memory: memory)
        var result = await coordinator.choose(plan, prior: nil)
        XCTAssertNil(result)
        coordinator.reset()
        Settings.shared.playback.upNext.reuseGroup = true
        result = await coordinator.choose(plan, prior: nil)
        XCTAssertEqual(result?.stream.url, "https://media.invalid/next")
        coordinator.reset()
        var wrongEpisode = try XCTUnwrap(plan)
        wrongEpisode.previousEpisode = 8
        result = await coordinator.choose(wrongEpisode, prior: nil)
        XCTAssertNil(result)
        coordinator.reset()
    }

    func testDiscoveryDeadlineAndProfileCancellationDiscardLateRows() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DelayedEpisodeProtocol.self]
        HTTP.sessionOverride = URLSession(configuration: config)
        var selection = StreamSelectionSettings()
        selection.discoveryWait = 1
        Settings.shared.streamSelection = selection
        let coordinator = NextEpisodePrefetcher()
        let began = ContinuousClock.now
        let result = await coordinator.choose(plan, prior: nil)
        XCTAssertNil(result)
        XCTAssertGreaterThanOrEqual(began.duration(to: .now), .milliseconds(900))
        XCTAssertLessThan(began.duration(to: .now), .seconds(2))
        coordinator.reset()
        selection.discoveryWait = -1
        Settings.shared.streamSelection = selection
        let pending = Task { await coordinator.choose(plan, prior: nil) }
        try await Task.sleep(for: .milliseconds(100))
        let second = Profile(name: "New fixture", avatarEmoji: "N", avatarColorHex: "#111111")
        Settings.shared.profiles.append(second)
        Settings.shared.activateProfile(id: second.id)
        let stale = await pending.value
        XCTAssertNil(stale)
        coordinator.reset()
    }

    func testEmbeddedAndDaemonAdvanceAtRealEOFAndDismissalSurvivesRestart() throws {
        for embedded in [false, true] {
            for dismiss in [false, true] {
                var next = 0
                let url = URL(string: "https://media.invalid/movie")!
                let hooks = PlaybackTestHooks(events: AsyncStream { $0.finish() })
                let sample: () -> PlaybackControlSample?
                let event: (String, Any?) -> Void
                if embedded {
                    let s = EmbeddedPlaybackSession(url: url, identity: identity, source: nil, torrentID: nil, fileID: nil, torboxKey: "",
                        properties: [:], script: nil, timeline: nil, onState: { _ in }, onTelemetry: { _ in },
                        onNext: { next += 1 }, onAnotherSource: {}, hooks: hooks)
                    s.start(); sample = { s.playbackControlSample }; event = { s.handle($0, $1) }
                } else {
                    let s = DaemonPlaybackSession(url: url, identity: identity, source: nil, torrentID: nil, fileID: nil, torboxKey: "",
                        properties: [:], script: nil, timeline: nil, onState: { _ in }, onTelemetry: { _ in },
                        onNext: { next += 1 }, onAnotherSource: {}, hooks: hooks)
                    s.start(); sample = { s.playbackControlSample }; event = { name, value in
                        s.handle(name: name, number: value as? Double, flag: value as? Bool, text: value as? String)
                    }
                }
                event("playback-restart", nil)
                event("time-pos", 2399.0)
                XCTAssertEqual(next, 0)
                let id = try XCTUnwrap(sample()?.sessionID).uuidString
                event("user-data/fastio-next", "play|" + UUID().uuidString)
                if dismiss { event("user-data/fastio-next", "dismiss|" + id) }
                event("playback-restart", nil)
                event("eof-reached", true)
                event("end-file", "eof")
                XCTAssertEqual(next, dismiss ? 0 : 1)
            }
        }
    }
}

private final class DelayedEpisodeProtocol: URLProtocol, @unchecked Sendable {
    private var delivery: DispatchWorkItem?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let job = DispatchWorkItem { [weak self] in
            guard let self, let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200,
                httpVersion: nil, headerFields: nil) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"streams":[{"url":"https://media.invalid/late"}]}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        delivery = job
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: job)
    }
    override func stopLoading() { delivery?.cancel() }
}
