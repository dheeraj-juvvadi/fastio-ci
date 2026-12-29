import SwiftUI

@MainActor
enum SettingsLedgerFields {
    private static let settings = Settings.shared

    static let all: [SettingsLedgerField] = playback + subtitles + sources + appearance + system

    static func field(_ title: String, in chapter: SettingsChapter?) -> SettingsLedgerField? {
        guard let chapter else { return nil }
        return all.first { $0.chapter == chapter && $0.title == title }
    }

    private static func binding<Root, Value>(
        _ root: ReferenceWritableKeyPath<Settings, Root>, _ key: WritableKeyPath<Root, Value>
    ) -> Binding<Value> {
        Binding(get: { settings[keyPath: root][keyPath: key] }, set: {
            settings[keyPath: root][keyPath: key] = $0
        })
    }

    private static func field<Value: Equatable>(
        _ chapter: SettingsChapter, _ title: String, _ binding: Binding<Value>, _ defaultValue: Value,
        format: @escaping (Value) -> String
    ) -> SettingsLedgerField {
        SettingsLedgerField(chapter: chapter, title: title, binding: binding, defaultValue: defaultValue, format: format)
    }

    private static func editing<Value: Equatable>(
        _ binding: Binding<Value>, title: String, history: SettingsLedgerHistory
    ) -> Binding<Value> {
        Binding(get: { binding.wrappedValue }, set: { value in
            if let edit = SettingsLedgerEdit.apply(value, to: binding) { history.record(title, edits: [edit]) }
        })
    }

    private static func toggle(
        _ chapter: SettingsChapter, _ title: String, _ binding: Binding<Bool>, _ defaultValue: Bool,
        available: @escaping () -> Bool = { true }
    ) -> SettingsLedgerField {
        var item = field(chapter, title, binding, defaultValue) { $0 ? "On" : "Off" }
        item.isAvailable = available
        item.control = { history in
            AnyView(Toggle(title, isOn: editing(binding, title: title, history: history))
                .labelsHidden().toggleStyle(.switch).tint(.white).controlSize(.small))
        }
        return item
    }

    private static func choice<Value: Hashable>(
        _ chapter: SettingsChapter, _ title: String, _ binding: Binding<Value>, _ defaultValue: Value,
        _ options: [Value], label: @escaping (Value) -> String,
        available: @escaping () -> Bool = { true }
    ) -> SettingsLedgerField {
        var item = field(chapter, title, binding, defaultValue, format: label)
        item.isAvailable = available
        item.control = { history in
            AnyView(Picker(title, selection: editing(binding, title: title, history: history)) {
                ForEach(options, id: \.self) { Text(label($0)).tag($0) }
            }.labelsHidden().pickerStyle(.menu))
        }
        return item
    }

    private static func number(
        _ chapter: SettingsChapter, _ title: String, _ binding: Binding<Double>, _ defaultValue: Double,
        _ range: ClosedRange<Double>, step: Double, unit: String,
        available: @escaping () -> Bool = { true }
    ) -> SettingsLedgerField {
        let suffix = unit.isEmpty || unit == "%" ? unit : " \(unit)"
        let label: (Double) -> String = { "\($0.formatted(.number.precision(.fractionLength(0...2))))\(suffix)" }
        var item = field(chapter, title, binding, defaultValue, format: label)
        item.isAvailable = available
        item.control = { history in
            AnyView(SettingsLedgerSlider(title: title, value: binding, range: range, step: step, history: history)
                .frame(width: 108))
        }
        item.proposal = { input in
            let parts = input.split(separator: " ", maxSplits: 1)
            guard let raw = parts.first else { return nil }
            let unitSuffix = raw.hasSuffix("%") ? "%" : ""
            let explicitUnit = parts.count == 2 ? String(parts[1]) : unitSuffix
            guard explicitUnit.isEmpty || explicitUnit.caseInsensitiveCompare(unit) == .orderedSame,
                  let value = Double(raw.dropLast(unitSuffix.count)), range.contains(value),
                  abs((value - range.lowerBound) / step - ((value - range.lowerBound) / step).rounded()) < 1e-8 else {
                return nil
            }
            return SettingsLedgerProposal(value: label(value), number: value) { history in
                if let edit = SettingsLedgerEdit.apply(value, to: binding) { history.record(title, edits: [edit]) }
            }
        }
        return item
    }

