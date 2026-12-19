import XCTest
@testable import Fastio

final class TrackLanguageMatcherTests: XCTestCase {
    private func audio(_ id: Int, _ lang: String?, _ title: String?, default isDefault: Bool = false, ch: Int? = 2) -> MpvTrack {
        MpvTrack(id: id, kind: .audio, lang: lang, title: title, isDefault: isDefault, channels: ch)
    }
    private func sub(_ id: Int, _ lang: String?, _ title: String?, default isDefault: Bool = false, forced: Bool = false,
                     hi: Bool = false, external: Bool = false) -> MpvTrack {
        MpvTrack(id: id, kind: .sub, lang: lang, title: title, isDefault: isDefault, forced: forced, external: external, hearingImpaired: hi)
    }
    private let teluguFirst = TrackLanguagePreferences(audio: ["te", "en"], subtitles: ["en"])

    // MARK: Language interpretation

    func testCanonicalLanguageAcceptsCodesLocalesAndNamesAndRejectsUnknownTags() {
        XCTAssertEqual(TrackLanguage.canonical("te"), "te")
        XCTAssertEqual(TrackLanguage.canonical("TEL"), "te")
        XCTAssertEqual(TrackLanguage.canonical("te-IN"), "te")
        XCTAssertEqual(TrackLanguage.canonical("Telugu"), "te")
        XCTAssertEqual(TrackLanguage.canonical("fre"), "fr")
        XCTAssertEqual(TrackLanguage.canonical("ger"), "de")
        XCTAssertEqual(TrackLanguage.canonical("en_US"), "en")
        XCTAssertEqual(TrackLanguage.canonical("English (US)"), "en")
        XCTAssertEqual(TrackLanguage.canonical("pt-BR"), "pt")
        XCTAssertNil(TrackLanguage.canonical("Track 1"))
        for empty in ["und", "UND", "unk", "mis", "zxx", "", "  ", nil] as [String?] {
            XCTAssertNil(TrackLanguage.canonical(empty), "\(String(describing: empty)) is not a language")
        }
    }

    func testTitlesNameLanguagesButShortTokensAreNotLanguages() {
        XCTAssertEqual(TrackTraits(audio(1, nil, "Telugu DD5.1")).language, "te")
        XCTAssertEqual(TrackTraits(audio(1, "und", "[Hindi] AAC 2.0")).language, "hi")
        XCTAssertEqual(TrackTraits(audio(1, "und", "Tel 5.1")).language, "te")
        XCTAssertEqual(TrackTraits(audio(1, nil, "తెలుగు 5.1")).language, "te")
        // A tag is not overridden by a 3-letter title token, only by a full name.
        XCTAssertEqual(TrackTraits(audio(1, "eng", "Tel 5.1")).language, "en")
        XCTAssertEqual(TrackTraits(audio(1, "eng", "Telugu 5.1")).language, "te")
        // "DD", "HI", "AD" are formats/flags.
        XCTAssertNil(TrackTraits(audio(1, nil, "DD 5.1")).language)
        let hi = TrackTraits(sub(2, "eng", "English HI"))
        XCTAssertEqual(hi.language, "en"); XCTAssertTrue(hi.sdh)
        XCTAssertTrue(TrackTraits(audio(3, "eng", "English AD")).descriptive)
        XCTAssertTrue(TrackTraits(audio(4, "eng", "Director's Commentary")).commentary)
        XCTAssertTrue(TrackTraits(sub(5, "eng", "English [Signs & Songs]")).forced)
        XCTAssertTrue(TrackTraits(sub(6, "eng", "English", forced: true)).forced)
        XCTAssertTrue(TrackTraits(sub(7, "eng", "SDH")).sdh)
    }

    // MARK: Audio

    func testTeluguWebDLMultiAudioPicksTeluguAndPlainEnglishSubtitles() {
        let tracks = [
            MpvTrack(id: 1, kind: .video),
            audio(1, "tel", "Telugu DD5.1", default: true, ch: 6), audio(2, "tam", "Tamil", ch: 6),
            audio(3, "hin", "Hindi AAC 2.0"), audio(4, "und", "Kannada"), audio(5, "eng", "Malayalam"),
            sub(1, "eng", "English"), sub(2, "eng", "English SDH", hi: true)
        ]
        XCTAssertEqual(TrackLanguageMatcher.pick(tracks, preferences: teluguFirst),
                       .init(audio: 1, subtitle: .track(1)))
        XCTAssertEqual(TrackTraits(tracks[5]).language, "ml", "title beats the wrong eng tag")
    }

