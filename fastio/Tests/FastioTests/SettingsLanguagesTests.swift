import SwiftUI
import XCTest
@testable import Fastio

/// Settings ▸ Subtitles ▸ Languages: Other languages, Remember track changes per
/// show and Forget remembered tracks. Private temp directories only; no live
/// profile, ~/Library, app launch or network.
@MainActor
final class SettingsLanguagesTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "fastio-settings-languages-" + UUID().uuidString)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    // MARK: Other languages

    func testSummaryNamesTwoAndCountsTheRest() {
        XCTAssertEqual(OtherLanguagesSummary.label([]), "None")
        XCTAssertEqual(OtherLanguagesSummary.label(["hi"]), "Hindi")
        XCTAssertEqual(OtherLanguagesSummary.label(["hi", "ta"]), "Hindi, Tamil")
        XCTAssertEqual(OtherLanguagesSummary.label(["hi", "ta", "te", "ml"]), "Hindi, Tamil +2")
    }

    func testToggleAppendsInOrderAndMoveStaysInBounds() {
        var codes = OtherLanguagesSummary.toggled("hi", in: [])
        codes = OtherLanguagesSummary.toggled("ta", in: codes)
        codes = OtherLanguagesSummary.toggled("te", in: codes)
        XCTAssertEqual(codes, ["hi", "ta", "te"])
        XCTAssertEqual(OtherLanguagesSummary.moved("te", by: -1, in: codes), ["hi", "te", "ta"])
        XCTAssertEqual(OtherLanguagesSummary.moved("hi", by: -1, in: codes), codes)
        XCTAssertEqual(OtherLanguagesSummary.moved("te", by: 1, in: codes), codes)
        XCTAssertEqual(OtherLanguagesSummary.moved("fr", by: 1, in: codes), codes)
        XCTAssertEqual(OtherLanguagesSummary.toggled("ta", in: codes), ["hi", "te"])
    }

    func testRanksContinueAfterRealAudioPicksOnly() {
        var play = PlaybackSettings()
        play.preferredAudioLanguage = "te"
        play.secondaryPreferredAudioLanguage = "en"
        XCTAssertEqual(OtherLanguagesSummary.leading(play), ["te", "en"])
        XCTAssertEqual(OtherLanguagesSummary.excluded(play), ["te", "en"])

        play.preferredAudioLanguage = "default"
        play.secondaryPreferredAudioLanguage = ""
        XCTAssertEqual(OtherLanguagesSummary.leading(play), [])

        play.preferredAudioLanguage = "EN"
        play.secondaryPreferredAudioLanguage = "en"
        XCTAssertEqual(OtherLanguagesSummary.leading(play), ["EN"], "a repeated pick takes one place")
    }

    // MARK: Defaults and reversibility

    func testDefaultsKeepOldPreferencesAndRememberIsOn() throws {
        let fresh = PlaybackSettings()
        XCTAssertEqual(fresh.otherLanguages, [])
        XCTAssertTrue(fresh.rememberTrackChoices, "Remember per show defaults to on")

        // Preferences saved before these fields existed still decode, unchanged.
        let old = try JSONDecoder().decode(PlaybackTrackPreferences.self, from: Data(#"{"downmix":true,"layout":"5.1","maintainVolume":false,"forcedWhenAudioMatches":true,"stripSDH":true}"#.utf8))
        XCTAssertTrue(old.downmix)
        XCTAssertEqual(old.layout, .fiveOne)
        XCTAssertNil(old.otherLanguages)
        XCTAssertNil(old.rememberShowTracks)
    }

    func testOtherLanguagesAndRememberAreLedgerFieldsWithUndo() {
        var play = PlaybackSettings()
        let others = Binding(get: { play.otherLanguages }, set: { play.otherLanguages = $0 })
        let remember = Binding(get: { play.rememberTrackChoices }, set: { play.rememberTrackChoices = $0 })
        let othersField = SettingsLedgerField(chapter: .languages, title: "Other languages", binding: others,
                                              defaultValue: PlaybackSettings().otherLanguages,
                                              format: OtherLanguagesSummary.label)
        let rememberField = SettingsLedgerField(chapter: .languages, title: "Remember track changes per show",
                                                binding: remember, defaultValue: PlaybackSettings().rememberTrackChoices,
                                                format: { $0 ? "On" : "Off" })
        XCTAssertEqual(othersField.chapter.area, .subtitles)
        XCTAssertFalse(othersField.isChanged())
        XCTAssertFalse(rememberField.isChanged())
        XCTAssertEqual(othersField.current(), "None")
        XCTAssertEqual(rememberField.defaultValue, "On")

        let history = SettingsLedgerHistory()
        // One sheet visit is one undo entry: captured from the value at open.
        let before = play.otherLanguages
        play.otherLanguages = ["hi"]
        play.otherLanguages = ["hi", "ta", "te"]
        history.record("Other languages", edits: [SettingsLedgerEdit.capturing(before, in: others)].compactMap { $0 })
        history.record("Remember track changes per show",
                       edits: [SettingsLedgerEdit.apply(false, to: remember)].compactMap { $0 })
        XCTAssertEqual(othersField.current(), "Hindi, Tamil +1")
        XCTAssertTrue(othersField.isChanged())
        XCTAssertTrue(rememberField.isChanged())

        history.undo()
        XCTAssertTrue(play.rememberTrackChoices)
        history.undo()
        XCTAssertEqual(play.otherLanguages, [])
        XCTAssertNil(play.trackPreferences.otherLanguages, "an emptied list stores nothing, like the original")

        history.record("Other languages reset", edits: [SettingsLedgerEdit.apply(["ml"], to: others)].compactMap { $0 })
        history.reset([othersField], label: "Other languages reset")
        XCTAssertEqual(play.otherLanguages, [])
        history.undo()
        XCTAssertEqual(play.otherLanguages, ["ml"])
    }

    func testOtherLanguagesExtendAudioAndOnlyEnabledSubtitles() {
        var play = PlaybackSettings()
        play.preferredAudioLanguage = "te"
        play.secondaryPreferredAudioLanguage = ""
        play.preferredSubtitleLanguage = "none"
        play.secondaryPreferredSubtitleLanguage = ""
        play.otherLanguages = ["hi", "ta"]
        let options = PlaybackTrackPreferences.options(play, device: ["en-US"])
        XCTAssertTrue(options["alang"]?.hasPrefix("te,") == true)
        XCTAssertTrue(options["alang"]?.contains("hi") == true)
        XCTAssertEqual(options["sid"], "no", "other languages never turn subtitles on")
    }

    // MARK: Remembered shows, active profile only

    func testCountIsScopedToTheActiveProfile() async {
        let a = UUID(), b = UUID()
        let memory = TrackChoiceMemory(directory: directory)
        await memory.record(.audio(TrackDescriptor(language: "te")), itemID: "show-1", season: 1, profileID: a)
        await memory.record(.subtitlesOff, itemID: "show-2", season: 1, profileID: a)
        await memory.record(.audio(TrackDescriptor(language: "hi")), itemID: "show-9", season: 2, profileID: b)

        let countA = await RememberedTracksControl.count(for: a, memory: memory)
        XCTAssertEqual(countA, RememberedTrackShows(profile: a, count: 2))
        XCTAssertEqual(countA?.fact, "2 shows")
        let none = await RememberedTracksControl.count(for: nil, memory: memory)
        XCTAssertNil(none)

        // A count that arrives after a switch to B is never shown for B.
        XCTAssertNil(RememberedTracksControl.visible(countA, activeProfile: b))
        XCTAssertEqual(RememberedTracksControl.visible(countA, activeProfile: a), countA)
        XCTAssertEqual(RememberedTrackShows(profile: a, count: 1).fact, "1 show")
        XCTAssertNil(RememberedTrackShows(profile: a, count: 0).fact)
    }

    func testForgetClearsOnlyTheActiveProfileAndRefusesAfterASwitch() async {
        let a = UUID(), b = UUID()
        let memory = TrackChoiceMemory(directory: directory)
        await memory.record(.audio(TrackDescriptor(language: "te")), itemID: "show-1", season: 1, profileID: a)
        await memory.record(.audio(TrackDescriptor(language: "hi")), itemID: "show-9", season: 2, profileID: b)
        let shown = RememberedTrackShows(profile: a, count: 1)

        // The user switched to B before confirming: nothing is forgotten.
        let refused = await RememberedTracksControl.forget(shown, activeProfile: b, memory: memory)
        XCTAssertNil(refused)
        let stillA = await memory.count(profileID: a)
        XCTAssertEqual(stillA, 1)

        let cleared = await RememberedTracksControl.forget(shown, activeProfile: a, memory: memory)
        XCTAssertEqual(cleared, RememberedTrackShows(profile: a, count: 0))
        let afterA = await TrackChoiceMemory(directory: directory).count(profileID: a)
        let afterB = await TrackChoiceMemory(directory: directory).count(profileID: b)
        XCTAssertEqual(afterA, 0)
        XCTAssertEqual(afterB, 1, "another profile's remembered tracks stay")
    }

    // MARK: Routes and search

    func testLanguageRowsAreSearchableAndOpenTheLanguagesChapter() {
        for title in ["Other languages", "Remember track changes per show", "Forget remembered tracks"] {
            let entry = SettingsSearchIndex.results(for: title).first { $0.title == title }
            XCTAssertEqual(entry?.route, .subtitles, title)
            XCTAssertEqual(entry?.area, .subtitles, title)
            XCTAssertEqual(entry?.targetTitle, title)
        }
        XCTAssertTrue(SettingsArea.subtitles.chapters.contains(.languages))
        XCTAssertEqual(SettingsChapter.languages.area, .subtitles)
        XCTAssertEqual(SettingsChapter.languages.title, "Languages")
    }

    func testPrivacyAndHomeStayReachable() {
        XCTAssertEqual(SettingsArea.destination(for: .privacy).0, .system)
        XCTAssertEqual(SettingsArea.destination(for: .privacy).1, .route(.privacy))
        XCTAssertEqual(SettingsArea.destination(for: .home).0, .appearance)
        XCTAssertEqual(SettingsArea.destination(for: .home).1, .route(.home))
        XCTAssertEqual(SettingsArea.destination(for: .integrations).1, .route(.integrations))
        XCTAssertEqual(SettingsArea.destination(for: .debrid).1, .route(.debrid))
    }
}