    private static func integer<Root>(
        _ chapter: SettingsChapter, _ title: String, _ root: ReferenceWritableKeyPath<Settings, Root>,
        _ key: WritableKeyPath<Root, Int>, _ defaults: Root, _ range: ClosedRange<Double>, step: Double = 1, unit: String = "",
        available: @escaping () -> Bool = { true }
    ) -> SettingsLedgerField {
        let value = binding(root, key)
        return number(chapter, title, Binding(get: { Double(value.wrappedValue) }, set: { value.wrappedValue = Int($0) }),
                      Double(defaults[keyPath: key]), range, step: step, unit: unit, available: available)
    }

    private static func posterPreview<Value>(_ key: WritableKeyPath<PosterHoverPreferences, Value>) -> Binding<Value> {
        Binding(get: { settings.posters.previews[keyPath: key] }, set: {
            var preview = settings.posters.previews
            preview[keyPath: key] = $0
            settings.posters.hoverPreview = preview
        })
    }

    private static func posterDepth<Value>(_ key: WritableKeyPath<CardDepthStyle, Value>) -> Binding<Value> {
        Binding(get: { settings.posters.depth[keyPath: key] }, set: {
            var depth = settings.posters.depth
            depth[keyPath: key] = $0
            settings.posters.cardDepth = depth
        })
    }

    private static let play = PlaybackSettings()
    private static let look = AppearanceSettings()
    private static let stream = StreamSelectionSettings()
    private static let debrid = DebridSettings()
    private static let home = HomePreferences()
    private static let posters = PosterCustomization()
    private static let meta = MetaScreenSettings()

