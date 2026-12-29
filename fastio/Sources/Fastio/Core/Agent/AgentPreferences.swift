import Foundation

/// These are user-facing controls only. No model reflection, key paths from
/// input, opaque preference dictionaries or account configuration cross IPC.
@MainActor enum AgentPreferences {
    private struct Field {
        let name: String
        let options: [String]
        let read: () -> String
        let set: (String) -> Void

        init(_ name: String, _ path: ReferenceWritableKeyPath<Settings, Bool>) {
            self.name = name
            self.options = ["true", "false"]
            read = { String(Settings.shared[keyPath: path]) }
            set = { Settings.shared[keyPath: path] = $0 == "true" }
        }

        init<T>(_ name: String, _ path: ReferenceWritableKeyPath<Settings, T>, _ options: [T])
            where T: RawRepresentable, T.RawValue == String {
            self.name = name
            self.options = options.map(\.rawValue)
            read = { Settings.shared[keyPath: path].rawValue }
            set = { if let value = T(rawValue: $0) { Settings.shared[keyPath: path] = value } }
        }

        /// Enum values whose raw values are display text get short CLI words.
        init<T: Equatable>(_ name: String, _ path: ReferenceWritableKeyPath<Settings, T>, choices: [(String, T)]) {
            self.name = name
            self.options = choices.map(\.0)
            read = { let value = Settings.shared[keyPath: path]; return choices.first { $0.1 == value }?.0 ?? "other" }
            set = { word in if let value = choices.first(where: { $0.0 == word })?.1 { Settings.shared[keyPath: path] = value } }
        }

        init(_ name: String, _ path: ReferenceWritableKeyPath<Settings, String>, _ options: [String]) {
            self.name = name
            self.options = options
            read = { Settings.shared[keyPath: path] }
            set = { Settings.shared[keyPath: path] = $0 }
        }
    }

    private static let languages = ["device", "original", "en", "te", "hi", "ta", "ml", "kn", "es", "fr",
        "pt", "de", "ja", "ko", "zh", "it", "nl", "ar", "bn", "ru", "tr", "pl", "th", "vi", "sv", "id"]
    private static let fields: [Field] = [
        Field("home.hero", \.home.showHero),
        Field("home.style", \.home.heroStyle, HomeHeroStyle.allCases),
        Field("home.trailers", \.home.playsBannerTrailers),
        Field("home.typeCaption", \.home.showTypeCaption),
        Field("home.hideUnreleased", \.home.hideUnreleased),
        Field("home.continueWatching", \.home.showContinueWatching),
        Field("home.episodeThumbnails", \.home.useEpisodeThumbnails),
        Field("home.blurNextUp", \.home.blurNextUp),
        Field("home.resumePrompt", \.home.resumePrompt),
        Field("home.showUnaired", \.home.showUnairedNextUp),
        Field("playback.autoplayNext", \.playback.autoplayNextEpisode),
        Field("playback.alwaysResume", \.playback.alwaysResume),
        Field("playback.pauseOnLock", \.playback.pauseOnLockOrDisplaySleep),
        Field("playback.theater", \.playback.theaterMode),
        Field("playback.sizing", \.playback.videoSizing, VideoSizing.allCases),
        Field("playback.loadingOverlay", \.playback.showLoadingOverlay),
        Field("playback.quality", \.playback.preferQuality, ["auto", "2160p", "1080p", "720p", "480p"]),
        Field("playback.skip", \.playback.skipSegmentsEnabled),
        Field("playback.skipIntro", \.playback.skipIntroEnabled),
        Field("playback.skipOutro", \.playback.skipOutro),
        Field("playback.skipRecap", \.playback.skipRecap),
        Field("playback.skipAnime", \.playback.animeSkipEnabled),
        Field("playback.rememberTracks", \.playback.rememberTrackChoices),
        Field("audio.primary", \.playback.preferredAudioLanguage, languages),
        Field("audio.secondary", \.playback.secondaryPreferredAudioLanguage, languages + ["none"]),
        Field("audio.downmix", \.playback.trackPreferences.downmix),
        Field("audio.maintainVolume", \.playback.trackPreferences.maintainVolume),
        Field("subtitles.primary", \.playback.preferredSubtitleLanguage, languages + ["none", "forced"]),
        Field("subtitles.secondary", \.playback.secondaryPreferredSubtitleLanguage, languages + ["none"]),
        Field("subtitles.preferredOnly", \.playback.showPreferredSubtitlesOnly),
        Field("subtitles.stripSDH", \.playback.trackPreferences.stripSDH),
        Field("subtitles.forcedWhenAudioMatches", \.playback.trackPreferences.forcedWhenAudioMatches),
        Field("details.tabs", \.metaScreen.usesTabs),
        Field("details.ratings", \.metaScreen.showOverallRatings),
        Field("details.episodeRatings", \.metaScreen.episodeRatingsVisible),
        Field("details.trailer", \.metaScreen.heroTrailer),
        Field("details.posterTransition", \.metaScreen.posterTransition),
        Field("details.hideSpoilers", \.metaScreen.blurUnwatched),
        Field("sources.sort", \.streamSelection.sortMode, choices: [("score", .preferenceScore), ("quality", .qualityFirst),
              ("size", .fileSize), ("cached", .cachedFirst), ("provider", .providerOrder)]),
        Field("sources.autoplay", \.streamSelection.autoplayMode, choices: [("manual", .manual), ("best", .bestScore),
              ("first", .firstStream)]),
        Field("sources.cachedOnly", \.streamSelection.cachedOnly),
        Field("sources.preferCached", \.debrid.useCachedStreams),
        Field("sources.startupFallback", \.streamSelection.retriesStartup)
    ]