    func testWrongTagsEverywhereStillFindTeluguFromTitles() {
        // Seen in real dual/triple-audio Indian releases: every track tagged eng, the first is default.
        let tracks = [audio(1, "eng", "Hindi", default: true), audio(2, "eng", "Telugu"), audio(3, "eng", "Tamil")]
        XCTAssertEqual(TrackLanguageMatcher.pickAudio(tracks, preferences: teluguFirst), 2)
    }

    func testUndTaggedShortCodeTitlesAndLaterPreferences() {
        let tracks = [audio(1, "und", "Hin 5.1", default: true, ch: 6), audio(2, "und", "Tel 5.1", ch: 6), audio(3, "und", "Eng 2.0")]
        XCTAssertEqual(TrackLanguageMatcher.pickAudio(tracks, preferences: teluguFirst), 2)
        let noTelugu = [audio(1, "und", "Hin 5.1", default: true), audio(3, "und", "Eng 2.0")]
        XCTAssertEqual(TrackLanguageMatcher.pickAudio(noTelugu, preferences: teluguFirst), 3)
        let others = TrackLanguagePreferences(audio: ["te", "en", "hi"], subtitles: [])
        XCTAssertEqual(TrackLanguageMatcher.pickAudio([audio(1, "tam", "Tamil", default: true), audio(2, "hin", "Hindi")],
                                                      preferences: others), 2)
    }

    func testCommentaryAndAudioDescriptionAreNeverTheDefaultChoice() {
        let tracks = [audio(1, "eng", "Commentary with the director", default: true), audio(2, "eng", "Audio Description"),
                      audio(3, "eng", "English 5.1", ch: 6)]
        XCTAssertEqual(TrackLanguageMatcher.pickAudio(tracks, preferences: teluguFirst), 3)
        // A main track in the second language beats commentary in the first.
        let mixed = [audio(1, "tel", "Telugu Commentary"), audio(2, "eng", "English")]
        XCTAssertEqual(TrackLanguageMatcher.pickAudio(mixed, preferences: teluguFirst), 2)
        // Only commentary exists: still play something.
        XCTAssertEqual(TrackLanguageMatcher.pickAudio([audio(4, "eng", "Commentary")], preferences: teluguFirst), 4)
    }

    func testNoPreferredLanguageKeepsTheReleaseDefaultOverChannelCount() {
        let tracks = [audio(1, "spa", "Spanish 5.1", ch: 6), audio(2, "fre", "French", default: true)]
        XCTAssertEqual(TrackLanguageMatcher.pickAudio(tracks, preferences: teluguFirst), 2)
        XCTAssertNil(TrackLanguageMatcher.pickAudio([sub(1, "eng", nil)], preferences: teluguFirst))
    }

    func testSameLanguagePrefersDefaultThenMoreChannels() {
        let tracks = [audio(1, "tel", "Telugu AAC", ch: 2), audio(2, "tel", "Telugu DDP5.1 Atmos", ch: 6)]
        XCTAssertEqual(TrackLanguageMatcher.pickAudio(tracks, preferences: teluguFirst), 2)
        var flagged = tracks; flagged[0].isDefault = true
        XCTAssertEqual(TrackLanguageMatcher.pickAudio(flagged, preferences: teluguFirst), 1)
    }

    // MARK: Subtitles

    func testForcedAndSDHEnglishSubtitles() {
        let tracks = [audio(1, "eng", "English", default: true), sub(1, "eng", "English (Forced)", forced: true),
                      sub(2, "eng", "English SDH", hi: true), sub(3, "eng", "English")]
        var p = TrackLanguagePreferences(audio: ["en"], subtitles: ["en"])
        XCTAssertEqual(TrackLanguageMatcher.pick(tracks, preferences: p).subtitle, .track(3), "full, non-SDH")
        p.forcedWhenAudioMatches = true
        XCTAssertEqual(TrackLanguageMatcher.pick(tracks, preferences: p).subtitle, .track(1), "forced only when audio matches")
        XCTAssertEqual(TrackLanguageMatcher.pick(Array(tracks.prefix(1)) + [tracks[2]], preferences: p).subtitle, .off)
        p.forcedWhenAudioMatches = false
        XCTAssertEqual(TrackLanguageMatcher.pick([tracks[0], tracks[1], tracks[2]], preferences: p).subtitle, .track(2),
                       "SDH when it is the only full track")
    }

