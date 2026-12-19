import SwiftUI

struct SettingsLedgerOverview: View {
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var playback = PlaybackStore.shared
    @ObservedObject private var appearance = AppearanceStore.shared
    @ObservedObject private var addons = AddonStore.shared
    @ObservedObject private var debrid = DebridStore.shared
    @ObservedObject private var auth = AuthStore.shared
    @ObservedObject private var downloads = DownloadManager.shared
    @ObservedObject private var servers = MediaServerStore.shared
    @ObservedObject private var plugins = PluginStore.shared
    @ObservedObject private var notifications = NotificationPreferences.shared
    @ObservedObject private var search = SearchHistoryStore.shared
    @Environment(\.selectAppTab) private var selectAppTab
    let open: (SettingsArea, SettingsChapter?) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            overview(columns: 3, minWidth: 245)
            overview(columns: 2, minWidth: 210)
            overview(columns: 1, minWidth: 0)
        }
    }

    private func overview(columns: Int, minWidth: CGFloat) -> some View {
        let gap: CGFloat = columns == 3 ? 48 : 24
        return VStack(alignment: .leading, spacing: 24) {
            if columns == 3 {
                HStack(alignment: .top, spacing: gap) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Playback configuration").foregroundStyle(SettingsLedgerStyle.secondary)
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(playback.settings.bufferEngineEnabled ? "\(playback.settings.cacheSeconds)" : "Auto")
                                .font(.system(size: 44, weight: .semibold)).tracking(-1.5).monospacedDigit()
                            if playback.settings.bufferEngineEnabled {
                                Text("s of video buffer").font(.system(size: 19, weight: .medium))
                                    .foregroundStyle(SettingsLedgerStyle.secondary)
                            }
                        }
                        Text("\(PlaybackSettingsScreen.qualityLabel(playback.settings.preferQuality)) · \(playback.settings.videoSizing.rawValue)")
                            .foregroundStyle(SettingsLedgerStyle.secondary)
                    }
                    .frame(minWidth: minWidth, maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .leading, spacing: 10) {
                        SettingsLedgerPreview.meter("Source discovery", value: Double(max(0, settings.streamSelection.discoveryWait)) / 30,
                                                   fact: settings.streamSelection.discoveryWait < 0 ? "All sources" : "\(settings.streamSelection.discoveryWait) s")
                        SettingsLedgerPreview.meter("Read-ahead window", value: Double(playback.settings.readAheadMB) / 4096,
                                                   fact: "\(playback.settings.readAheadMB) MB")
                        SettingsLedgerPreview.meter("Parallel connections", value: Double(playback.settings.connectionCount) / Double(max(1, playback.settings.maxConnections)),
                                                   fact: "\(playback.settings.connectionCount) of \(playback.settings.maxConnections)")
                    }
                    .frame(minWidth: minWidth * 2 + gap, maxWidth: .infinity, alignment: .leading)
                }
                .padding(.bottom, 16)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: minWidth), spacing: gap, alignment: .top),
                                     count: columns), alignment: .leading, spacing: 20) {
                ForEach(SettingsArea.allCases.dropFirst()) { area in
                    VStack(alignment: .leading, spacing: 0) {
                        Button { open(area, nil) } label: {
                            HStack {
                                Text(area.title).font(.system(size: 15, weight: .semibold))
                                Spacer(minLength: 4)
                                Text("⌥\((SettingsArea.allCases.firstIndex(of: area) ?? 0) + 1)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(SettingsLedgerStyle.secondary)
                                    .padding(.horizontal, 4).padding(.vertical, 2)
                                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                            }
                            .frame(height: 34).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(.isHeader)
                        ForEach(area.chapters.filter { $0 != .liveTV || selectAppTab != nil }) { chapter in
                            Button { open(area, chapter) } label: {
                                HStack(spacing: 8) {
                                    Text(chapter.title).lineLimit(1)
                                    Spacer(minLength: 0)
                                    Text(fact(chapter)).foregroundStyle(SettingsLedgerStyle.muted)
                                        .lineLimit(1).monospacedDigit()
                                }
                                .frame(height: 32)
                                .overlay(alignment: .top) { Rectangle().fill(SettingsLedgerStyle.line).frame(height: 1) }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private func fact(_ chapter: SettingsChapter) -> String {
        let play = playback.settings
        return switch chapter {
        case .route(.debrid): debrid.settings.hasCredentials ? "Configured" : "Not connected"
        case .route(.addons): "\(addons.addons.count(where: { $0.enabled })) of \(addons.addons.count) enabled"
        case .route(.streams): settings.streamSelection.autoplayMode.rawValue
        case .route(.mediaServers): "\(servers.connections.count) connected"
        case .route(.plugins): "\(plugins.repositories.count) installed"
        case .route(.skipSources): SkipSourceStore.shared.settings.animeSkipEnabled ? "AnimeSkip enabled" : "Chapter markers"
        case .liveTV: "Open"
        case .start: play.embeddedPlayerEnabled ? "Inside Fastio · \(play.videoSizing.rawValue)" : play.videoSizing.rawValue
        case .quality: PlaybackSettingsScreen.qualityLabel(play.preferQuality)
        case .buffer: play.bufferEngineEnabled ? "\(play.cacheSeconds) s · \(play.connectionCount) conns" : "Player defaults"
        case .skip: play.skipSegmentsEnabled ? "On" : "Off"
        case .nextEpisode: play.autoplayNextEpisode ? "Autoplay" : "Manual"
        case .torrents: play.torrent.enabled ? "On" : "Off"
        case .keyboard: "\(PlayerShortcutAction.allCases.count) actions"
        case .route(.downloads): "\(downloads.items.count) items"
        case .style: "\(play.subtitleStyle.fontSize)% · \(play.subtitleStyle.outlineEnabled ? "Outline" : "No outline")"
        case .languages: LanguageCatalog.label(for: play.preferredSubtitleLanguage)
        case .audio: LanguageCatalog.label(for: play.preferredAudioLanguage)
        case .route(.appearance): ThemePreset(rawValue: appearance.settings.themePreset)?.displayName ?? "Custom"
        case .route(.home): "\(settings.home.shelves.count(where: { $0.enabled })) shelves enabled"
        case .route(.continueWatching): settings.home.showContinueWatching ? "Shown" : "Hidden"
        case .route(.posters): "\(Int(settings.posters.cardWidth)) pt · \(settings.posters.shape.rawValue)"
        case .route(.meta): settings.metaScreen.backgroundMode.label
        case .account: accountStatus(auth.state)
        case .route(.profiles): "\(settings.profiles.count) of \(Profile.maxProfiles)"
        case .route(.integrations): "TMDB · Discord"
        case .route(.tracking): "Trakt · Simkl · MDBList"
        case .leave: auth.state.isLoggedIn ? "Sign out" : "Signed out"
        case .route(.notifications): notifications.enabled ? "\(notifications.lastScheduledCount) scheduled" : "Off"
        case .route(.privacy): "Data use"
        case .route(.contentDiscovery): "\(search.visible.count) of \(SearchHistoryStore.maxRecentSearches) saved"
        case .route(.backup): "\(settings.profiles.count) profiles"
        case .route(.advanced): "Updates · Caches"
        case .route(.about): "\(AppVersion.display) (\(AppVersion.build))"
        case .route(.licenses): "Open source"
        default: ""
        }
    }
}

private func accountStatus(_ state: AuthState) -> String {
    switch state {
    case .loading: "Checking account…"
    case .unauthenticated: "Signed out"
    case .authenticated(_, _, let anonymous): anonymous ? "Guest" : "Connected"
    }
}

struct SettingsLedgerPreview: View {
    let area: SettingsArea
    let changed: [SettingsLedgerField]?
    let history: SettingsLedgerHistory
    let proposedCacheSeconds: Int?

    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var playback = PlaybackStore.shared
    @ObservedObject private var appearance = AppearanceStore.shared
    @ObservedObject private var addons = AddonStore.shared
    @ObservedObject private var auth = AuthStore.shared
    @ObservedObject private var downloads = DownloadManager.shared
    @State private var darkScene = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let changed { changeSummary(changed) }
            else {
                switch area {
                case .overview, .playback: playbackPreview
                case .subtitles: subtitlePreview
                case .appearance: appearancePreview
                case .sources: sourcesPreview
                case .accounts:
                    heading("Nuvio account", accountStatus(auth.state))
                    fact("Profiles", "\(settings.profiles.count) of \(Profile.maxProfiles)")
                    fact("Active profile", settings.activeProfile?.name ?? "None")
                    fact("Addons", "\(addons.addons.count(where: { $0.enabled })) enabled")
                case .system:
                    heading("On this Mac")
                    fact("Downloads", "\(downloads.items.count) items")
                    fact("Download storage", DownloadFormat.bytes(downloads.storageBytes))
                    fact("VOD cache budget", playback.settings.vodCacheEnabled ? "\(playback.settings.vodCacheSizeMB) MB" : "Off")
                    fact("Profiles", "\(settings.profiles.count)")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var playbackPreview: some View {
        let play = playback.settings
        let seconds = proposedCacheSeconds ?? play.cacheSeconds
        return VStack(alignment: .leading, spacing: 12) {
            heading("Buffer configuration", play.bufferingProfile.label)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(play.bufferEngineEnabled ? "\(seconds / 60):\(String(format: "%02d", seconds % 60))" : "Auto")
                    .font(.system(size: 44, weight: .semibold)).tracking(-1.4).monospacedDigit()
                Text(proposedCacheSeconds != nil ? "proposed ahead" : play.bufferEngineEnabled ? "configured ahead" : "player defaults")
                    .foregroundStyle(SettingsLedgerStyle.secondary)
            }
            if play.bufferEngineEnabled {
                HStack(spacing: 2) {
                    ForEach(0..<40) { tick in
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(tick < Int((Double(seconds) / 600 * 40).rounded(.up)) ? SettingsLedgerStyle.ink : Color.white.opacity(0.13))
                    }
                }
                .frame(height: 48)
                .accessibilityLabel("\(seconds) seconds configured, up to 600 seconds")
                HStack {
                    Text("0:00")
                    Spacer()
                    Text("10:00")
                }
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(SettingsLedgerStyle.muted)
                Self.meter("Connections", value: Double(play.connectionCount) / Double(max(1, play.maxConnections)),
                           fact: "\(play.connectionCount) of \(play.maxConnections)")
                Self.meter("Read-ahead", value: Double(play.readAheadMB) / 4096, fact: "\(play.readAheadMB) MB")
                fact("Memory budget", "\(play.bufferingProfile.cacheMB) MB")
                fact("Disk budget", play.vodCacheEnabled ? "\(play.vodCacheSizeMB) MB" : "Off")
            }
        }
    }

    private var sourcesPreview: some View {
        let enabled = addons.addons.filter(\.enabled)
        let total = addons.addons.count
        return VStack(alignment: .leading, spacing: 12) {
            heading("Addon availability", "\(enabled.count) of \(total) enabled")
            HStack(spacing: 3) {
                ForEach(addons.addons) { addon in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(addon.enabled ? SettingsLedgerStyle.ink : Color.white.opacity(0.13))
                        .frame(width: 10)
                        .help(addon.name)
                }
            }
            .frame(height: 28)
            .accessibilityHidden(true)
            fact("Catalogs", "\(enabled.reduce(0) { $0 + ($1.manifest?.catalogs.count ?? 0) })")
            fact("Sort", settings.streamSelection.sortMode.rawValue)
            fact("Autoplay", settings.streamSelection.autoplayMode.rawValue)
        }
    }

    private var subtitlePreview: some View {
        let style = playback.settings.subtitleStyle
        return VStack(alignment: .leading, spacing: 12) {
            heading("Preview", "\(style.fontSize)% · \(style.backgroundEnabled ? "Box" : "No box")")
            fact("Audio order", audioOrder)
            subtitleFrame(dark: darkScene, large: true, style: style)
            HStack(alignment: .top, spacing: 14) {
                ForEach([false, true], id: \.self) { dark in
                    Button { darkScene = dark } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            subtitleFrame(dark: dark, large: false, style: style)
                            Text(dark ? "LINK CLICK · dark" : "Dune: Part Two · bright")
                                .font(.system(size: 12))
                                .foregroundStyle(dark == darkScene ? SettingsLedgerStyle.ink : SettingsLedgerStyle.muted)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain).accessibilityAddTraits(dark == darkScene ? .isSelected : [])
                }
            }
        }
    }

    /// Preferred, secondary, then Other languages, in the order the player tries them.
    private var audioOrder: String {
        let play = playback.settings
        let codes = OtherLanguagesSummary.leading(play) + play.otherLanguages
        return codes.isEmpty ? "Default" : codes.map(LanguageCatalog.label(for:)).joined(separator: " → ")
    }

    private func subtitleFrame(dark: Bool, large: Bool, style: SubtitleStyle) -> some View {
        let outline = style.outlineEnabled ? min(4, max(0, style.outlineWidth)) : 0
        return Color.black.aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                GeometryReader { geometry in
                    artwork(dark ? "SettingsLinkClick" : "SettingsDune")
                        .scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                    Text("This is only the beginning.")
                        .font(.system(size: max(9, geometry.size.width * 0.040) * CGFloat(min(200, max(50, style.fontSize))) / 100))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4).padding(.vertical, 2)
                        .background(Color.black.opacity(style.backgroundEnabled ? min(1, max(0, style.backgroundOpacity)) : 0))
                        .shadow(color: .black.opacity(outline > 0 ? 1 : 0), radius: outline, y: 1)
                        .lineLimit(1).minimumScaleFactor(0.55)
                        .padding(.horizontal, 5)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, min(geometry.size.height * 0.65, (large ? 22 : 10) + style.bottomOffset * (large ? 0.45 : 0.22)))
                }
            }
            .clipShape(.rect(cornerRadius: 12))
            .accessibilityHidden(true)
    }

    private var appearancePreview: some View {
        let look = appearance.settings
        let posters = settings.posters
        return VStack(alignment: .leading, spacing: 14) {
            (look.amoledEnabled ? Color.black : SettingsLedgerStyle.canvas).aspectRatio(1.6, contentMode: .fit)
                .overlay {
                    GeometryReader { geometry in
                        let scale = geometry.size.width / 560
                        ZStack(alignment: .topLeading) {
                            if settings.home.showHero {
                                artwork("SettingsDune").scaledToFill()
                                    .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                                LinearGradient(colors: [.black.opacity(0.8), .clear], startPoint: .leading, endPoint: .trailing)
                                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                                VStack(alignment: .leading, spacing: 8 * scale) {
                                    if look.titleDisplay == .logo, Self.artImages["SettingsDuneLogo"] != nil {
                                        artwork("SettingsDuneLogo").scaledToFit()
                                            .frame(width: 140 * scale, height: 44 * scale)
                                    } else {
                                        Text("Dune: Part Two").font(.system(size: 26 * scale, weight: .bold))
                                    }
                                    Text("2024 · Science Fiction · 2h 46m").font(.system(size: 11 * scale))
                                    Text("Play").font(.system(size: 10 * scale, weight: .semibold))
                                        .foregroundStyle(.black).padding(.horizontal, 13 * scale).padding(.vertical, 5 * scale)
                                        .background(.white, in: Capsule())
                                }
                                .foregroundStyle(.white).padding(.leading, 40 * scale).padding(.top, 90 * scale)
                            }
                            if look.navBarGlowEnabled {
                                LinearGradient(colors: [Theme.lamp.opacity(0.23), .clear], startPoint: .leading, endPoint: .trailing)
                                    .frame(width: 85 * scale)
                            }
                            VStack(spacing: 12 * scale) {
                                ForEach(["magnifyingglass", "house.fill", "film", "tv", "books.vertical"], id: \.self) {
                                    Image(systemName: $0).font(.system(size: 10 * scale))
                                }
                            }.padding(12 * scale)
                            if settings.home.showContinueWatching {
                                VStack(alignment: .leading, spacing: 6 * scale) {
                                    Text("Continue watching").font(.system(size: 14 * scale, weight: .semibold))
                                    HStack(spacing: 8 * scale) {
                                        ForEach(["SettingsLinkClick", "SettingsDune", "SettingsSpiderVerse"], id: \.self) { name in
                                            artwork(name).scaledToFill()
                                                .frame(width: 150 * scale, height: 63 * scale).clipped()
                                                .overlay(alignment: .bottomLeading) {
                                                    Capsule().fill(Theme.lamp).frame(width: 24 * scale, height: 2 * scale).padding(4 * scale)
                                                }
                                                .clipShape(.rect(cornerRadius: 5 * scale))
                                        }
                                    }
                                }
                                .padding(.leading, 40 * scale).padding(.bottom, 12 * scale)
                                .frame(maxHeight: .infinity, alignment: .bottomLeading)
                            }
                        }
                    }
                }
                .clipShape(.rect(cornerRadius: 12))
                .accessibilityLabel("Home appearance preview")

            heading("Posters", "\(Int(posters.cardWidth)) pt · \(posters.shape.rawValue)")
            GeometryReader { geometry in
                let width = min(geometry.size.width / 2.25, posters.cardWidth * (geometry.size.width < 320 ? 0.8 : 1))
                HStack(alignment: .top, spacing: 12) {
                    poster("SettingsHailMary", title: "Project Hail Mary", year: "2026", width: width)
                    poster("SettingsApothecary", title: "The Apothecary Diaries", year: "2023", width: width)
                    poster("SettingsSpiderVerse", title: "Spider-Man: Across the Spider-Verse", year: "2023", width: width)
                    poster("SettingsDunePoster", title: "Dune", year: "2021", width: width)
                }
                .frame(width: geometry.size.width, alignment: .leading).clipped()
            }
            .frame(height: min(posters.cardWidth, 180) / posters.shape.aspect + 22)
        }
    }

    private func poster(_ name: String, title: String, year: String, width: CGFloat) -> some View {
        let model = settings.posters
        let corner = model.shape == .circle ? width / 2 : 12
        let shape = RoundedRectangle(cornerRadius: corner)
        return VStack(alignment: .leading, spacing: 6) {
            artwork(name).scaledToFill().frame(width: width, height: width / model.shape.aspect).clipped()
                .overlay(alignment: .topTrailing) {
                    if model.badgeSource != .none {
                        Text(posterBadge(year: year))
                            .font(.system(size: 10, design: .monospaced))
                            .padding(.horizontal, 5).padding(.vertical, 3)
                            .background(.black.opacity(0.75), in: Capsule()).padding(6)
                    }
                }
                .clipShape(shape)
                .overlay(shape.strokeBorder(.white.opacity(model.showBorder ? 0.17 : 0)))
                .shadow(color: .black.opacity(model.showShadow ? 0.6 : 0), radius: 4, y: 2)
            if model.labels == .always { Text(title).font(.system(size: 12)).lineLimit(1) }
        }.frame(width: width, alignment: .leading)
    }

    /// Shows where the badge goes and what kind it is. The rating is a star,
    /// not a number: the preview never invents a score.
    private func posterBadge(year: String) -> String {
        switch settings.posters.badgeSource {
        case .none: ""
        case .year: year
        case .rating: "★"
        case .ratingAndYear: "★ · \(year)"
        }
    }

    private static let artImages: [String: NSImage] = {
        let files = ["SettingsDune", "SettingsDuneLogo", "SettingsDunePoster", "SettingsLinkClick",
                     "SettingsHailMary", "SettingsApothecary", "SettingsSpiderVerse"]
        return Dictionary(uniqueKeysWithValues: files.compactMap { name in
            let ext = name == "SettingsDuneLogo" ? "png" : "jpg"
            guard let url = Bundle.module.url(forResource: name, withExtension: ext),
                  let image = NSImage(contentsOf: url) else { return nil }
            return (name, image)
        })
    }()

    @ViewBuilder private func artwork(_ name: String) -> some View {
        if let image = Self.artImages[name] { Image(nsImage: image).resizable() }
        else {
            // Preview stills are optional resources; without them the frame stays a
            // quiet tonal plate so the controls on top remain readable.
            LinearGradient(colors: [Color(white: 0.17), Color(white: 0.09)], startPoint: .top, endPoint: .bottom)
                .accessibilityHidden(true)
        }
    }

    private func changeSummary(_ fields: [SettingsLedgerField]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            heading("All settings", "1 mark = 1 preference")
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(fields.count)").font(.system(size: 44, weight: .semibold)).monospacedDigit()
                Text("changed from default").foregroundStyle(SettingsLedgerStyle.secondary)
            }
            ForEach(SettingsArea.allCases.dropFirst()) { area in
                let group = SettingsLedgerFields.all.filter { $0.chapter.area == area }
                let count = fields.count { $0.chapter.area == area }
                HStack(spacing: 12) {
                    Text(area.title).frame(width: 80, alignment: .leading)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 6, maximum: 6), spacing: 3)], spacing: 4) {
                        ForEach(group) { field in
                            Circle().fill(field.isChanged() ? .white : .white.opacity(0.18)).frame(width: 6, height: 6)
                        }
                    }.accessibilityHidden(true)
                    Text("\(count)").monospacedDigit()
                }.frame(minHeight: 38)
                    .overlay(alignment: .top) { Rectangle().fill(SettingsLedgerStyle.line).frame(height: 1) }
            }
            Button("Reset all \(fields.count)") { history.reset(fields, label: "Settings reset") }
                .buttonStyle(.bordered).disabled(fields.isEmpty)
        }
    }

    private func heading(_ title: String, _ detail: String = "") -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Text(detail).foregroundStyle(SettingsLedgerStyle.muted).lineLimit(1)
        }.frame(height: 24)
    }

    private func fact(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(SettingsLedgerStyle.secondary)
            Spacer(minLength: 8)
            Text(value).font(.system(size: 12, design: .monospaced)).lineLimit(1)
        }
        .frame(minHeight: 32)
        .overlay(alignment: .top) { Rectangle().fill(SettingsLedgerStyle.line).frame(height: 1) }
    }

    static func meter(_ title: String, value: Double, fact: String) -> some View {
        HStack(spacing: 12) {
            Text(title).foregroundStyle(SettingsLedgerStyle.secondary)
                .frame(minWidth: 108, alignment: .leading).lineLimit(1)
            GeometryReader { geometry in
                Capsule().fill(.white.opacity(0.13))
                    .overlay(alignment: .leading) {
                        Capsule().fill(SettingsLedgerStyle.ink)
                            .frame(width: geometry.size.width * min(1, max(0, value)))
                    }
            }.frame(height: 4).accessibilityHidden(true)
            Text(fact).font(.system(size: 12, design: .monospaced)).lineLimit(1)
                .frame(minWidth: 76, alignment: .trailing)
        }
        .frame(minHeight: 28)
    }
}