    private static var playback: [SettingsLedgerField] { [
        choice(.start, "Video sizing", binding(\.playback, \.videoSizing), play.videoSizing, VideoSizing.allCases, label: { $0.rawValue }),
        toggle(.start, "Show loading overlay", binding(\.playback, \.showLoadingOverlay), play.showLoadingOverlay),
        toggle(.start, "Play inside Fastio", binding(\.playback, \.embeddedPlayerEnabled), play.embeddedPlayerEnabled),
        toggle(.start, TheaterSetting.title, binding(\.playback, \.theaterMode), play.theaterMode),
        toggle(.start, "Use external player", binding(\.playback, \.externalPlayerEnabled), play.externalPlayerEnabled),
        toggle(.start, "Always resume", binding(\.playback, \.alwaysResume), play.alwaysResume),
        toggle(.start, "Pause on lock or display sleep", binding(\.playback, \.pauseOnLockOrDisplaySleep), play.pauseOnLockOrDisplaySleep),
        toggle(.keyboard, "Show loading status", binding(\.playback, \.playerInterface.showPlayerLoadingStatus), play.playerInterface.showPlayerLoadingStatus),
        toggle(.keyboard, "Pause overlay", binding(\.playback, \.playerInterface.pauseOverlayEnabled), play.playerInterface.pauseOverlayEnabled),
        toggle(.keyboard, "Content warnings", binding(\.playback, \.playerInterface.showParentalGuide), play.playerInterface.showParentalGuide),
        toggle(.keyboard, "Hold to speed", binding(\.playback, \.playerInterface.holdToSpeedEnabled), play.playerInterface.holdToSpeedEnabled, available: { !settings.playback.externalPlayerEnabled }),
        choice(.keyboard, "Hold speed", binding(\.playback, \.playerInterface.holdToSpeedValue), play.playerInterface.holdToSpeedValue, PlayerInterfacePreferences.holdSpeeds, label: PlayerInterfacePreferences.speedLabel, available: { !settings.playback.externalPlayerEnabled && settings.playback.playerInterface.holdToSpeedEnabled }),
        toggle(.keyboard, "Show chapters", binding(\.playback, \.playerInterface.chaptersEnabled), play.playerInterface.chaptersEnabled, available: { !settings.playback.externalPlayerEnabled }),
        toggle(.keyboard, "Show chapter title", binding(\.playback, \.playerInterface.chapterTitleEnabled), play.playerInterface.chapterTitleEnabled, available: { !settings.playback.externalPlayerEnabled && settings.playback.playerInterface.chaptersEnabled }),
        choice(.quality, "Preferred quality", binding(\.playback, \.preferQuality), play.preferQuality, PlaybackSettingsScreen.qualityOptions, label: PlaybackSettingsScreen.qualityLabel),
        toggle(.quality, "Reuse last link", binding(\.playback, \.reuseLastLink), play.reuseLastLink),
        integer(.quality, "Last link cache duration", \.playback, \.lastLinkCacheHours, play, 1...48, step: 1, unit: "h", available: { settings.playback.reuseLastLink }),
        toggle(.buffer, "Custom buffering", binding(\.playback, \.bufferEngineEnabled), play.bufferEngineEnabled),
        toggle(.buffer, "VOD cache", binding(\.playback, \.vodCacheEnabled), play.vodCacheEnabled),
        toggle(.buffer, "Cache on disk", binding(\.playback, \.cacheOnDisk), play.cacheOnDisk, available: { settings.playback.bufferEngineEnabled }),
        choice(.buffer, "Cache profile", binding(\.playback, \.bufferingProfile), play.bufferingProfile, PlaybackSettings.BufferingProfile.allCases, label: { $0.label }),
        integer(.buffer, "Cache seconds", \.playback, \.cacheSeconds, play, 15...600, step: 15, unit: "s", available: { settings.playback.bufferEngineEnabled }),
        integer(.buffer, "Read-ahead window", \.playback, \.readAheadMB, play, 64...4096, step: 64, unit: "MB", available: { settings.playback.bufferEngineEnabled }),
        integer(.buffer, "Parallel connections", \.playback, \.connectionCount, play, 1...24, step: 1, unit: "", available: { settings.playback.bufferEngineEnabled }),
        integer(.buffer, "Connection ceiling", \.playback, \.maxConnections, play, 1...64, step: 1, unit: "", available: { settings.playback.bufferEngineEnabled }),
        integer(.buffer, "Fetch chunk size", \.playback, \.chunkMB, play, 2...64, step: 2, unit: "MB", available: { settings.playback.bufferEngineEnabled }),
        integer(.buffer, "VOD cache size", \.playback, \.vodCacheSizeMB, play, 512...32768, step: 512, unit: "MB", available: { settings.playback.bufferEngineEnabled && settings.playback.vodCacheEnabled }),
        integer(.buffer, "Decode threads", \.playback, \.decodeThreads, play, 0...16, step: 1, unit: ""),
        toggle(.skip, "Skip intro, outro and recap", binding(\.playback, \.skipSegmentsEnabled), play.skipSegmentsEnabled),
        toggle(.skip, "Auto-skip intros", binding(\.playback, \.skipIntroEnabled), play.skipIntroEnabled, available: { settings.playback.skipSegmentsEnabled }),
        toggle(.skip, "Auto-skip recaps", binding(\.playback, \.skipRecap), play.skipRecap, available: { settings.playback.skipSegmentsEnabled }),
        toggle(.skip, "Auto-skip outros", binding(\.playback, \.skipOutro), play.skipOutro, available: { settings.playback.skipSegmentsEnabled }),
        toggle(.nextEpisode, "Auto-play next episode", binding(\.playback, \.autoplayNextEpisode), play.autoplayNextEpisode),
        toggle(.nextEpisode, "Allow a different release", binding(\.playback, \.upNext.allowManualFallback), play.upNext.allowManualFallback, available: { !settings.playback.autoplayNextEpisode }),
        toggle(.nextEpisode, "Are you still watching?", binding(\.playback, \.upNext.stillWatching), play.upNext.stillWatching, available: { settings.playback.autoplayNextEpisode }),
        integer(.nextEpisode, "Episode threshold", \.playback, \.upNext.stillWatchingThreshold, play, 2...6, step: 1, unit: "", available: { settings.playback.autoplayNextEpisode && settings.playback.upNext.stillWatching }),
        toggle(.nextEpisode, "Prefer the same release group", binding(\.playback, \.upNext.preferGroup), play.upNext.preferGroup),
        toggle(.nextEpisode, "Remember the release group", binding(\.playback, \.upNext.reuseGroup), play.upNext.reuseGroup, available: { settings.playback.upNext.preferGroup }),
        toggle(.nextEpisode, "Preload next episode sources", binding(\.playback, \.preloadNextEpisodeSources), play.preloadNextEpisodeSources),
        choice(.nextEpisode, "Show Up next", binding(\.playback, \.upNext.mode), play.upNext.mode, [.percentage, .minutes], label: { $0 == .percentage ? "By percentage" : "By time remaining" }),
        number(.nextEpisode, "Episode watched", binding(\.playback, \.upNext.percentage), play.upNext.percentage, 97...100, step: 0.5, unit: "%", available: { settings.playback.upNext.mode == .percentage }),
        number(.nextEpisode, "Minutes remaining", binding(\.playback, \.upNext.minutes), play.upNext.minutes, 0...3.5, step: 0.5, unit: "min", available: { settings.playback.upNext.mode == .minutes }),
        toggle(.torrents, "Play torrents directly", binding(\.playback, \.torrent.enabled), play.torrent.enabled),
        toggle(.torrents, "Upload pieces to peers", binding(\.playback, \.torrent.upload), play.torrent.upload, available: { settings.playback.torrent.enabled }),
        toggle(.torrents, "Hide torrent statistics", binding(\.playback, \.torrent.hideStatistics), play.torrent.hideStatistics, available: { settings.playback.torrent.enabled }),
        choice(.torrents, "Torrent profile", binding(\.playback, \.torrent.profile), play.torrent.profile, TorrentPreferences.Profile.allCases, label: { $0.rawValue.capitalized }, available: { settings.playback.torrent.enabled }),
        choice(.torrents, "Torrent disk cache", binding(\.playback, \.torrent.cache), play.torrent.cache, TorrentPreferences.Cache.allCases, label: { $0 == .memory ? "No retained disk cache" : "\($0.rawValue) GiB" }, available: { settings.playback.torrent.enabled }),
    ] }

