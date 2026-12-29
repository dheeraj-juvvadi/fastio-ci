import Combine
import SwiftUI

// MARK: - Playback (source settings/PlaybackSettingsPage.kt)
//
// Source section order: PLAYER, SUBTITLE AND AUDIO, SUBTITLE RENDERING,
// [P2P], STREAM SELECTION, STREAM AUTO-PLAY, DECODER (buffering + VOD cache),
// SKIP SEGMENTS, NEXT EPISODE.
//
// The buffering knobs here are the real ones this build's player reads
// (player/src/cache.rs, player/src/engine.rs), not invented controls:
//   NVP_CACHE_SECS, NVP_CACHE_ON_DISK, NVP_CACHE_DIR, NVP_HOT_MB,
//   NVP_COLD_MB, NVP_AHEAD_MB, NVP_CONNS, NVP_VD_THREADS.

struct PlaybackSettingsScreen: View {
    let onBack: () -> Void
    var subtitlesOnly = false
    @Environment(\.settingsLedger) private var ledger
    @Environment(\.nuvioPlaybackSection) private var desktopSection
    var onOpenStreams: (() -> Void)? = nil
    /// Playback and debrid edits publish on their small domain stores, so only
    /// this screen re-renders (audit A1). Writes still pass through `Settings`.
    private let settings = Settings.shared
    @ObservedObject private var audioRoute = OutputAudioRoute.shared
    @ObservedObject private var playbackStore = PlaybackStore.shared
    @ObservedObject private var debridStore = DebridStore.shared
    @State private var languagePicker: LanguagePickerTarget?
    @State private var showingStreams = false
    @State private var showingShortcuts = false
    @State private var shortcutProfile: UUID?
    @State private var torrentCacheMessage: String?
    @State private var showingOtherLanguages = false
    /// Other languages when the sheet opened; one undo entry per sheet visit.
    @State private var otherLanguagesAtOpen: (profile: UUID?, codes: [String])?
    @State private var rememberedShows: RememberedTrackShows?
    @State private var memoryRevision = 0

    var body: some View {
        SettingsPageChrome(title: desktopSection?.title ?? (subtitlesOnly ? "Subtitles" : "Playback"), onBack: onBack) {
            if let desktopSection {
                switch desktopSection {
                case .player: playerSection
                case .streamSelection:
                    streamSelectionSection
                    StreamsSettingsScreen()
                    if let onOpenStreams {
                        SettingsGroup {
                            SettingsNavigationRow(title: "Stream display", subtitle: "Size badges, placement and addon logos.",
                                                  action: onOpenStreams)
                        }
                    }
                case .upNext: nextEpisodeSection
                case .skipSegments: skipSection
                case .interface:
                    interfaceSection
                    keyboardSection
                case .audio: audioSection
                case .subtitles:
                    subtitleLanguageSection
                    subtitleRenderingSection
                case .video: videoSection
                case .buffer: decoderSection
                case .p2p: torrentSection
                }
            } else if ledger != nil {
                if subtitlesOnly {
                    ledgerSection(.style) { subtitleRenderingSection }
                    ledgerSection(.languages) { subtitleLanguageSection }
                    ledgerSection(.audio) { audioSection }
                } else {
                    ledgerSection(.start) { playerSection }
                    ledgerSection(.quality) { streamSelectionSection }
                    ledgerSection(.buffer) { decoderSection }
                    ledgerSection(.skip) { skipSection }
                    ledgerSection(.nextEpisode) { nextEpisodeSection }
                    ledgerSection(.torrents) { torrentSection }
                    ledgerSection(.keyboard) {
                        interfaceSection
                        keyboardSection
                    }
                }
            } else if subtitlesOnly {
                subtitleLanguageSection
                audioSection
                subtitleRenderingSection
            } else {
                playerSection
                interfaceSection
                keyboardSection
                torrentSection
                streamSelectionSection
                autoPlaySection
                decoderSection
                subtitleLanguageSection
                audioSection
                skipSection
                nextEpisodeSection
            }
        }
        .onReceive(settings.$activeProfileID.dropFirst()) { _ in
            showingShortcuts = false
            // Sheets edit the profile they opened on; a switch closes them.
            otherLanguagesAtOpen = nil
            showingOtherLanguages = false
            languagePicker = nil
            memoryRevision += 1
        }
        // One read when the page appears and on profile switch; nothing runs while hidden.
        .task(id: memoryRevision) {
            if let desktopSection, desktopSection != .subtitles, desktopSection != .audio { return }
            guard subtitlesOnly || ledger == nil || desktopSection != nil else { return }
            let shows = await RememberedTracksControl.count(for: settings.activeProfileID)
            if !Task.isCancelled, shows != rememberedShows { rememberedShows = shows }
        }
        .sheet(isPresented: $showingOtherLanguages, onDismiss: recordOtherLanguagesEdit) {
            OtherLanguagesSheet(selected: settings.playback.otherLanguages,
                                leading: OtherLanguagesSummary.leading(settings.playback)) { codes in
                guard otherLanguagesAtOpen?.profile == settings.activeProfileID else { return }
                settings.playback.otherLanguages = codes
            }
        }
        .sheet(isPresented: $showingShortcuts) {
            PlayerShortcutsEditor(profileID: shortcutProfile)
        }
        .sheet(isPresented: $showingStreams) {
            StreamsSettingsScreen(onBack: { showingStreams = false })
                .environment(\.settingsEmbeddedPage, false)
                .environment(\.settingsInlinePage, false)
        }
        .sheet(item: $languagePicker) { target in
            LanguagePickerSheet(title: target.title, options: target.options, selected: target.current(in: settings.playback)) { code in
                let binding = languageBinding(target)
                if let ledger {
                    // Recorded like any ledger edit, so ⌘Z and Reset can take it back.
                    if let edit = SettingsLedgerEdit.apply(code, to: binding) { ledger.record(target.title, edits: [edit]) }
                } else {
                    binding.wrappedValue = code
                }
            }
        }
    }