    func testTeluguAudioWithOnlyForcedEnglishSubsLeavesSubtitlesOffAndMissing() {
        let tracks = [audio(1, "tel", "Telugu"), sub(1, "eng", "English Forced", forced: true)]
        let pick = TrackLanguageMatcher.pick(tracks, preferences: teluguFirst)
        XCTAssertEqual(pick.subtitle, .off)
        XCTAssertTrue(pick.subtitleMissing)
    }

    func testAnimeDualAudioSignsAndSongsVersusFull() {
        let tracks = [audio(1, "jpn", "Japanese", default: true), audio(2, "eng", "English Dub"),
                      sub(1, "eng", "English [Signs & Songs]", default: true), sub(2, "eng", "English [Full]")]
        let original = TrackLanguagePreferences(audio: ["ja"], subtitles: ["en"])
        XCTAssertEqual(TrackLanguageMatcher.pick(tracks, preferences: original), .init(audio: 1, subtitle: .track(2)))
        let dub = TrackLanguagePreferences(audio: ["en"], subtitles: ["en"], forcedWhenAudioMatches: true)
        XCTAssertEqual(TrackLanguageMatcher.pick(tracks, preferences: dub), .init(audio: 2, subtitle: .track(1)))
    }

    func testSubtitleModesOffAndForcedOnly() {
        let tracks = [audio(1, "tel", "Telugu"), sub(1, "eng", "English"), sub(2, "tel", "Telugu Forced", forced: true)]
        let off = TrackLanguagePreferences(audio: ["te"], subtitles: [], subtitleMode: .off)
        XCTAssertEqual(TrackLanguageMatcher.pick(tracks, preferences: off).subtitle, .off)
        let forced = TrackLanguagePreferences(audio: ["te"], subtitles: ["en"], subtitleMode: .forcedOnly)
        XCTAssertEqual(TrackLanguageMatcher.pick(tracks, preferences: forced).subtitle, .track(2))
    }

    func testEmbeddedSubtitleBeatsExternalCopyOfSameLanguage() {
        let tracks = [audio(1, "tel", "Telugu"), sub(5, "eng", "English", external: true), sub(6, "eng", "English")]
        XCTAssertEqual(TrackLanguageMatcher.pick(tracks, preferences: teluguFirst).subtitle, .track(6))
    }

    // MARK: Remembered choices

    func testRememberedChoiceIsFoundAgainInAReorderedNextEpisodeRelease() {
        // Episode 1 the user switched to Hindi + English SDH. Episode 2 is a different release.
        let remembered = RememberedTracks(audio: TrackDescriptor(language: "hi", title: "hindi 5.1"),
                                          subtitle: TrackDescriptor(language: "en", sdh: true))
        let next = [audio(1, "tel", "Telugu 5.1", default: true, ch: 6), audio(2, "eng", "Hindi 5.1", ch: 6), audio(3, "hin", "Hindi 2.0"),
                    sub(1, "eng", "English"), sub(2, "eng", "English SDH", hi: true)]
        XCTAssertEqual(TrackLanguageMatcher.pick(next, preferences: teluguFirst, remembered: remembered),
                       .init(audio: 2, subtitle: .track(2)), "same title wins among equivalents")
        // Remembered language absent: fall back to preferences.
        let teluguOnly = [audio(1, "tel", "Telugu"), sub(1, "eng", "English")]
        XCTAssertEqual(TrackLanguageMatcher.pick(teluguOnly, preferences: teluguFirst, remembered: remembered),
                       .init(audio: 1, subtitle: .track(1), subtitleMissing: true), "keeps looking for the remembered track")
        let off = RememberedTracks(subtitlesOff: true)
        XCTAssertEqual(TrackLanguageMatcher.pick(teluguOnly, preferences: teluguFirst, remembered: off).subtitle, .off)
    }