    private static var subtitles: [SettingsLedgerField] { [
        integer(.style, "Subtitle size", \.playback, \.subtitleStyle.fontSize, play, 50...200, step: 5, unit: "%"),
        number(.style, "Vertical offset", binding(\.playback, \.subtitleStyle.bottomOffset), play.subtitleStyle.bottomOffset, 0...200, step: 5, unit: "pt"),
        number(.style, "Outline width", binding(\.playback, \.subtitleStyle.outlineWidth), play.subtitleStyle.outlineWidth, 0...4, step: 0.5, unit: "", available: { settings.playback.subtitleStyle.outlineEnabled }),
        number(.style, "Subtitle delay", binding(\.playback, \.subtitleStyle.delaySeconds), play.subtitleStyle.delaySeconds, -10...10, step: 0.1, unit: "s"),
        toggle(.style, "Background", binding(\.playback, \.subtitleStyle.backgroundEnabled), play.subtitleStyle.backgroundEnabled),
        toggle(.style, "Outline", binding(\.playback, \.subtitleStyle.outlineEnabled), play.subtitleStyle.outlineEnabled),
        toggle(.style, "Drop shadow", binding(\.playback, \.subtitleStyle.shadowEnabled), play.subtitleStyle.shadowEnabled),
        integer(.style, "Shadow opacity", \.playback, \.subtitleStyle.shadowOpacity, play, 0...100, step: 5, unit: "%", available: { settings.playback.subtitleStyle.shadowEnabled }),
        integer(.style, "Shadow size", \.playback, \.subtitleStyle.shadowSize, play, 1...8, step: 1, unit: "", available: { settings.playback.subtitleStyle.shadowEnabled }),
        toggle(.style, "Customize ASS/SSA styling", binding(\.playback, \.subtitleStyle.customizeASS), play.subtitleStyle.customizeASS),
        number(.style, "Background opacity", Binding(
            get: { settings.playback.subtitleStyle.backgroundOpacity * 100 },
            set: { settings.playback.subtitleStyle.backgroundOpacity = $0 / 100 }
        ), play.subtitleStyle.backgroundOpacity * 100, 0...100, step: 5, unit: "%",
               available: { settings.playback.subtitleStyle.backgroundEnabled }),
        field(.languages, "Preferred subtitle language", binding(\.playback, \.preferredSubtitleLanguage), play.preferredSubtitleLanguage, format: { LanguageCatalog.label(for: $0) }),
        field(.languages, "Secondary subtitle language", binding(\.playback, \.secondaryPreferredSubtitleLanguage), play.secondaryPreferredSubtitleLanguage, format: { LanguageCatalog.label(for: $0) }),
        field(.audio, "Preferred audio language", binding(\.playback, \.preferredAudioLanguage), play.preferredAudioLanguage, format: { LanguageCatalog.label(for: $0) }),
        field(.audio, "Secondary audio language", binding(\.playback, \.secondaryPreferredAudioLanguage), play.secondaryPreferredAudioLanguage, format: { LanguageCatalog.label(for: $0) }),
        toggle(.languages, "Show preferred subtitles only", binding(\.playback, \.showPreferredSubtitlesOnly), play.showPreferredSubtitlesOnly),
        toggle(.languages, "Forced subtitles for matching audio", binding(\.playback, \.trackPreferences.forcedWhenAudioMatches), play.trackPreferences.forcedWhenAudioMatches),
        toggle(.languages, "Strip hearing-impaired captions", binding(\.playback, \.trackPreferences.stripSDH), play.trackPreferences.stripSDH),
        field(.languages, "Other languages", binding(\.playback, \.otherLanguages), play.otherLanguages,
              format: OtherLanguagesSummary.label),
        toggle(.languages, "Remember track changes per show", binding(\.playback, \.rememberTrackChoices), play.rememberTrackChoices),
        toggle(.audio, "Downmix audio", binding(\.playback, \.trackPreferences.downmix), play.trackPreferences.downmix, available: { !settings.playback.externalPlayerEnabled }),
        toggle(.audio, "Maintain original volume", binding(\.playback, \.trackPreferences.maintainVolume), play.trackPreferences.maintainVolume, available: { settings.playback.trackPreferences.downmix }),
        choice(.audio, "Output channels", binding(\.playback, \.trackPreferences.layout), play.trackPreferences.layout, FastioAudioLayout.allCases, label: { $0.label }, available: { settings.playback.trackPreferences.downmix }),
        toggle(.audio, "Remember audio delay per output", Binding(
            get: { settings.playback.trackPreferences.rememberDeviceDelay == true },
            set: { settings.playback.trackPreferences.rememberDeviceDelay = $0 }
        ), play.trackPreferences.rememberDeviceDelay == true),
    ] }