    static var keys: [String] { fields.map(\.name) }

    static func perform(_ request: AgentRequest) throws -> [String: Any] {
        let preview = request.args["preview"] as? Bool ?? false
        switch request.command {
        case "settings.list":
            let group = try request.optionalString("group")
            let rows = fields.filter { group == nil || $0.name.hasPrefix((group ?? "") + ".") }
            guard !rows.isEmpty else { throw invalid("Unknown group. Run settings.list without a group.") }
            return ["settings": rows.map { ["key": $0.name, "value": $0.read(), "options": $0.options] as [String: Any] }]
        case "settings.set":
            let key = try request.string("key")
            guard let field = fields.first(where: { $0.name == key }) else {
                throw invalid("Unknown or protected setting. Use settings.list to see the allowed keys.")
            }
            let value = try request.string("value")
            guard field.options.contains(value) else { throw invalid("Allowed values: " + field.options.joined(separator: ", ")) }
            let previous = field.read()
            if previous != value && !preview { field.set(value) }
            return ["key": key, "previous": previous, "value": preview ? value : field.read(),
                    "applied": !preview && previous != field.read(), "preview": preview]
        case "theme.get":
            return theme(AppearanceStore.shared.settings)
        case "theme.set", "theme.reset":
            let previous = AppearanceStore.shared.settings
            let next = request.command == "theme.set" ? try applying(request, to: previous) : try resetting(request, previous)
            if !preview && next != previous { AppearanceStore.shared.replace(next) }
            return ["applied": !preview && next != previous, "preview": preview,
                    "previous": theme(previous), "theme": theme(next)]
        default: throw invalid("Unsupported preference command.")
        }
    }

    private static func target(_ request: AgentRequest, default value: InterfaceTheme) throws -> InterfaceTheme {
        guard let raw = try request.optionalString("target") else { return value }
        guard let target = InterfaceTheme(rawValue: raw) else { throw invalid("target is nuvio or fastio.") }
        return target
    }

    /// Nuvio and Fastio keep separate looks; Nuvio's accent is per profile.
    /// `target` edits one of them while the other interface stays on screen.
    static func applying(_ request: AgentRequest, to previous: AppearanceSettings) throws -> AppearanceSettings {
        var next = previous
        if let raw = try request.optionalString("interface") {
            guard let style = InterfaceTheme(rawValue: raw) else { throw invalid("Unknown interface.") }
            next.interfaceTheme = style
        }
        let shown = next.interfaceTheme
        next.interfaceTheme = try target(request, default: shown)
        try edit(&next, request)
        next.interfaceTheme = shown
        return next
    }