    // MARK: Settings

    func testPreferencesResolveSentinelsAndOtherLanguages() throws {
        var p = PlaybackSettings()
        p.preferredAudioLanguage = "te"; p.secondaryPreferredAudioLanguage = "en"; p.otherLanguages = ["hi", "te", "ta"]
        p.preferredSubtitleLanguage = "en"; p.secondaryPreferredSubtitleLanguage = ""
        let resolved = TrackLanguagePreferences(p, device: ["en-IN"])
        XCTAssertEqual(resolved.audio, ["te", "en", "hi", "ta"])
        XCTAssertEqual(resolved.subtitles, ["en", "hi", "te", "ta"])
        XCTAssertEqual(resolved.subtitleMode, .auto)
        XCTAssertEqual(PlaybackTrackPreferences.options(p, device: ["en-IN"])["alang"], "te,tel,en,eng,hi,hin,ta,tam")
        p.preferredSubtitleLanguage = "none"
        let off = TrackLanguagePreferences(p, device: ["en-IN"])
        XCTAssertEqual(off.subtitleMode, .off); XCTAssertEqual(off.subtitles, [], "other languages never turn subtitles on")
        XCTAssertEqual(PlaybackTrackPreferences.options(p)["sid"], "no")
        p.preferredAudioLanguage = "original"
        XCTAssertEqual(TrackLanguagePreferences(p, device: ["en-IN"], original: "te").audio.first, "te")
        // Settings saved before this feature keep decoding with the new defaults.
        let old = try JSONDecoder().decode(PlaybackSettings.self, from: Data(#"{"preferredAudioLanguage":"te","trackPreferences":{"downmix":false,"layout":"stereo","maintainVolume":true,"forcedWhenAudioMatches":false,"stripSDH":false}}"#.utf8))
        XCTAssertEqual(old.otherLanguages, []); XCTAssertTrue(old.rememberTrackChoices)
        p.rememberTrackChoices = false
        let restored = try JSONDecoder().decode(PlaybackSettings.self, from: JSONEncoder().encode(p))
        XCTAssertFalse(restored.rememberTrackChoices); XCTAssertEqual(restored.otherLanguages, ["hi", "te", "ta"])
    }

    func testExplicitOffAndRememberedSubtitleBeatPreferencesBothWays() {
        let tracks = [audio(1, "tel", "Telugu"), sub(1, "eng", "English"), sub(2, "hin", "Hindi")]
        // Preferences want English; the show was explicitly turned off.
        XCTAssertEqual(TrackLanguageMatcher.pick(tracks, preferences: teluguFirst, remembered: RememberedTracks(subtitlesOff: true)),
                       .init(audio: 1, subtitle: .off))
        // Preferences say no subtitles; this show was given Hindi ones.
        let none = TrackLanguagePreferences(audio: ["te"], subtitles: [], subtitleMode: .off)
        let hindi = RememberedTracks(subtitle: TrackDescriptor(language: "hi"))
        XCTAssertEqual(TrackLanguageMatcher.pick(tracks, preferences: none, remembered: hindi).subtitle, .track(2))
        // ...and when this episode has no Hindi, preferences (off) apply.
        XCTAssertEqual(TrackLanguageMatcher.pick(Array(tracks.prefix(2)), preferences: none, remembered: hindi),
                       .init(audio: 1, subtitle: .off, subtitleMissing: true))
        // A remembered commentary track is only reused as commentary.
        let commentary = RememberedTracks(audio: TrackDescriptor(language: "en", commentary: true))
        XCTAssertEqual(TrackLanguageMatcher.pickAudio([audio(1, "tel", "Telugu"), audio(2, "eng", "English")],
                                                      preferences: teluguFirst, remembered: commentary.audio), 1)
    }

    func testMpvTrackListDecodesRealJSON() throws {
        let json = #"[{"id":1,"type":"video","selected":true},{"id":1,"type":"audio","lang":"tel","title":"Telugu DD5.1","default":true,"demux-channel-count":6,"selected":true},{"id":2,"type":"sub","lang":"eng","title":"English SDH","forced":false,"hearing-impaired":true,"external":false},{"id":3,"type":"sub","title":" "},{"type":"audio"}]"#
        let tracks = MpvTrack.list(from: try JSONSerialization.jsonObject(with: Data(json.utf8)))
        XCTAssertEqual(tracks.count, 4)
        XCTAssertEqual(tracks[1], MpvTrack(id: 1, kind: .audio, lang: "tel", title: "Telugu DD5.1", isDefault: true, channels: 6, selected: true))
        XCTAssertTrue(tracks[2].hearingImpaired); XCTAssertNil(tracks[3].title)
        XCTAssertEqual(MpvTrack.list(from: "nope"), [])
    }
}

final class TrackChoiceMemoryTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "fastio-track-memory-" + UUID().uuidString)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    func testPerShowAndPerSeasonChoicesPersistAndExpire() async {
        let profile = UUID(), telugu = TrackDescriptor(language: "te"), english = TrackDescriptor(language: "en")
        let clock = Clock()
        let memory = TrackChoiceMemory(directory: directory, now: { clock.now })
        await memory.record(.audio(telugu), itemID: "tt-show", season: 1, profileID: profile)
        await memory.record(.subtitlesOff, itemID: "tt-show", season: 1, profileID: profile)
        await memory.record(.audio(english), itemID: "tt-show", season: 2, profileID: profile)
        let s1 = await memory.remembered(itemID: "tt-show", season: 1, profileID: profile)
        let s2 = await memory.remembered(itemID: "tt-show", season: 2, profileID: profile)
        let s3 = await memory.remembered(itemID: "tt-show", season: 3, profileID: profile)
        XCTAssertEqual(s1, RememberedTracks(audio: telugu, subtitlesOff: true))
        XCTAssertEqual(s2, RememberedTracks(audio: english, subtitlesOff: true), "season 2 started from the show's choice")
        XCTAssertEqual(s3?.audio, english, "new seasons follow the latest choice")
        let other = await memory.remembered(itemID: "tt-show", season: 1, profileID: UUID())
        XCTAssertNil(other, "profiles are separate")