    private static var sources: [SettingsLedgerField] { [
        toggle(.route(.debrid), "Resolve playable links", binding(\.debrid, \.enabled), debrid.enabled, available: { !settings.debrid.connectedProviders.isEmpty }),
        toggle(.route(.debrid), "Prefer cached streams", binding(\.debrid, \.useCachedStreams), debrid.useCachedStreams),
        toggle(.route(.debrid), "Cloud library", binding(\.debrid, \.cloudLibraryEnabled), debrid.cloudLibraryEnabled, available: { !settings.debrid.cloudProviders.isEmpty }),
        toggle(.route(.debrid), "Prepare instant playback", Binding(
            get: { settings.debrid.instantPlaybackLimit > 0 },
            set: { settings.debrid.instantPlaybackLimit = $0 ? debrid.instantPlaybackLimit : 0 }
        ), debrid.instantPlaybackLimit > 0, available: { settings.debrid.enabled && settings.debrid.hasCredentials }),
        integer(.route(.debrid), "Max results", \.debrid, \.maxResults, debrid, 5...50, step: 5, unit: "", available: { settings.debrid.enabled && settings.debrid.hasCredentials }),
        choice(.route(.streams), "Sort", binding(\.streamSelection, \.sortMode), stream.sortMode, StreamSortMode.allCases, label: { $0.rawValue }),
        choice(.route(.streams), "Autoplay", binding(\.streamSelection, \.autoplayMode), stream.autoplayMode, StreamAutoplayMode.allCases, label: { $0.rawValue }),
        choice(.route(.streams), "Automatic source scope", binding(\.streamSelection, \.sourceScope), stream.sourceScope, StreamAutoplayScope.allCases, label: { $0.rawValue }, available: { settings.streamSelection.autoplayMode != .manual }),
        choice(.route(.streams), "Wait for sources", binding(\.streamSelection, \.discoveryWait), stream.discoveryWait, StreamSelectionSettings.discoveryWaitOptions, label: { $0 < 0 ? "All sources" : "\($0) s" }, available: { settings.streamSelection.autoplayMode != .manual }),
        toggle(.route(.streams), "Try another matching source if startup fails", binding(\.streamSelection, \.retriesStartup), stream.retriesStartup, available: { settings.streamSelection.autoplayMode != .manual && !settings.playback.externalPlayerEnabled }),
        toggle(.route(.streams), "Cached / instant only", binding(\.streamSelection, \.cachedOnly), stream.cachedOnly),
        integer(.route(.streams), "Maximum results per addon", \.streamSelection, \.resultLimit, stream, 10...500, step: 10, unit: ""),
        integer(.route(.streams), "Maximum startup attempts", \.streamSelection, \.maximumAttempts, stream, 1...10, step: 1, unit: "", available: { settings.streamSelection.autoplayMode != .manual && settings.streamSelection.retriesStartup && !settings.playback.externalPlayerEnabled }),
        integer(.route(.streams), "Time per source", \.streamSelection, \.startupTimeout, stream, 5...45, step: 5, unit: "s", available: { settings.streamSelection.autoplayMode != .manual && settings.streamSelection.retriesStartup && !settings.playback.externalPlayerEnabled }),
        choice(.route(.streams), "Picture", binding(\.streamSelection, \.scoreProfile.picture),
               stream.scoreProfile.picture, StreamPicturePreference.allCases, label: { $0.rawValue },
               available: { settings.streamSelection.usesScore }),
        choice(.route(.streams), "Dynamic range", binding(\.streamSelection, \.scoreProfile.dynamicRange),
               stream.scoreProfile.dynamicRange, StreamRangePreference.allCases, label: { $0.rawValue },
               available: { settings.streamSelection.usesScore }),
        choice(.route(.streams), "Cached sources", binding(\.streamSelection, \.scoreProfile.cache),
               stream.scoreProfile.cache, StreamCachePreference.allCases, label: { $0.rawValue },
               available: { settings.streamSelection.usesScore }),
        toggle(.route(.streams), "Prioritize home theater audio", binding(\.streamSelection, \.scoreProfile.theaterAudio),
               stream.scoreProfile.theaterAudio, available: { settings.streamSelection.usesScore }),
        field(.route(.streams), "Require a minimum score", binding(\.streamSelection, \.scoreProfile.minimum),
              stream.scoreProfile.minimum) { $0.map { "\($0) points" } ?? "Off" },
        field(.route(.streams), "Custom trait points", binding(\.streamSelection, \.scoreProfile.overrides),
              stream.scoreProfile.overrides) { "\($0?.count ?? 0) custom traits" },
        field(.route(.streams), "Allowed addons", binding(\.streamSelection, \.autoplayAddonIDs),
              stream.autoplayAddonIDs) { $0.map { "\($0.count) allowed" } ?? "All" },
        field(.route(.streams), "Allowed plugins", binding(\.streamSelection, \.autoplayPluginIDs),
              stream.autoplayPluginIDs) { $0.map { "\($0.count) allowed" } ?? "All" },
        field(.route(.streams), "Included addons", binding(\.streamSelection, \.excludedAddonIDs),
              stream.excludedAddonIDs) { "\($0.count) excluded" },
        field(.route(.streams), "Opens in", binding(\.streamSelection, \.externalPlayerApplicationPath),
              stream.externalPlayerApplicationPath) { $0 == nil ? "System default" : "Custom app" },
        field(.route(.streams), "Hide resolutions", binding(\.streamSelection, \.excludedResolutions), stream.excludedResolutions) { $0.isEmpty ? "None" : "Configured" },
        field(.route(.streams), "Hide tags, separated by commas", binding(\.streamSelection, \.excludedTags), stream.excludedTags) { $0.isEmpty ? "None" : "Configured" },
        field(.route(.streams), "Required language tag", binding(\.streamSelection, \.requiredLanguage), stream.requiredLanguage) { $0.isEmpty ? "None" : "Configured" },
        field(.route(.streams), "Name / provider regex", binding(\.streamSelection, \.autoplayRegex), stream.autoplayRegex) { $0.isEmpty ? "None" : "Configured" },
    ] }

