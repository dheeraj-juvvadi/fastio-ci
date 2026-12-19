import XCTest
@testable import Fastio

final class StreamAvailabilityTests: XCTestCase {
    func testPending2160pDoesNotWinAgainstInstant1080p() throws {
        let ready = ScoredStream(stream: Fastio.Stream(url: "https://fixture.invalid/instant", name: "[TB⚡] Comet 1080p"),
                                 addonName: "Fixture", addonLogo: nil)
        let pending = ScoredStream(stream: Fastio.Stream(url: "https://fixture.invalid/pending", name: "[TB⏳] StremThru Torz 2160p"),
                                   addonName: "Fixture", addonLogo: nil)
        let notice = ScoredStream(stream: Fastio.Stream(url: "https://fixture.invalid/notice", name: "[❌] Source"),
                                  addonName: "Fixture", addonLogo: nil)
        XCTAssertTrue(ready.stream.isCached)
        XCTAssertEqual(pending.stream.availability, .pending)
        XCTAssertEqual(notice.stream.availability, .unavailable)
        var settings = StreamSelectionSettings()
        settings.autoplayMode = .firstStream
        let browser = ScoredStream(stream: Fastio.Stream(externalUrl: "https://fixture.invalid/watch", name: "Website"),
                                   addonName: "Fixture", addonLogo: nil)
        XCTAssertFalse(browser.canRecommendForPlayback)
        let all = [pending, notice, ready, browser]
        XCTAssertEqual(settings.sorted(all).first?.id, ready.id)
        for mode in [StreamAutoplayMode.firstStream, .regexMatch, .bestScore] {
            settings.autoplayMode = mode
            settings.autoplayRegex = "1080|2160"
            XCTAssertEqual(StreamSelectionProjection.autoplayCandidates(all, selection: settings).map(\.id), [ready.id])
        }
        XCTAssertTrue(settings.includes(pending), "Manual release choice remains available")
        XCTAssertTrue(StreamSelectionProjection.autoplayCandidates([pending, notice], selection: settings).isEmpty)
    }

    func testMissingHintIsUnknownAndAnEmojiInTheTitleDoesNotClaimCacheStatus() {
        var stream = Fastio.Stream(name: "Example provider", title: "Thunder ⚡")
        XCTAssertEqual(stream.availability, .unknown)
        stream.name = "[TB⚡] Example"
        var hints = BehaviorHints()
        hints.cached = false
        stream.behaviorHints = hints
        XCTAssertEqual(stream.availability, .uncached)
    }

    func testSlowProviderDoesNotBlockAnEligibleSourcePastTheChosenWindow() throws {
        var settings = try JSONDecoder().decode(StreamSelectionSettings.self, from: JSONEncoder().encode(StreamSelectionSettings()))
        XCTAssertEqual(settings.discoveryWait, 3)
        XCTAssertFalse(settings.canSelectSource(discoveryElapsed: true, loading: false, pendingPlugins: 0))
        settings.autoplayMode = .firstStream
        XCTAssertFalse(settings.canSelectSource(discoveryElapsed: false, loading: true, pendingPlugins: 1))
        XCTAssertTrue(settings.canSelectSource(discoveryElapsed: true, loading: true, pendingPlugins: 1))
        XCTAssertTrue(settings.canSelectSource(discoveryElapsed: false, loading: false, pendingPlugins: 0))
        settings.discoveryWait = -1
        XCTAssertFalse(settings.canSelectSource(discoveryElapsed: true, loading: false, pendingPlugins: 1))
    }

    func testOnlyTheHelpersRecognizedReasonsProduceProviderAlerts() {
        let helper = "source size is below 1% of the hint and under 64 MiB; likely placeholder/error video"
        let health = NvpOriginHealth(["key": "fixture", "origin_down": ["reason":helper]])
        XCTAssertEqual(health.sourceIssue, .placeholder)
        XCTAssertEqual(ProviderSourceIssue(reason: "origin transport failed"), .transport)
        XCTAssertNil(ProviderSourceIssue(reason: "arbitrary remote error"))
    }
}