        let reloaded = TrackChoiceMemory(directory: directory, now: { clock.now })
        let fromDisk = await reloaded.remembered(itemID: "tt-show", season: 1, profileID: profile)
        XCTAssertEqual(fromDisk, s1)
        let count = await reloaded.count(profileID: profile)
        XCTAssertEqual(count, 1)

        clock.now = clock.now.addingTimeInterval(400 * 24 * 3600)
        let expired = await reloaded.remembered(itemID: "tt-show", season: 1, profileID: profile)
        XCTAssertNil(expired)
    }

    func testForgetAllClearsTheProfileFile() async {
        let profile = UUID()
        let memory = TrackChoiceMemory(directory: directory)
        await memory.record(.subtitle(TrackDescriptor(language: "en")), itemID: "a", season: nil, profileID: profile)
        await memory.forgetAll(profileID: profile)
        let count = await TrackChoiceMemory(directory: directory).count(profileID: profile)
        XCTAssertEqual(count, 0)
    }

    func testForgetOneShowAndUnreadableFileAndProfileIsolation() async throws {
        let a = UUID(), b = UUID()
        let memory = TrackChoiceMemory(directory: directory)
        await memory.record(.audio(TrackDescriptor(language: "te")), itemID: "show-1", season: 1, profileID: a)
        await memory.record(.audio(TrackDescriptor(language: "hi")), itemID: "show-2", season: 1, profileID: a)
        await memory.record(.subtitlesOff, itemID: "show-1", season: 1, profileID: b)
        await memory.forget(itemID: "show-1", profileID: a)
        let forgotten = await memory.remembered(itemID: "show-1", season: 1, profileID: a)
        let kept = await memory.remembered(itemID: "show-2", season: 1, profileID: a)
        let otherProfile = await memory.remembered(itemID: "show-1", season: 1, profileID: b)
        XCTAssertNil(forgotten); XCTAssertEqual(kept?.audio?.language, "hi")
        XCTAssertEqual(otherProfile, RememberedTracks(subtitlesOff: true), "forgetting in one profile leaves the other alone")
        // Each profile has its own file.
        let fileB = directory.appending(path: "profiles/\(b.uuidString)/track-choices.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path))
        // A damaged file is ignored, and Forget still removes it.
        try Data("not json".utf8).write(to: fileB)
        let fresh = TrackChoiceMemory(directory: directory)
        let damaged = await fresh.remembered(itemID: "show-1", season: 1, profileID: b)
        XCTAssertNil(damaged)
        await fresh.forgetAll(profileID: b)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileB.path))
    }

    func testSeasonChoiceStaysWithItsSeasonWhileTheShowFollowsTheLatest() async {
        let profile = UUID(), memory = TrackChoiceMemory(directory: directory)
        let japanese = TrackDescriptor(language: "ja"), english = TrackDescriptor(language: "en")
        await memory.record(.audio(japanese), itemID: "anime", season: 1, profileID: profile)
        await memory.record(.audio(english), itemID: "anime", season: 2, profileID: profile)
        let s1 = await memory.remembered(itemID: "anime", season: 1, profileID: profile)
        let s2 = await memory.remembered(itemID: "anime", season: 2, profileID: profile)
        let s4 = await memory.remembered(itemID: "anime", season: 4, profileID: profile)
        XCTAssertEqual(s1?.audio, japanese); XCTAssertEqual(s2?.audio, english); XCTAssertEqual(s4?.audio, english)
        // Turning subtitles back on clears the explicit Off.
        await memory.record(.subtitlesOff, itemID: "anime", season: 2, profileID: profile)
        await memory.record(.subtitle(english), itemID: "anime", season: 2, profileID: profile)
        let on = await memory.remembered(itemID: "anime", season: 2, profileID: profile)
        XCTAssertEqual(on?.subtitlesOff, false); XCTAssertEqual(on?.subtitle, english)
    }

    private final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_796_000_000) }
}