    private static var appearance: [SettingsLedgerField] { [
        toggle(.route(.appearance), "AMOLED black", binding(\.appearance, \.amoledEnabled), look.amoledEnabled),
        toggle(.route(.appearance), "Nav bar glow", binding(\.appearance, \.navBarGlowEnabled), look.navBarGlowEnabled),
        choice(.route(.appearance), "Title display", binding(\.appearance, \.titleDisplay), look.titleDisplay, [.logo, .text], label: { $0 == .logo ? "Logo artwork" : "Plain text" }),
        choice(.route(.appearance), "Nav bar style", binding(\.appearance, \.navBarStyle), look.navBarStyle, NavBarStyle.allCases.map(\.rawValue), label: { NavBarStyle(rawValue: $0)?.displayName ?? "Adaptive" }),
        choice(.route(.appearance), "Dock icon", binding(\.appearance, \.dockIcon), look.dockIcon, DockIconStyle.allCases, label: { $0.title }),
        field(.route(.appearance), "Accent", binding(\.appearance, \.themePreset), look.themePreset) {
            ThemePreset(rawValue: $0)?.displayName ?? "Custom"
        },
        field(.route(.appearance), "Custom accent", binding(\.appearance, \.customAccentColors), look.customAccentColors) {
            $0 == nil ? "None" : "Configured"
        },
        field(.route(.appearance), "App language", binding(\.appearance, \.appLanguage), look.appLanguage,
              format: AppLanguageOption.label(for:)),
        toggle(.route(.home), "Show hero", binding(\.home, \.showHero), home.showHero),
        choice(.route(.home), "Hero style", binding(\.home, \.heroStyle), home.heroStyle,
               HomeHeroStyle.allCases, label: { $0.title }, available: { settings.home.showHero }),
        toggle(.route(.home), "Autoplay muted banner trailers", binding(\.home, \.playsBannerTrailers),
               home.playsBannerTrailers, available: { settings.home.showHero && settings.home.heroStyle == .classic }),
        toggle(.route(.home), "Show catalog type", binding(\.home, \.showTypeCaption), home.showTypeCaption),
        toggle(.route(.home), "Hide unreleased titles", binding(\.home, \.hideUnreleased), home.hideUnreleased),
        toggle(.route(.home), "Keep Home focused on return", Binding(
            get: { settings.home.preservesHomeFocus }, set: { settings.home.keepHomeFocused = $0 }
        ), home.preservesHomeFocus),
        choice(.route(.continueWatching), "Card style", binding(\.home, \.continueWatchingStyle),
               home.continueWatchingStyle, ContinueWatchingStyle.allCases, label: { $0.rawValue }),
        choice(.route(.continueWatching), "Sort", binding(\.home, \.continueWatchingSort),
               home.continueWatchingSort, ContinueWatchingSort.allCases, label: { $0.rawValue }),
        toggle(.route(.continueWatching), "Show Continue Watching", binding(\.home, \.showContinueWatching), home.showContinueWatching),
        toggle(.route(.continueWatching), "Ask Resume or Start over", binding(\.home, \.resumePrompt), home.resumePrompt),
        toggle(.route(.continueWatching), "Next up from furthest watched episode", binding(\.home, \.upNextFromFurthest), home.upNextFromFurthest),
        toggle(.route(.continueWatching), "Use episode thumbnails", binding(\.home, \.useEpisodeThumbnails), home.useEpisodeThumbnails),
        toggle(.route(.continueWatching), "Show unaired next-up episodes", binding(\.home, \.showUnairedNextUp), home.showUnairedNextUp),
        toggle(.route(.continueWatching), "Blur next-up thumbnails", binding(\.home, \.blurNextUp), home.blurNextUp),
        toggle(.route(.posters), "Border", binding(\.posters, \.showBorder), posters.showBorder),
        toggle(.route(.posters), "Shadow", binding(\.posters, \.showShadow), posters.showShadow),
        toggle(.route(.posters), "Scale on hover", binding(\.posters, \.hoverScale), posters.hoverScale),
        choice(.route(.posters), "Poster shape", binding(\.posters, \.shape), posters.shape, PosterShape.allCases, label: { $0.rawValue }),
        choice(.route(.posters), "Title label", binding(\.posters, \.labels), posters.labels, PosterLabelMode.allCases, label: { $0.rawValue }),
        choice(.route(.posters), "Rating badge", binding(\.posters, \.badgeSource), posters.badgeSource, PosterBadgeSource.allCases, label: { $0.rawValue }),
        number(.route(.posters), "Card width", binding(\.posters, \.cardWidth), posters.cardWidth, 90...180, step: 2, unit: "pt"),
        choice(.route(.posters), "Poster art", Binding(
            get: { settings.posters.artSource }, set: { settings.posters.posterArt = $0 }
        ), posters.artSource, PosterArtSource.allCases, label: { $0.rawValue }),
        choice(.route(.posters), "Animated artwork", Binding(
            get: { settings.posters.animatedArtwork ?? .always }, set: { settings.posters.animatedArtwork = $0 }
        ), posters.animatedArtwork ?? .always, CatalogArtworkMode.allCases, label: { $0.rawValue }),
        toggle(.route(.posters), "Show poster preview", posterPreview(\.enabled), posters.previews.enabled),
        number(.route(.posters), "Preview delay", posterPreview(\.delaySeconds), posters.previews.delaySeconds,
               0.5...5, step: 0.5, unit: "s", available: { settings.posters.previews.enabled }),
        toggle(.route(.posters), "Play preview trailers", posterPreview(\.trailers), posters.previews.trailers,
               available: { settings.posters.previews.enabled }),
        toggle(.route(.posters), "Trailer sound", posterPreview(\.sound), posters.previews.sound,
               available: { settings.posters.previews.enabled && settings.posters.previews.trailers }),
        number(.route(.posters), "Trailer start time", posterPreview(\.startSeconds), posters.previews.startSeconds,
               0...5, step: 1, unit: "s", available: { settings.posters.previews.enabled && settings.posters.previews.trailers }),
        toggle(.route(.posters), "Card depth", posterDepth(\.enabled), posters.depth.enabled),
        number(.route(.posters), "Edge glow", posterDepth(\.edge), posters.depth.edge, 0...100, step: 1, unit: "%",
               available: { settings.posters.depth.enabled }),
        number(.route(.posters), "Sheen", posterDepth(\.sheen), posters.depth.sheen, 0...100, step: 1, unit: "%",
               available: { settings.posters.depth.enabled }),
        number(.route(.posters), "Edge coverage", posterDepth(\.coverage), posters.depth.coverage, 0...100, step: 1, unit: "%",
               available: { settings.posters.depth.enabled }),
        toggle(.route(.meta), "Use tabs for sections", binding(\.metaScreen, \.usesTabs), meta.usesTabs),
        toggle(.route(.meta), "Show overall ratings", binding(\.metaScreen, \.showOverallRatings), meta.showOverallRatings),
        toggle(.route(.meta), "Show episode ratings", binding(\.metaScreen, \.episodeRatingsVisible), meta.episodeRatingsVisible),
        toggle(.route(.meta), "Hero trailer", binding(\.metaScreen, \.heroTrailer), meta.heroTrailer),
        toggle(.route(.meta), "Poster transition", binding(\.metaScreen, \.posterTransition), meta.posterTransition),
        toggle(.route(.meta), "Blur unwatched episode stills", binding(\.metaScreen, \.blurUnwatched), meta.blurUnwatched),
        choice(.route(.meta), "Background", binding(\.metaScreen, \.backgroundMode), meta.backgroundMode, MetaBackgroundMode.allCases, label: { $0.label }),
        choice(.route(.meta), "Episode cards", binding(\.metaScreen, \.episodeStyle), meta.episodeStyle, EpisodeCardStyle.allCases, label: { $0.label }),
    ] }