    /// Defaults come from a fresh document: Nuvio white on AMOLED black, Fastio
    /// crimson on AMOLED black, adaptive navigation with glow.
    static func resetting(_ request: AgentRequest, _ previous: AppearanceSettings) throws -> AppearanceSettings {
        var next = previous
        let shown = next.interfaceTheme
        let target = try target(request, default: shown)
        var fresh = AppearanceSettings()
        fresh.appearanceProfileID = previous.appearanceProfileID
        fresh.interfaceTheme = target
        next.interfaceTheme = target
        next.activeThemePreset = fresh.activeThemePreset
        next.activeCustomAccentColors = nil
        next.activeAMOLED = fresh.activeAMOLED
        next.activeNavBarStyle = fresh.activeNavBarStyle
        next.activeNavBarGlow = fresh.activeNavBarGlow
        if target == .nuvio { next.desktopNavigationLayout = fresh.desktopNavigationLayout }
        next.interfaceTheme = shown
        return next
    }

    private static func edit(_ next: inout AppearanceSettings, _ request: AgentRequest) throws {
        if let colors = request.args["colors"] as? [String] {
            let normalized = CustomThemeColors.validated(colors.map { $0.hasPrefix("#") ? String($0.dropFirst()) : $0 })
            guard !normalized.isEmpty, request.args["preset"] == nil else {
                throw invalid("Supply one or three six-digit RGB colours without a preset.")
            }
            next.activeCustomAccentColors = normalized
            next.activeThemePreset = "custom"
        } else if let name = try request.optionalString("preset") {
            guard let preset = ThemePreset(rawValue: name) else { throw invalid("Choose a preset from theme.get.") }
            next.activeThemePreset = preset.rawValue
        }
        if request.args["amoled"] != nil { next.activeAMOLED = try request.bool("amoled") }
        if request.args["glow"] != nil { next.activeNavBarGlow = try request.bool("glow") }
        if request.args["sounds"] != nil { next.controllerNavigationSounds = try request.bool("sounds") }
        if let raw = try request.optionalString("navigation") {
            guard let layout = DesktopNavigationLayout(rawValue: raw), next.interfaceTheme == .nuvio else {
                throw invalid("navigation belongs to the Nuvio interface. Use target=nuvio.")
            }
            next.desktopNavigationLayout = layout
        }
        if let raw = try request.optionalString("style") {
            guard let style = NavBarStyle(rawValue: raw), next.interfaceTheme == .fastio || style != .topBar else {
                throw invalid("Choose a style from theme.get. For Nuvio's top bar use navigation=topBar.")
            }
            next.activeNavBarStyle = style
        }
    }

    static func theme(_ value: AppearanceSettings) -> [String: Any] {
        var out = look(value)
        for target in InterfaceTheme.allCases {
            var copy = value
            copy.interfaceTheme = target
            out[target.rawValue] = look(copy).filter { ["preset", "colors", "amoled", "glow", "style", "styles"].contains($0.key) }
        }
        out["scope"] = ["nuvioAccent": "profile", "other": "app"]
        return out
    }

    private static func look(_ value: AppearanceSettings) -> [String: Any] {
        ["interface": value.interfaceTheme.rawValue, "preset": value.activeThemePreset,
         "colors": value.activeThemePreset == "custom" ? (value.activeCustomAccentColors ?? []) : [],
         "amoled": value.activeAMOLED, "navigation": value.desktopNavigationLayout.rawValue,
         "glow": value.activeNavBarGlow, "sounds": value.controllerNavigationSounds,
         "style": value.activeNavBarStyle.rawValue, "presets": ThemePreset.allCases.map(\.rawValue),
         "styles": NavBarStyle.allCases.filter { value.interfaceTheme == .fastio || $0 != .topBar }.map(\.rawValue)]
    }

    private static func invalid(_ message: String) -> AgentError { AgentError(code: .invalidArgument, message: message) }
}