final class TrackSelectionStateTests: XCTestCase {
    private let tracks = [
        MpvTrack(id: 1, kind: .audio, lang: "hin", title: "Hindi", isDefault: true),
        MpvTrack(id: 2, kind: .audio, lang: "tel", title: "Telugu"),
        MpvTrack(id: 3, kind: .audio, lang: "eng", title: "English"),
        MpvTrack(id: 1, kind: .sub, lang: "eng", title: "English")
    ]
    private let preferences = TrackLanguagePreferences(audio: ["te", "en"], subtitles: ["en"])

    func testAppliesOnceAfterTracksAndMpvValuesThenRemembersOnlyUserChanges() {
        var state = TrackSelectionState(preferences: preferences, remembering: true)
        XCTAssertEqual(state.loaded(nil), [])
        XCTAssertEqual(state.receive(.tracks(tracks)), [], "waits for mpv's current aid/sid")
        XCTAssertEqual(state.receive(.audio("1")), [])
        XCTAssertEqual(state.receive(.subtitle("no")), [.set("aid", "2"), .set("sid", "1")])
        // mpv echoes our writes; a stale pre-write value in between is not the user.
        XCTAssertEqual(state.receive(.audio("1")), [])
        XCTAssertEqual(state.receive(.audio("2")), [])
        XCTAssertEqual(state.receive(.subtitle("1")), [])
        // The user switches to English audio, then turns subtitles off.
        XCTAssertEqual(state.receive(.audio("3")), [.remember(.audio(TrackDescriptor(language: "en", title: "english")))])
        XCTAssertEqual(state.receive(.audio("3")), [], "no duplicate records")
        XCTAssertEqual(state.receive(.subtitle("no")), [.remember(.subtitlesOff)])
        XCTAssertEqual(state.receive(.tracks(tracks)), [], "never re-applies over the user's choice")
    }

    func testNoWriteWhenMpvAlreadyChoseRightAndUserChangeIsStillSeen() {
        var state = TrackSelectionState(preferences: preferences, remembering: true)
        _ = state.loaded(nil)
        _ = state.receive(.audio("2"))
        _ = state.receive(.subtitle("1"))
        XCTAssertEqual(state.receive(.tracks(tracks)), [], "mpv's alang already matched")
        XCTAssertEqual(state.receive(.audio("1")).count, 1, "no unanswered write hides the change")
    }