    private static var system: [SettingsLedgerField] { [
        toggle(.route(.contentDiscovery), "Recent searches", Binding(
            get: { SearchHistoryStore.shared.enabled }, set: { SearchHistoryStore.shared.enabled = $0 }
        ), true),
        toggle(.route(.skipSources), "Use AnimeSkip", Binding(
            get: { SkipSourceStore.shared.settings.animeSkipEnabled },
            set: { SkipSourceStore.shared.settings.animeSkipEnabled = $0 }
        ), SkipSourceSettings().animeSkipEnabled),
        choice(.route(.tracking), "Conflicting changes", Binding(
            get: { TrackingSyncPreferences.shared.document.conflictPolicy },
            set: { TrackingSyncPreferences.shared.setPolicy($0) }
        ), TrackingSyncPreferences.Document().conflictPolicy, TrackingConflictPolicy.allCases, label: { $0.rawValue }),
        field(.route(.advanced), "Control from other apps", Binding(
            get: { AgentControl.shared.access }, set: { AgentControl.shared.setAccess($0) }
        ), .off) { $0.title },
        toggle(.route(.advanced), "Share crash reports", Binding(
            get: { CrashReporting.shared.enabled }, set: { CrashReporting.shared.setEnabled($0) }
        ), false, available: { CrashReporting.shared.endpoint != nil }),
        toggle(.route(.integrations), "Discord Rich Presence", Binding(
            get: { DiscordPresence.shared.enabled }, set: {
                DiscordPresence.shared.configure(enabled: $0, clientID: DiscordPresence.shared.clientID)
            }
        ), false, available: {
            DiscordPresence.shared.profileID != nil && DiscordPresence.validClientID(DiscordPresence.shared.clientID)
        }),
        toggle(.route(.advanced), "Remember last profile", binding(\.appearance, \.rememberLastProfile), look.rememberLastProfile),
    ] }
}
