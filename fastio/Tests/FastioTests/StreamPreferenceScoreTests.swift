import XCTest
@testable import Fastio

final class StreamPreferenceScoreTests: XCTestCase {
    private func row(_ title: String, order: Int = 0, cached: Bool = false, provider: String = "Addon") -> ScoredStream {
        var hints = BehaviorHints()
        hints.cached = cached
        return ScoredStream(stream: Stream(url: "https://fixtures.invalid/\(order)", title: title, behaviorHints: hints),
                     addonName: provider, addonLogo: nil, sourceOrder: order)
    }

    func testPicturePreferencesActuallyReversePlaybackDecision() {
        let a = row("2160p UHD BluRay REMUX", order: 0)
        let b = row("1080p WEB-DL x265", order: 1)
        var selection = StreamSelectionSettings()
        selection.autoplayMode = .bestScore
        selection.scoreProfile.picture = .fidelity
        XCTAssertEqual(StreamSelectionProjection.autoplayCandidate([a,b], selection: selection)?.id, a.id)
        selection.scoreProfile.picture = .compact
        XCTAssertEqual(StreamSelectionProjection.autoplayCandidate([a,b], selection: selection)?.id, b.id)
    }

    func testHDRFormatsDoNotStackAndActualScoreExplainsRank() {
        var profile = StreamScoreProfile(); profile.dynamicRange = .preferHDR; profile.theaterAudio = true
        let item = row("1080p.WEB-DL.DV.HDR10+.HEVC.TrueHD.Atmos", cached: true)
        let parts = profile.contributions(for: item.stream)
        XCTAssertEqual(parts.map(\.label), ["1080p WEB-DL", "Dolby Vision", "Atmos", "TrueHD", "HEVC", "Confirmed cached"])
        XCTAssertEqual(profile.total(for: item.stream), 725)
        profile.dynamicRange = .preferSDR
        XCTAssertEqual(profile.total(for: item.stream), 625)
        XCTAssertTrue(profile.contributions(for: row("1080p WEBRip SDR").stream).contains(.init(label: "SDR", points: 100)))
        XCTAssertFalse(profile.contributions(for: row("1080p WEBRip").stream).contains(.init(label: "SDR", points: 100)))
    }

    func testMinimumAndExternalActionsNeverWinAutoplayAndShowAllRecovers() {
        let low = row("720p CAM", order: 1)
        let good = row("1080p WEB-DL", order: 2)
        let external = ScoredStream(stream: Stream(externalUrl: "https://fixtures.invalid/info", title: "2160p BluRay"), addonName: "Addon", addonLogo: nil)
        var selection = StreamSelectionSettings(); selection.sortMode = .preferenceScore; selection.autoplayMode = .bestScore; selection.scoreProfile.minimum = 500
        let list = [external, low, good]
        XCTAssertEqual(StreamSelectionProjection.groups(list, selection: selection).flatMap(\.streams).map(\.id), [good.id, external.id])
        XCTAssertEqual(StreamSelectionProjection.groups(list, selection: selection, showAll: true).flatMap(\.streams).count, 3)
        XCTAssertEqual(StreamSelectionProjection.autoplayCandidate(list, selection: selection)?.id, good.id)
        XCTAssertNil(StreamSelectionProjection.autoplayCandidate([external, low], selection: selection))
    }

    func testManualWeightsAllowAnExplicitZeroAndCollapseMultiFormatHDR() {
        var profile = StreamScoreProfile()
        profile.overrides = ["2160p Remux": 0, "HDR10+": 100, "Dolby Vision": 35, "Atmos": -10]
        let parts = profile.contributions(for: row("2160p.REMUX.DV.HDR10+.Atmos").stream)
        XCTAssertEqual(parts, [.init(label: "HDR10+", points: 100), .init(label: "Atmos", points: -10)])
    }

    func testTiesUseProviderOrderAndHardFiltersAlwaysApply() {
        var selection = StreamSelectionSettings(); selection.autoplayMode = .bestScore; selection.cachedOnly = true
        let a = row("1080p WEB-DL", order: 100, cached: true, provider: "Second")
        let b = row("1080p WEB-DL", order: 0, cached: true, provider: "First")
        let c = row("2160p BluRay DV Atmos", order: 1)
        XCTAssertEqual(StreamSelectionProjection.autoplayCandidate([c, a, b], selection: selection)?.id, b.id)
    }

    func testScoringPreferencesRoundTripWithOldAndNewProfileDocuments() throws {
        var a = StreamSelectionSettings(); a.sortMode = .cachedFirst
        let old = try JSONDecoder().decode(StreamSelectionSettings.self, from: JSONEncoder().encode(a))
        XCTAssertNil(old.scoring); XCTAssertEqual(old.sortMode, .cachedFirst)
        var b = a; b.sortMode = .preferenceScore; b.scoreProfile.picture = .compact; b.scoreProfile.minimum = -250
        XCTAssertEqual(try JSONDecoder().decode(StreamSelectionSettings.self, from: JSONEncoder().encode(b)), b)
        let first = Profile(name: "First"), second = Profile(name: "Second")
        var firstData = ProfileData(), secondData = ProfileData()
        firstData.streamSelection = a
        secondData.streamSelection = b
        let document = AppData(profiles: [first, second], activeProfileID: second.id,
                               perProfile: [first.id.uuidString: firstData, second.id.uuidString: secondData])
        let restored = try JSONDecoder().decode(AppData.self, from: JSONEncoder().encode(document))
        XCTAssertEqual(restored.perProfile[first.id.uuidString]?.streamSelection, a)
        XCTAssertEqual(restored.perProfile[second.id.uuidString]?.streamSelection, b)
        XCTAssertNil(a.scoreProfile.minimum)
        b.clearFilters()
        XCTAssertNil(b.scoreProfile.minimum); XCTAssertEqual(b.scoreProfile.picture, .compact)
    }
}