    func testRememberedChoiceWaitsForMemoryAndBeatsPreferences() {
        var state = TrackSelectionState(preferences: preferences, remembering: true)
        _ = state.receive(.tracks(tracks)); _ = state.receive(.audio("1"))
        XCTAssertEqual(state.receive(.subtitle("no")), [], "memory not loaded yet")
        XCTAssertEqual(state.loaded(RememberedTracks(audio: TrackDescriptor(language: "hi"), subtitlesOff: true)), [])
    }

    func testLateExternalSubtitleFillsAMissingSubtitleButNotAfterTheUserChose() {
        var state = TrackSelectionState(preferences: preferences, remembering: false)
        let noSubs = Array(tracks.prefix(3))
        _ = state.loaded(nil); _ = state.receive(.audio("2")); _ = state.receive(.subtitle("no"))
        XCTAssertEqual(state.receive(.tracks(noSubs)), [])
        let added = noSubs + [MpvTrack(id: 4, kind: .sub, lang: "eng", title: "English", external: true)]
        XCTAssertEqual(state.receive(.tracks(added)), [.set("sid", "4")])
        XCTAssertEqual(state.receive(.subtitle("4")), [])

        var chose = TrackSelectionState(preferences: preferences, remembering: false)
        _ = chose.loaded(nil); _ = chose.receive(.audio("2")); _ = chose.receive(.subtitle("no")); _ = chose.receive(.tracks(noSubs))
        XCTAssertEqual(chose.receive(.subtitle("no")), [], "same value is no change")
        _ = chose.receive(.subtitle("5"))
        XCTAssertEqual(chose.receive(.tracks(added)), [], "the user's pick stands")
    }

    func testMoviesAndDisabledMemoryNeverRecordAndUnlabelledDroppedSubsAreNotRemembered() {
        var movie = TrackSelectionState(preferences: preferences, remembering: false)
        _ = movie.loaded(nil); _ = movie.receive(.audio("2")); _ = movie.receive(.subtitle("1")); _ = movie.receive(.tracks(tracks))
        XCTAssertEqual(movie.receive(.audio("3")), [])

        var show = TrackSelectionState(preferences: preferences, remembering: true)
        let dropped = tracks + [MpvTrack(id: 9, kind: .sub, title: "episode.srt", external: true)]
        _ = show.loaded(nil); _ = show.receive(.audio("2")); _ = show.receive(.subtitle("1")); _ = show.receive(.tracks(dropped))
        XCTAssertEqual(show.receive(.subtitle("9")), [])
    }

    func testSourceSwitchReappliesWithTheSessionChoiceEvenForMovies() {
        var state = TrackSelectionState(preferences: preferences, remembering: false)
        _ = state.loaded(nil); _ = state.receive(.audio("2")); _ = state.receive(.subtitle("1")); _ = state.receive(.tracks(tracks))
        XCTAssertEqual(state.receive(.audio("3")), [], "movies keep the choice in the session only")
        XCTAssertEqual(state.receive(.fileEnded), [])
        // The quick-start pick is a different release: English is now track 1.
        let next = [MpvTrack(id: 1, kind: .audio, lang: "eng", title: "English"), MpvTrack(id: 2, kind: .audio, lang: "tel", title: "Telugu"),
                    MpvTrack(id: 1, kind: .sub, lang: "eng", title: "English")]
        XCTAssertEqual(state.receive(.tracks(next)), [.set("aid", "1")], "mpv kept id 3 from the old file; the choice is English")
        XCTAssertEqual(state.receive(.audio("1")), [])
        XCTAssertEqual(state.receive(.fileEnded), [])
        XCTAssertEqual(state.receive(.fileEnded), [], "a second end-file before a new list is harmless")
    }

    func testJustAddedCaptionIsRememberedWhenItsTrackArrivesAfterTheSid() {
        var state = TrackSelectionState(preferences: preferences, remembering: true)
        _ = state.loaded(nil); _ = state.receive(.audio("2")); _ = state.receive(.subtitle("1")); _ = state.receive(.tracks(tracks))
        // mpv reports sid=7 (an addon caption) before the track list that contains it.
        XCTAssertEqual(state.receive(.subtitle("7")), [])
        let added = tracks + [MpvTrack(id: 7, kind: .sub, lang: "hin", title: "Hindi (addon)", external: true)]
        XCTAssertEqual(state.receive(.tracks(added)),
                       [.remember(.subtitle(TrackDescriptor(language: "hi", title: "hindi (addon)")))])
        XCTAssertEqual(state.receive(.tracks(added)), [], "once")
    }