    private func languageBinding(_ target: LanguagePickerTarget) -> Binding<String> {
        Binding(get: { target.current(in: settings.playback) }, set: { code in
            var preferences = settings.playback
            target.apply(code, to: &preferences)
            if preferences != settings.playback { settings.playback = preferences }
        })
    }

    private func openOtherLanguages() {
        otherLanguagesAtOpen = (settings.activeProfileID, settings.playback.otherLanguages)
        showingOtherLanguages = true
    }

    private func recordOtherLanguagesEdit() {
        defer { otherLanguagesAtOpen = nil }
        guard let ledger, let before = otherLanguagesAtOpen, before.profile == settings.activeProfileID,
              let edit = SettingsLedgerEdit.capturing(before.codes, in: field(\.otherLanguages)) else { return }
        ledger.record("Other languages", edits: [edit])
    }

    private func forgetRememberedTracks() {
        guard let shows = RememberedTracksControl.visible(rememberedShows, activeProfile: settings.activeProfileID) else { return }
        Task {
            guard let cleared = await RememberedTracksControl.forget(shows, activeProfile: settings.activeProfileID) else { return }
            if settings.activeProfileID == cleared.profile { rememberedShows = cleared }
        }
    }

    private func ledgerSection<Content: View>(_ chapter: SettingsChapter, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .environment(\.settingsEditChapter, chapter).id(chapter)
    }

    /// Nuvio's desktop "Player interface" rows (`PlaybackInterfaceSettings.kt`).
    /// The player applies them; Android-only rows are left out.
    private var interfaceSection: some View {
        let external = settings.playback.externalPlayerEnabled
        let ui = settings.playback.playerInterface
        return SettingsSection(title: ledger == nil && desktopSection == nil ? "Player interface" : "Interface") {
            SettingsGroup {
                if desktopSection != nil { loadingOverlayRow }
                SettingsSwitchRow(title: "Show loading status",
                    subtitle: "Display step-by-step progress while the player is initializing.",
                    isOn: interfaceField(\.showPlayerLoadingStatus))
                SettingsSwitchRow(title: "Pause overlay",
                    subtitle: "Show details overlay after 5 seconds while paused.",
                    isOn: interfaceField(\.pauseOverlayEnabled))
                SettingsSwitchRow(title: "Content warnings",
                    subtitle: "Show guidance at playback start. This sends the title’s IMDb ID to Tiffara.",
                    isOn: interfaceField(\.showParentalGuide))
                SettingsSwitchRow(title: "Hold to speed",
                    subtitle: "Press and hold on the video to temporarily boost playback speed.",
                    isOn: interfaceField(\.holdToSpeedEnabled), enabled: !external)
                if ui.holdToSpeedEnabled && !external {
                    SettingsPreferencePicker("Hold speed", selection: Binding(
                        get: { PlayerInterfacePreferences.clampHoldSpeed(settings.playback.playerInterface.holdToSpeedValue) },
                        set: { value in
                            let speed = PlayerInterfacePreferences.clampHoldSpeed(value)
                            if settings.playback.playerInterface.holdToSpeedValue != speed {
                                settings.playback.playerInterface.holdToSpeedValue = speed
                            }
                        })) {
                        ForEach(PlayerInterfacePreferences.holdSpeeds, id: \.self) {
                            Text(PlayerInterfacePreferences.speedLabel($0)).tag($0)
                        }
                    }
                }
                SettingsSwitchRow(title: "Show chapters",
                    subtitle: "Mark the chapters of the video on the progress bar and list them in the player.",
                    isOn: interfaceField(\.chaptersEnabled), enabled: !external)
                SettingsSwitchRow(title: "Show chapter title",
                    subtitle: "Show the name of the current chapter above the progress bar.",
                    isOn: interfaceField(\.chapterTitleEnabled), enabled: !external && ui.chaptersEnabled)
            }
        }
    }

