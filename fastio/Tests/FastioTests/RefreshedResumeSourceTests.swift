import XCTest
@testable import Fastio

@MainActor
final class RefreshedResumeSourceTests: XCTestCase {
    func testRotatedLinkWinsWhenRefreshAlsoReturnsOldLink() {
        let addon = InstalledAddon(name: "Fixture", manifestURL: "https://addon.invalid/manifest.json")
        var hints = BehaviorHints()
        hints.filename = "Movie.Release.mkv"
        hints.videoSize = 1_000_000
        let old = Fastio.Stream(url: "https://cdn.invalid/file?token=old", behaviorHints: hints)
        var new = old
        new.url = "https://cdn.invalid/file?token=new"
        let rows = [old, new]
        XCTAssertEqual(ResumePlaybackCoordinator.refreshedSource(for: old, sameEpisode: true,
            preferred: rows, available: rows, addon: addon, selection: StreamSelectionSettings(),
            rejected: { _ in false }), new)
    }

    func testAlternateReleaseRequiresRetryPolicyAndSameEpisode() {
        let addon = InstalledAddon(name: "Fixture", manifestURL: "https://addon.invalid/manifest.json")
        let old = Fastio.Stream(url: "https://cdn.invalid/old")
        let alternate = Fastio.Stream(url: "https://cdn.invalid/alternate")
        var selection = StreamSelectionSettings()
        func choose(sameEpisode: Bool) -> Fastio.Stream? {
            ResumePlaybackCoordinator.refreshedSource(for: old, sameEpisode: sameEpisode, preferred: [],
                available: [alternate], addon: addon, selection: selection, rejected: { _ in false })
        }
        XCTAssertNil(choose(sameEpisode: true))
        selection.autoplayMode = .firstStream
        selection.retriesStartup = true
        selection.maximumAttempts = 2
        XCTAssertEqual(choose(sameEpisode: true), alternate)
        XCTAssertNil(choose(sameEpisode: false))
    }
}