    func testRememberedSubtitleThatArrivesLateIsSelected() {
        var state = TrackSelectionState(preferences: preferences, remembering: true)
        let noHindi = tracks
        _ = state.receive(.audio("2")); _ = state.receive(.subtitle("1")); _ = state.receive(.tracks(noHindi))
        XCTAssertEqual(state.loaded(RememberedTracks(subtitle: TrackDescriptor(language: "hi"))), [], "English for now")
        let late = noHindi + [MpvTrack(id: 4, kind: .sub, lang: "hin", title: "Hindi", external: true)]
        XCTAssertEqual(state.receive(.tracks(late)), [.set("sid", "4")])
    }

    func testValuesSeenWhileMemoryLoadsAreMpvsNotTheUsers() {
        var state = TrackSelectionState(preferences: preferences, remembering: true)
        _ = state.receive(.audio("2")); _ = state.receive(.subtitle("1")); _ = state.receive(.tracks(tracks))
        // Not applied yet (memory loading): mpv's own switching is neither written over nor recorded.
        XCTAssertEqual(state.receive(.audio("3")), [])
        XCTAssertEqual(state.loaded(RememberedTracks(audio: TrackDescriptor(language: "hi"))), [.set("aid", "1")])
        XCTAssertEqual(state.remembered?.audio?.language, "hi")
    }

    func testUserTurningAudioOffIsNotRemembered() {
        var state = TrackSelectionState(preferences: preferences, remembering: true)
        _ = state.loaded(nil); _ = state.receive(.audio("2")); _ = state.receive(.subtitle("1")); _ = state.receive(.tracks(tracks))
        XCTAssertEqual(state.receive(.audio("no")), [])
    }

    func testPlanRemembersOnlySeriesWithAProfileAndTheSettingOn() {
        var settings = PlaybackSettings()
        settings.preferredAudioLanguage = "original"; settings.preferredSubtitleLanguage = "en"
        let profile = UUID()
        let episode = PlaybackIdentity(itemID: "tt-show", mediaType: .series, title: "Show", season: 2, episode: 3,
                                       resumeSeconds: 0, originalLanguage: "te")
        let plan = TrackAutoSelector.plan(identity: episode, profileID: profile, settings: settings, device: ["en-US"])
        XCTAssertEqual(plan.memory, .init(itemID: "tt-show", season: 2, profileID: profile))
        XCTAssertEqual(plan.preferences.audio.first, "te", "original language comes from the title")
        XCTAssertNil(TrackAutoSelector.plan(identity: episode, profileID: nil, settings: settings).memory, "no profile, no memory")
        var movie = episode; movie.mediaType = .movie
        XCTAssertNil(TrackAutoSelector.plan(identity: movie, profileID: profile, settings: settings).memory)
        settings.rememberTrackChoices = false
        XCTAssertNil(TrackAutoSelector.plan(identity: episode, profileID: profile, settings: settings).memory)
    }

    func testSelectorEventMappingIgnoresUnrelatedProperties() {
        XCTAssertEqual(TrackAutoSelector.event(name: "aid", value: NSNumber(value: 2)), .audio("2"))
        XCTAssertEqual(TrackAutoSelector.event(name: "sid", value: kCFBooleanFalse), .subtitle("no"))
        XCTAssertEqual(TrackAutoSelector.event(name: "end-file", value: "redirect"), .fileEnded)
        XCTAssertEqual(TrackAutoSelector.event(name: "track-list", value: nil), .tracks([]))
        XCTAssertNil(TrackAutoSelector.event(name: "playback-time", value: 12.0))
        XCTAssertNil(TrackAutoSelector.event(name: "playback-restart", value: nil))
    }

    func testPropertyValuesFromMpvJSON() {
        XCTAssertEqual(TrackSelectionState.propertyValue(NSNumber(value: 3)), "3")
        XCTAssertEqual(TrackSelectionState.propertyValue(kCFBooleanFalse), "no")
        XCTAssertEqual(TrackSelectionState.propertyValue("no"), "no")
        XCTAssertEqual(TrackSelectionState.propertyValue(nil), "no")
    }
}