    private func interfaceField(_ keyPath: WritableKeyPath<PlayerInterfacePreferences, Bool>) -> Binding<Bool> {
        Binding(
            get: { settings.playback.playerInterface[keyPath: keyPath] },
            set: { if settings.playback.playerInterface[keyPath: keyPath] != $0 { settings.playback.playerInterface[keyPath: keyPath] = $0 } }
        )
    }

    private var keyboardSection: some View {
        SettingsControlSection(title: "Keyboard") {
            SettingsNavigationRow(title: "Player shortcuts") {
                shortcutProfile = settings.activeProfileID
                showingShortcuts = true
            }
        }
    }

    // MARK: Bindings

    private var playback: Binding<PlaybackSettings> {
        Binding(get: { playbackStore.settings }, set: { settings.playback = $0 })
    }

    private func field<T>(_ keyPath: WritableKeyPath<PlaybackSettings, T>) -> Binding<T> {
        Binding(
            get: { settings.playback[keyPath: keyPath] },
            set: { settings.playback[keyPath: keyPath] = $0 }
        )
    }

    private var torrentSection: some View {
        SettingsSection(title: ledger == nil ? "Peer-to-peer playback" : "Torrents") {
            SettingsGroup {
                SettingsSwitchRow(title: "Play torrents directly",
                    subtitle: "Use BitTorrent peers for magnet and info-hash sources. Peers can see your IP address.",
                    isOn: field(\.torrent.enabled))
                if playbackStore.settings.torrent.enabled {
                    SettingsSwitchRow(title: "Upload pieces to peers", isOn: field(\.torrent.upload))
                    SettingsPreferencePicker("Torrent profile", selection: field(\.torrent.profile)) {
                        ForEach(TorrentPreferences.Profile.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                    }
                    SettingsPreferencePicker("Torrent disk cache", selection: field(\.torrent.cache)) {
                        ForEach(TorrentPreferences.Cache.allCases, id: \.self) { value in
                            Text(value == .memory ? "No retained disk cache" : "\(value.rawValue) GiB").tag(value)
                        }
                    }
                    SettingsSwitchRow(title: "Hide torrent statistics",
                        subtitle: "Hide peer count and transfer rate in the player.", isOn: field(\.torrent.hideStatistics))
                }
                SettingsStaticRow(title: "Torrent cache", subtitle: torrentCacheMessage ?? "Remove this profile’s downloaded pieces and torrent state.") {
                    SettingsDangerButton(title: "Clear", confirmationTitle: "Click again to clear") {
                        guard let profile = settings.activeProfileID else { return }
                        Task {
                            do { try await TorrentEngine.shared.clearCache(profile: profile); torrentCacheMessage = "Cleared." }
                            catch { torrentCacheMessage = (error as? TorrentPlaybackError)?.errorDescription ?? "Could not clear the cache." }
                        }
                    }
                }
            }
        }
    }

    // MARK: PLAYER

    private var loadingOverlayRow: some View {
        SettingsSwitchRow(title: "Show loading overlay",
                          subtitle: "Display the loading state while the stream starts.",
                          isOn: field(\.showLoadingOverlay))
    }

    private var preferCachedRow: some View {
        SettingsSwitchRow(title: "Prefer cached streams", subtitle: "Prefer instantly playable debrid results.",
                          isOn: Binding(get: { debridStore.settings.useCachedStreams },
                                        set: { settings.debrid.useCachedStreams = $0 }))
    }

    private var playerSection: some View {
        SettingsSection(title: ledger == nil ? "Starting playback" : "Start") {
            SettingsGroup {
                SettingsPreferencePicker("Video sizing", selection: field(\.videoSizing)) {
                    ForEach(VideoSizing.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if desktopSection == nil { loadingOverlayRow }
                SettingsSwitchRow(
                    title: "Play inside Fastio",
                    subtitle: "Use the app's built-in libmpv window instead of a separate player process.",
                    isOn: field(\.embeddedPlayerEnabled)
                )
                TheaterSettingsRow(isOn: field(\.theaterMode))
                PhoneRemoteSettingsRow()
                SettingsSwitchRow(
                    title: "Use external player",
                    subtitle: "Open the resolved link in the default system player.",
                    isOn: field(\.externalPlayerEnabled)
                )
                SettingsSwitchRow(
                    title: "Always resume",
                    subtitle: "Continue from the last saved position.",
                    isOn: field(\.alwaysResume)
                )
                SettingsSwitchRow(
                    title: "Pause on lock or display sleep",
                    subtitle: "Playback stays paused when you return.",
                    isOn: field(\.pauseOnLockOrDisplaySleep)
                )
                if ledger == nil && desktopSection == nil { preferCachedRow }
            }
        }
    }

    // MARK: SUBTITLE AND AUDIO

    private var audioSection: some View {
        SettingsSection(title: "Audio") {
            SettingsGroup {
                SettingsValueRow(
                    title: "Preferred audio language",
                    value: LanguageCatalog.label(for: settings.playback.preferredAudioLanguage),
                    action: { languagePicker = .audioPrimary }
                )
                SettingsValueRow(
                    title: "Secondary audio language",
                    value: LanguageCatalog.label(for: settings.playback.secondaryPreferredAudioLanguage),
                    action: { languagePicker = .audioSecondary }
                )
                SettingsSwitchRow(title: "Remember audio delay per output", subtitle: "Keep a separate audio offset for each speaker or headset on this Mac.",
                    isOn: Binding(get: { playbackStore.settings.trackPreferences.rememberDeviceDelay == true },
                                  set: { settings.playback.trackPreferences.rememberDeviceDelay = $0 }))
                if playbackStore.settings.trackPreferences.rememberDeviceDelay == true {
                    SettingsSliderRow(title: "Current output delay", value: Binding(
                        get: { playbackStore.settings.trackPreferences.delay(for: audioRoute.key) },
                        set: { settings.playback.trackPreferences.remember(delay: $0, output: audioRoute.key) }),
                        range: -5...5, step: 0.05) { String(format: "%+.2f s", $0) }
                        .disabled(audioRoute.key == nil)
                }
                SettingsSwitchRow(title: "Downmix audio", subtitle: "Choose the channel layout for Fastio’s player.",
                                  isOn: field(\.trackPreferences.downmix))
                    .disabled(settings.playback.externalPlayerEnabled)
                if settings.playback.trackPreferences.downmix {
                    SettingsPreferencePicker("Output channels", selection: field(\.trackPreferences.layout)) {
                        ForEach(FastioAudioLayout.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    SettingsPreferenceToggle("Maintain original volume", isOn: field(\.trackPreferences.maintainVolume))
                }
            }
        }
    }

    private var subtitleLanguageSection: some View {
        SettingsSection(title: "Languages") {
            SettingsGroup {
                SettingsValueRow(
                    title: "Preferred subtitle language",
                    value: LanguageCatalog.label(for: settings.playback.preferredSubtitleLanguage),
                    action: { languagePicker = .subtitlePrimary }
                )
                SettingsValueRow(
                    title: "Secondary subtitle language",
                    value: LanguageCatalog.label(for: settings.playback.secondaryPreferredSubtitleLanguage),
                    action: { languagePicker = .subtitleSecondary }
                )
                SettingsSwitchRow(
                    title: "Show preferred subtitles only",
                    subtitle: "Hide other subtitle tracks in the picker.",
                    isOn: field(\.showPreferredSubtitlesOnly)
                )
                SettingsSwitchRow(title: "Forced subtitles for matching audio",
                    subtitle: "When audio matches your subtitle language, show only forced captions.",
                    isOn: field(\.trackPreferences.forcedWhenAudioMatches))
                SettingsSwitchRow(title: "Strip hearing-impaired captions",
                    subtitle: "Remove supported speaker and sound-effect annotations from text subtitles.",
                    isOn: field(\.trackPreferences.stripSDH))
                SettingsValueRow(
                    title: "Other languages",
                    value: OtherLanguagesSummary.label(playbackStore.settings.otherLanguages),
                    action: openOtherLanguages
                )
                .accessibilityHint("Ranks more audio and subtitle languages after your preferred ones")
                let shows = RememberedTracksControl.visible(rememberedShows, activeProfile: settings.activeProfileID)
                SettingsSwitchRow(title: "Remember track changes per show",
                                  subtitle: shows?.fact,
                                  isOn: field(\.rememberTrackChoices))
                    .accessibilityHint("Audio and subtitle changes in a series are reused for its later episodes")
                if let shows, shows.count > 0 {
                    SettingsStaticRow(title: "Forget remembered tracks",
                                      subtitle: [shows.fact, settings.activeProfile?.name].compactMap { $0 }.joined(separator: " · ")) {
                        SettingsDangerButton(title: "Forget", confirmationTitle: "Click again to forget",
                                             action: forgetRememberedTracks)
                    }
                    .accessibilityHint("Shows follow your language preferences again. This profile only.")
                }
            }
        }
    }

    // MARK: SUBTITLE RENDERING

    @State private var subtitleFormat = "Standard"
    private var editingASS: Bool { subtitleFormat == "ASS/SSA" }

    private var editedStyle: SubtitleStyle {
        get { editingASS ? settings.playback.effectiveASSStyle : settings.playback.subtitleStyle }
        nonmutating set {
            guard newValue != editedStyle else { return }
            var playback = settings.playback
            if editingASS {
                playback.assSubtitleStyle = newValue
            } else {
                if playback.assSubtitleStyle == nil { playback.assSubtitleStyle = playback.subtitleStyle }
                playback.subtitleStyle = newValue
            }
            settings.playback = playback
        }
    }

    private var subtitleRenderingSection: some View {
        SettingsSection(title: ledger == nil ? "Subtitle rendering" : "Style") {
            SettingsGroup {
                SettingsStaticRow(title: "Subtitle format", subtitle: nil, trailing: {
                    SettingsSegmentedControl(options: ["Standard", "ASS/SSA"], selection: $subtitleFormat,
                        label: { NuvioText.string($0) })
                })
                if editingASS {
                    SettingsSwitchRow(
                        title: "Customize ASS/SSA styling",
                        subtitle: "Keep the file’s own styling unless you enable this. Size and delay always apply.",
                        isOn: Binding(get: { editedStyle.customizeASS }, set: { editedStyle.customizeASS = $0 })
                    )
                }
                SettingsSliderRow(
                    title: "Subtitle size",
                    value: Binding(
                        get: { Double(editedStyle.fontSize) },
                        set: { editedStyle.fontSize = Int($0) }
                    ),
                    range: 50...200,
                    step: 5
                ) { "\(Int($0))%" }
                SettingsSliderRow(
                    title: "Vertical offset",
                    value: Binding(
                        get: { editedStyle.bottomOffset },
                        set: { editedStyle.bottomOffset = $0 }
                    ),
                    range: 0...200,
                    step: 5
                ) { "\(Int($0))" }
                if !editingASS || editedStyle.customizeASS {
                    SettingsSwitchRow(
                        title: "Background",
                        subtitle: "Draw a box behind subtitle text.",
                        isOn: Binding(
                            get: { editedStyle.backgroundEnabled },
                            set: { editedStyle.backgroundEnabled = $0 }
                        )
                    )
                    if editedStyle.backgroundEnabled {
                        SettingsSliderRow(
                            title: "Background opacity",
                            value: Binding(
                                get: { editedStyle.backgroundOpacity },
                                set: { editedStyle.backgroundOpacity = $0 }
                            ),
                            range: 0...1,
                            step: 0.05
                        ) { "\(Int($0 * 100))%" }
                    }
                    SettingsSwitchRow(
                        title: "Outline",
                        subtitle: "Outline subtitle text for contrast.",
                        isOn: Binding(
                            get: { editedStyle.outlineEnabled },
                            set: { editedStyle.outlineEnabled = $0 }
                        )
                    )
                    if editedStyle.outlineEnabled {
                        SettingsSliderRow(
                            title: "Outline width",
                            value: Binding(
                                get: { editedStyle.outlineWidth },
                                set: { editedStyle.outlineWidth = $0 }
                            ),
                            range: 0...4,
                            step: 0.5
                        ) { String(format: "%.1f", $0) }
                    }
                    SettingsSwitchRow(
                        title: "Drop shadow",
                        subtitle: "Cast a shadow behind subtitle text.",
                        isOn: Binding(
                            get: { editedStyle.shadowEnabled },
                            set: { if editedStyle.shadowEnabled != $0 { editedStyle.shadowEnabled = $0 } }
                        )
                    )
                    if editedStyle.shadowEnabled {
                        SettingsSliderRow(
                            title: "Shadow opacity",
                            value: Binding(
                                get: { Double(editedStyle.shadowOpacity) },
                                set: { let v = min(100, max(0, Int($0.rounded())))
                                    if editedStyle.shadowOpacity != v { editedStyle.shadowOpacity = v } }
                            ),
                            range: 0...100,
                            step: 5
                        ) { "\(Int($0))%" }
                        SettingsSliderRow(
                            title: "Shadow size",
                            value: Binding(
                                get: { Double(editedStyle.shadowSize) },
                                set: { let v = min(8, max(1, Int($0.rounded())))
                                    if editedStyle.shadowSize != v { editedStyle.shadowSize = v } }
                            ),
                            range: 1...8,
                            step: 1
                        ) { "\(Int($0))" }
                    }
                }
                SettingsSliderRow(
                    title: "Subtitle delay",
                    value: Binding(
                        get: { editedStyle.delaySeconds },
                        set: { editedStyle.delaySeconds = $0 }
                    ),
                    range: -10...10,
                    step: 0.1
                ) { String(format: "%+.1fs", $0) }
            }
        }
    }

    static let qualityOptions = ["auto", "2160p", "1080p", "720p", "480p"]

    static func qualityLabel(_ code: String) -> String {
        code == "auto" ? "Auto" : code == "2160p" ? "4K" : code
    }

    // MARK: STREAM SELECTION

    private var streamSelectionSection: some View {
        SettingsSection(title: ledger == nil ? "Stream selection" : "Quality") {
            SettingsGroup {
                SettingsStaticRow(
                    title: "Preferred quality",
                    subtitle: ledger == nil ? "Preferred resolution when links offer several." : nil,
                    trailing: {
                        SettingsSegmentedControl(options: Self.qualityOptions, selection: Binding(
                            get: { settings.playback.preferQuality },
                            set: { settings.playback.preferQuality = $0 }
                        ), label: Self.qualityLabel)
                    }
                )
                SettingsSwitchRow(
                    title: "Reuse last link",
                    subtitle: "Re-open the last working link for the same episode (capped at 2 h 15 m for TorBox).",
                    isOn: field(\.reuseLastLink)
                )
                if settings.playback.reuseLastLink {
                    SettingsSliderRow(
                        title: "Last link cache duration",
                        value: Binding(
                            get: { Double(settings.playback.lastLinkCacheHours) },
                            set: { settings.playback.lastLinkCacheHours = Int($0) }
                        ),
                        range: 1...48,
                        step: 1
                    ) { "\(Int($0)) h" }
                }
                if desktopSection != nil { preferCachedRow }
                if ledger != nil { streamSelectionLink }

            }
        }
    }

    // MARK: STREAM AUTO-PLAY

    private var autoPlaySection: some View {
        SettingsSection(title: "Stream auto-play") {
            SettingsGroup {
                streamSelectionLink
            }
        }
    }

    private var streamSelectionLink: some View {
        SettingsNavigationRow(title: "Stream selection and autoplay", subtitle: "Sources · Streams") {
            if let onOpenStreams { onOpenStreams() }
            else { showingStreams = true }
        }
    }

    // MARK: DECODER / BUFFERING

    private var videoSection: some View {
        SettingsSection(title: "Video") {
            SettingsGroup {
                SettingsPreferencePicker("Video sizing", selection: field(\.videoSizing)) {
                    ForEach(VideoSizing.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                SettingsStaticRow(title: "Decoder priority", subtitle: "The built-in player tries supported hardware decoding first.") {
                    Text("Automatic").foregroundStyle(Theme.ink2)
                }
                decodeThreadsRow
            }
        }
    }

    private var decodeThreadsRow: some View {
        SettingsSliderRow(
            title: "Decode threads",
            subtitle: "Auto lets the player choose the number of threads for software decoding.",
            value: Binding(
                get: { Double(settings.playback.decodeThreads) },
                set: { settings.playback.decodeThreads = Int($0) }
            ),
            range: 0...16,
            step: 1
        ) { $0 == 0 ? "Auto" : "\(Int($0))" }
    }

    private var decoderSection: some View {
        SettingsSection(title: desktopSection?.title ?? (ledger == nil ? "Decoder" : "Buffer"), caption: ledger == nil && desktopSection == nil ? "Buffer and cache" : nil) {
            SettingsGroup {
                SettingsSwitchRow(
                    title: "Custom buffering",
                    subtitle: "Use the tiered stream cache with the budget below.",
                    isOn: field(\.bufferEngineEnabled)
                )
                SettingsSwitchRow(
                    title: "VOD cache",
                    subtitle: "Keep watched video on disk for rewind and re-watch.",
                    isOn: field(\.vodCacheEnabled)
                )
                SettingsStaticRow(
                    title: "Cache profile",
                    subtitle: "Ceiling for the RAM cache window.",
                    trailing: {
                        Picker("", selection: Binding(
                            get: { settings.playback.bufferingProfile },
                            set: { settings.playback.bufferingProfile = $0 }
                        )) {
                            ForEach(PlaybackSettings.BufferingProfile.allCases, id: \.self) { profile in
                                Text(profile.label).tag(profile)
                            }
                        }
                        .labelsHidden().pickerStyle(.menu).buttonStyle(.plain)
                        .frame(width: 150)
                        .font(FFont.caption.weight(.semibold))
                        .padding(.horizontal, 12).frame(minHeight: 32)
                        .fGlass(Capsule(), style: .flat)
                        .accessibilityLabel("Cache profile")
                    }
                )
                if settings.playback.bufferEngineEnabled {
                    SettingsSliderRow(
                        title: "Cache seconds",
                        subtitle: "Seconds of video kept ahead of the playhead.",
                        value: Binding(
                            get: { Double(settings.playback.cacheSeconds) },
                            set: { settings.playback.cacheSeconds = Int($0) }
                        ),
                        range: 15...600,
                        step: 15
                    ) { "\(Int($0)) s" }
                    SettingsSliderRow(
                        title: "Read-ahead window",
                        value: Binding(
                            get: { Double(settings.playback.readAheadMB) },
                            set: { settings.playback.readAheadMB = Int($0) }
                        ),
                        range: 64...4096,
                        step: 64
                    ) { "\(Int($0)) MB" }
                    SettingsSliderRow(
                        title: "Parallel connections",
                        subtitle: "Origin sockets the cache may use.",
                        value: Binding(
                            get: { Double(settings.playback.connectionCount) },
                            set: { settings.playback.connectionCount = Int($0) }
                        ),
                        range: 1...24,
                        step: 1
                    ) { "\(Int($0))" }
                    SettingsSliderRow(
                        title: "Connection ceiling",
                        subtitle: "Hard cap across every stream the cache fetches.",
                        value: Binding(
                            get: { Double(settings.playback.maxConnections) },
                            set: { settings.playback.maxConnections = Int($0) }
                        ),
                        range: 1...64,
                        step: 1
                    ) { "\(Int($0))" }
                    SettingsSliderRow(
                        title: "Fetch chunk size",
                        subtitle: "Larger chunks use fewer requests but burst harder.",
                        value: Binding(
                            get: { Double(settings.playback.chunkMB) },
                            set: { settings.playback.chunkMB = Int($0) }
                        ),
                        range: 2...64,
                        step: 2
                    ) { "\(Int($0)) MB" }
                    SettingsSwitchRow(
                        title: "Cache on disk",
                        subtitle: "Spill the hot cache to disk instead of RAM.",
                        isOn: field(\.cacheOnDisk)
                    )
                    if settings.playback.cacheOnDisk {
                        SettingsInfoRow(text: settings.playback.cacheDirectory.isEmpty
                            ? "Cache directory: player default"
                            : "Cache directory: \(settings.playback.cacheDirectory)")
                    }
                    if settings.playback.vodCacheEnabled {
                        SettingsSliderRow(
                            title: "VOD cache size",
                            value: Binding(
                                get: { Double(settings.playback.vodCacheSizeMB) },
                                set: { settings.playback.vodCacheSizeMB = Int($0) }
                            ),
                            range: 512...32768,
                            step: 512
                        ) { "\(Int($0)) MB" }
                    }
                }
                if desktopSection == nil { decodeThreadsRow }
            }
        }
    }

    // MARK: SKIP SEGMENTS

    private var skipSection: some View {
        SettingsSection(title: ledger == nil ? "Skip segments" : "Skip") {
            SettingsGroup {
                SettingsSwitchRow(
                    title: "Skip intro, outro and recap",
                    subtitle: "Show skip controls during marked segments.",
                    isOn: field(\.skipSegmentsEnabled)
                )
                if settings.playback.skipSegmentsEnabled {
                    SettingsSwitchRow(title: "Auto-skip intros", isOn: field(\.skipIntroEnabled))
                    SettingsSwitchRow(title: "Auto-skip recaps", isOn: field(\.skipRecap))
                    SettingsSwitchRow(title: "Auto-skip outros", isOn: field(\.skipOutro))
                }
            }
        }
    }

    // MARK: NEXT EPISODE

    private var nextEpisodeSection: some View {
        SettingsSection(title: "Next episode") {
            SettingsGroup {
                SettingsSwitchRow(
                    title: "Auto-play next episode",
                    subtitle: "Start the next episode when the current one ends.",
                    isOn: field(\.autoplayNextEpisode)
                )
                if settings.streamSelection.autoplayMode == .manual && settings.playback.autoplayNextEpisode {
                    SettingsSwitchRow(title: "Allow a different release",
                        subtitle: "When a matching release is missing, use another eligible source.",
                        isOn: field(\.upNext.allowManualFallback))
                }
                if settings.playback.autoplayNextEpisode {
                    SettingsSwitchRow(title: "Are you still watching?",
                        subtitle: "Ask after consecutive auto-played episodes.",
                        isOn: field(\.upNext.stillWatching))
                    if settings.playback.upNext.stillWatching {
                        SettingsSliderRow(
                            title: "Episode threshold",
                            value: Binding(
                                get: { Double(settings.playback.upNext.stillWatchingThreshold) },
                                set: { let v = StillWatching.clamp(Int($0.rounded()))
                                    if settings.playback.upNext.stillWatchingThreshold != v { settings.playback.upNext.stillWatchingThreshold = v } }
                            ),
                            range: Double(StillWatching.thresholds.lowerBound)...Double(StillWatching.thresholds.upperBound),
                            step: 1
                        ) { "\(Int($0))" }
                    }
                }
                SettingsSwitchRow(title: "Prefer the same release group",
                    subtitle: "Match the group and provider from the episode you just watched.", isOn: field(\.upNext.preferGroup))
                if settings.playback.upNext.preferGroup {
                    SettingsSwitchRow(title: "Remember the release group",
                        subtitle: "Reuse this profile’s last confirmed group for the series when available.",
                        isOn: field(\.upNext.reuseGroup))
                }
                SettingsPreferencePicker("Show Up next", selection: field(\.upNext.mode)) {
                    Text("By percentage").tag(UpNextPreferences.Mode.percentage)
                    Text("By time remaining").tag(UpNextPreferences.Mode.minutes)
                }
                if settings.playback.upNext.mode == .percentage {
                    SettingsPreferencePicker("Episode watched", selection: field(\.upNext.percentage)) {
                        ForEach(Array(stride(from: 97.0, through: 100, by: 0.5)), id: \.self) { value in
                            Text("\(value.formatted())%").tag(value)
                        }
                    }
                } else {
                    SettingsPreferencePicker("Minutes remaining", selection: field(\.upNext.minutes)) {
                        ForEach(Array(stride(from: 0.0, through: 3.5, by: 0.5)), id: \.self) { value in
                            Text("\(value.formatted()) min").tag(value)
                        }
                    }
                }
                SettingsSwitchRow(
                    title: "Preload next episode sources",
                    subtitle: "Find source options near the end while playback is healthy.",
                    isOn: field(\.preloadNextEpisodeSources)
                )
            }
        }
    }
}
