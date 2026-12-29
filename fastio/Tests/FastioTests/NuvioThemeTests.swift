import SwiftUI
import Testing
import GameController
@testable import Fastio

struct NuvioThemeTests {
    @Test func darkAtLaunchAndOnUpgrade() throws {
        let decoder = JSONDecoder()
        let legacy = Data(#"{"appearance":{"themePreset":"jade","amoledEnabled":false,"navBarStyle":"compact","rememberLastProfile":false}}"#.utf8)
        let upgraded = try decoder.decode(AppData.self, from: legacy)
        let malformed = try decoder.decode(AppearanceSettings.self, from:
            Data(#"{"interfaceTheme":"unavailable","nuvio":{"amoled":"yes"},"themePreset":"ocean"}"#.utf8))
        for settings in [AppearanceSettings(), upgraded.appearance, malformed] {
            #expect(settings.interfaceTheme == .nuvio)
            #expect(settings.activeThemePreset == "white")
            #expect(settings.activeAMOLED)
            #expect(settings.themeSelection.canvas == Color.black)
            #expect(settings.themeSelection.palette.nativeAccentHex == "#F5F5F5")
            #expect(settings.themeSelection.surface == Color(hex: "1A1A1A"))
            #expect(settings.themeSelection.raised == Color(hex: "222222"))
            #expect(settings.desktopNavigationLayout == .sidebar)
            #expect(settings.activeNavBarStyle == .adaptive)
        }
        var old = upgraded.appearance
        old.interfaceTheme = .fastio
        #expect(old.activeThemePreset == "jade")
        #expect(!old.activeAMOLED)
        #expect(old.activeNavBarStyle == .compact)
        #expect(!old.rememberLastProfile)
        #expect(old.themeSelection.canvas == Color(hex: "0C0B0A"))
    }

    @Test func persistsIndependentChoicesByProfileAndInterface() throws {
        let profileA = UUID()
        let profileB = UUID()
        var original = AppearanceSettings(themePreset: "ocean", amoledEnabled: true, navBarStyle: "classic")
        original.appearanceProfileID = profileA
        original.activeThemePreset = "custom"
        original.activeCustomAccentColors = ["001122", "abcdef", "987654"]
        original.activeAMOLED = false
        original.desktopNavigationLayout = .topBar
        original.activeNavBarStyle = .compact
        original.activeNavBarGlow = false
        original.controllerNavigationSounds = false
        original.controllerInputEnabled = false
        original.appearanceProfileID = profileB
        #expect(original.activeThemePreset == "white")
        #expect(original.activeCustomAccentColors == nil)
        original.activeThemePreset = "crimson"
        let data = try JSONEncoder().encode(original)
        #expect(!String(decoding: data, as: UTF8.self).contains("appearanceProfileID"))
        var next = try JSONDecoder().decode(AppearanceSettings.self, from: data)
        next.appearanceProfileID = profileB
        #expect(next.themeSelection.palette.nativeAccentHex == "#E53935")
        #expect(next.themeSelection.canvas == Color(hex: "0D0D0D"))
        next.appearanceProfileID = profileA
        #expect(next.themeSelection.accents == ["001122", "ABCDEF", "987654"])
        #expect(next.desktopNavigationLayout == .topBar)
        #expect(next.activeNavBarStyle == .compact)
        #expect(!next.activeNavBarGlow)
        #expect(!next.controllerNavigationSounds)
        #expect(!next.controllerInputEnabled)
        next.interfaceTheme = .fastio
        #expect(next.activeThemePreset == "ocean")
        #expect(next.activeNavBarStyle == .classic)
        #expect(next.activeAMOLED)
        #expect(next.themeSelection.lamp == Color(hex: "F04A2F"))
        let fastio = try JSONDecoder().decode(AppearanceSettings.self, from: JSONEncoder().encode(next))
        #expect(fastio.interfaceTheme == .fastio)
    }

    @Test func allDesktopAccentsHaveAnIndependentDarkScheme() {
        #expect(Set(ThemePreset.desktopOrder) == Set(ThemePreset.allCases))
        for preset in ThemePreset.allCases {
            var value = AppearanceSettings()
            value.activeThemePreset = preset.rawValue
            #expect(value.themeSelection.palette == preset.desktopPalette)
            #expect(value.themeSelection.lamp == preset.desktopPalette.secondary)
            #expect(value.themeSelection.canvas == Color.black)
            value.activeAMOLED = false
            #expect(value.themeSelection.canvas == preset.desktopPalette.background)
            #expect(value.themeSelection.surface == preset.desktopPalette.backgroundElevated)
        }
    }

    @Test func customAccentUsesBrightestFocusAndLastVariant() throws {
        let value = try #require(NuvioPalette.customDesktop(["ffffff", "111111", "aabbcc"]))
        #expect(value.nativeAccentHex == "#FFFFFF")
        #expect(value.secondary == Color(hex: "111111"))
        #expect(value.secondaryVariant == Color(hex: "AABBCC"))
        #expect(value.onSecondary == Color.white)
        #expect(value.onSecondaryVariant == Color.black)
        #expect(value.accentGradient.count == 3)
        let solid = try #require(NuvioPalette.customDesktop(["ABABAB"]))
        #expect(solid.accentGradient.count == 1)
        #expect(solid.onSecondary == Color.black)
        #expect(NuvioPalette.customDesktop(["Q12345"]) == nil)
        #expect(NuvioPalette.customDesktop(["000000", "FFFFFF"]) == nil)
    }

    @Test func sidebarAndTopBarFollowDesktopBreakpoints() {
        let metrics = NuvioNavigationMetrics(size: CGSize(width: 1280, height: 820), layout: .sidebar, style: .adaptive)
        #expect(metrics.leading == 68)
        #expect(!metrics.expanded(hover: false, profiles: false))
        #expect(metrics.expanded(hover: true, profiles: false))
        #expect(!metrics.showTopLabels(tab: .home, hover: false, scrolled: false, hero: true))
        #expect(metrics.showTopLabels(tab: .settings, hover: false, scrolled: false, hero: false))
        let expanded = NuvioNavigationMetrics(size: CGSize(width: 1280, height: 820), layout: .sidebar, style: .expanded)
        #expect(expanded.leading == 192)
        let compact = NuvioNavigationMetrics(size: CGSize(width: 1024, height: 680), layout: .sidebar, style: .compact)
        #expect(!compact.expanded(hover: true, profiles: false))
        #expect(compact.expanded(hover: false, profiles: true))
        let narrow = NuvioNavigationMetrics(size: CGSize(width: 767, height: 680), layout: .sidebar, style: .adaptive)
        #expect(narrow.top && narrow.leading == 0)
        #expect(NuvioDesktop.scale(width: 1920, height: 1200) == 1.18)
        #expect(NuvioNavigationMetrics.tabs == [.home, .search, .library, .settings])
        #expect(Set(NuvioNavigationMetrics.tabs + NuvioNavigationMetrics.extras) == Set(AppTab.allCases))
        #expect(NuvioNavigationMetrics.columnOffset(height: 900, profiles: 0) == 0)
        #expect(NuvioNavigationMetrics.columnOffset(height: 680, profiles: 6) > 0)
        #expect(NuvioDesktop.tween(320, reduced: true) == nil)
        #expect(NuvioDesktop.standard(220, reduced: true) == nil)
    }

    @Test @MainActor func directionalFeedbackAndScrubbingRespectBounds() {
        #expect(NavigationCue.key(123) == .navigate)
        #expect(NavigationCue.key(53) == .back)
        #expect(NavigationCue.key(36) == .select)
        #expect(NavigationCue.key(0) == nil)
        #expect(NuvioTopBar.position(x: -60, width: 44, rtl: false) == 0)
        #expect(NuvioTopBar.position(x: 900, width: 44, rtl: false) == 3)
        #expect(NuvioTopBar.position(x: 26, width: 44, rtl: true) == 3)
        #expect(NuvioTopBar.position(x: 26, width: 0, rtl: false) == 0)
    }
}

extension NuvioThemeTests {
    @Test @MainActor func posterGeometryMatchesScrollVisibilityAndLoadingPlaceholders() throws {
        var style = PosterCustomization()
        #expect(style.desktopCornerRadius == 12)
        #expect(style.showLibraryBadge)
        #expect(!style.alwaysShowLandscapeClearlogo)
        let sized = NuvioPosterMetrics(style: style, scale: 1)
        #expect(sized.size.width == 176)
        #expect(sized.radius == 12)
        #expect(sized.spacing == 10)
        #expect(sized.step == 186)
        #expect(sized.hoverScale == 1.045)
        #expect(sized.detail)
        style.cardWidth = 140
        style.desktopCornerRadius = 4
        style.showLibraryBadge = false
        style.alwaysShowLandscapeClearlogo = true
        let loaded = try JSONDecoder().decode(PosterCustomization.self, from: JSONEncoder().encode(style))
        #expect(loaded == style)
        for shape in PosterShape.allCases {
            style.shape = shape
            for scale: CGFloat in [1, 1.18] {
                let metrics = NuvioPosterMetrics(style: style, scale: scale)
                let skeleton = HomeShelfGeometry(style: style, scale: scale)
                #expect(skeleton.height == metrics.height)
                #expect(skeleton.step == metrics.step)
                #expect(skeleton.artHeight == metrics.size.height)
                #expect(skeleton.artOrigin == metrics.header + metrics.headerGap)
                let left = 3 * metrics.step
                let right = left + metrics.size.width
                #expect(metrics.ordinal(at: left + 1) == 3)
                #expect(HomeRowMeasurement.visibleRange(left: left, right: right, count: 20, metrics: metrics) == 3..<4)
                let viewport = CGRect(x: left, y: 0, width: metrics.size.width, height: metrics.cellHeight)
                #expect(HomeShelfArtwork.bufferedRange(viewport, count: 20, stride: metrics.step) == 2..<5)
            }
        }
        style.shape = .landscape
        style.labels = .never
        let landscape = NuvioPosterMetrics(style: style, scale: 1)
        #expect(abs(landscape.size.width - 196 * 180.0 / 110.0) < 0.001)
        #expect(abs(landscape.size.width / landscape.size.height - 1.77) < 0.001)
        #expect(landscape.labelHeight == 0)
        #expect(!landscape.detail)
    }

    @Test @MainActor func coverCancelsOnlyPendingArtworkAndReturnRetriesOnce() async {
        var attempts = 0
        let work = HomeShelfImageWork {
            attempts += 1
            return true
        }
        work.resume()
        let first = work.task
        work.pause()
        #expect(first?.isCancelled == true)
        #expect(!work.running)
        #expect(!work.finished)
        work.resume()
        work.resume()
        await work.task?.value
        #expect(attempts == 1)
        #expect(work.finished)
        work.pause()
        work.resume()
        #expect(!work.running)
        #expect(attempts == 1)
        var passes = 0
        let suspended = HomeShelfImageWork {
            passes += 1
            return passes > 1
        }
        suspended.resume()
        await suspended.task?.value
        #expect(!suspended.finished)
        suspended.pause()
        suspended.resume()
        await suspended.task?.value
        #expect(suspended.finished && passes == 2)
    }
}

extension NuvioThemeTests {
    @Test func badgesRespectMediaTypeCompleteSeriesAndVisibilityChoice() {
        let movie = MediaItem(id: "same", type: .movie, name: "Film")
        var show = MediaItem(id: "same", type: .series, name: "Series")
        show.videos = [Video(id: "same:1:1"), Video(id: "same:1:2")]
        let series = [show.id: show]
        let library = [LibraryItem(id: "same", type: "series", name: "Series")]
        let mark = WatchedItem(id: "film:same", itemID: "same", type: "film", name: "Film")
        let entries = (1...2).map { (episode: Int) in
            WatchHistoryEntry(id: "same:1:\(episode)", itemID: "same", mediaType: "tv", title: "Series",
                              season: 1, episode: episode, watched: true)
        }
        let partial = NuvioPosterIndex(profile: nil, library: library, marks: [mark], entries: [entries[0]], series: series)
        #expect(partial.marker(for: movie, showLibrary: false) == .watched)
        #expect(partial.marker(for: show, showLibrary: true) == .library)
        #expect(partial.marker(for: show, showLibrary: false) == nil)
        let complete = NuvioPosterIndex(profile: nil, library: library, marks: [], entries: entries, series: series)
        #expect(complete.marker(for: show, showLibrary: true) == .watched)
        #expect(complete.marker(for: movie, showLibrary: true) == nil)
    }
}

extension NuvioThemeTests {
    @Test func launchPromptRequiresTheSameUnlockedProfileAccountAndPlayer() throws {
        let profile = Profile(name: "Test", avatarEmoji: "T", avatarColorHex: "#444444")
        let auth = AuthState.authenticated(userId: "account-a", email: nil, isAnonymous: false)
        let other = AuthState.authenticated(userId: "account-b", email: nil, isAnonymous: false)
        let scope = try #require(NuvioResumeScope(profile: profile, confirmed: nil, auth: auth, historyReady: true))
        let alternate = try #require(NuvioResumeScope(profile: profile, confirmed: nil, auth: other, historyReady: true))
        #expect(scope.name != alternate.name)
        #expect(!scope.name.contains("account-a"))
        #expect(NuvioResumeScope(profile: profile, confirmed: nil, auth: .loading, historyReady: true) == nil)
        #expect(NuvioResumeScope(profile: profile, confirmed: nil, auth: auth, historyReady: false) == nil)
        var locked = profile
        locked.pinEnabled = true
        locked.pinHash = "test"
        #expect(NuvioResumeScope(profile: locked, confirmed: nil, auth: auth, historyReady: true) == nil)
        #expect(NuvioResumeScope(profile: locked, confirmed: profile.id, auth: auth, historyReady: true) == scope)
        locked.remoteOwnerID = "account-b"
        #expect(NuvioResumeScope(profile: locked, confirmed: profile.id, auth: auth, historyReady: true) == nil)
        let identity = PlaybackIdentity(itemID: "tt1234", mediaType: .series, title: "Synthetic", poster: nil,
                                        season: 1, episode: 2, resumeSeconds: 0, cacheKey: nil, nextEpisode: nil)
        let sample = PlaybackTelemetry(sessionID: UUID(), itemID: "tt1234", mediaType: "series", title: "Synthetic",
                                       poster: nil, season: 1, episode: 2, position: 42, duration: 600,
                                       paused: true, buffering: false)
        func capture(_ owner: NuvioResumeScope?, _ id: UUID?, enabled: Bool = true, running: Bool = true,
                     telemetry: PlaybackTelemetry? = nil) -> NuvioResumeHint? {
            NuvioResumeHint.captured(scope: scope, playingScope: owner, playingProfile: id, enabled: enabled,
                                     running: running, identity: identity, telemetry: telemetry ?? sample)
        }
        let hint = try #require(capture(scope, profile.id))
        #expect(capture(alternate, profile.id) == nil)
        #expect(capture(scope, UUID()) == nil)
        #expect(capture(scope, profile.id, enabled: false) == nil)
        #expect(capture(scope, profile.id, running: false) == nil)
        var wrong = sample
        wrong.episode = 3
        #expect(capture(scope, profile.id, telemetry: wrong) == nil)
        let fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(hint)) as? [String: Any])
        #expect(Set(fields.keys) == ["itemID", "type", "season", "episode"])
        #expect(NuvioResumeHint(itemID: "https://example.invalid/stream", type: .movie, season: nil, episode: nil) == nil)
        #expect(NuvioResumeHint(itemID: "/missing/file", type: .movie, season: nil, episode: nil) == nil)
        #expect(NuvioResumeHint(itemID: "tmdb:1234", type: .movie, season: nil, episode: nil) != nil)
        let output = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".review/theme-test-\(UUID().uuidString)", isDirectory: true)
        let file = output.appendingPathComponent("launch.json")
        defer { try? FileManager.default.removeItem(at: output) }
        NuvioResumeHint.write(hint, at: file)
        #expect(NuvioResumeHint.consume(at: file) == hint)
        #expect(NuvioResumeHint.consume(at: file) == nil)
        try Data(#"{"itemID":"https://example.invalid","type":"movie"}"#.utf8).write(to: file)
        #expect(NuvioResumeHint.consume(at: file) == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func launchHintRevalidatesTheProgressAndEpisode() throws {
        let hint = try #require(NuvioResumeHint(itemID: "tt1", type: .series, season: 1, episode: 2))
        var row = WatchHistoryEntry(id: "tt1:1:2", itemID: "tt1", mediaType: "series", title: "Series",
                                    positionSeconds: 20, durationSeconds: 600, season: 1, episode: 2)
        #expect(hint.resolve(in: [], queue: []) == nil)
        #expect(hint.resolve(in: [row], queue: [])?.positionSeconds == 20)
        row.positionSeconds = 599
        #expect(hint.resolve(in: [row], queue: []) == nil)
        let next = WatchHistoryEntry(id: "tt1:1:3", itemID: "tt1", mediaType: "series", title: "Series",
                                     season: 1, episode: 3)
        #expect(hint.resolve(in: [row], queue: [next])?.episode == 3)
        row.season = 2
        #expect(hint.resolve(in: [row], queue: [next]) == nil)
    }
}

extension NuvioThemeTests {
    @Test @MainActor func yearFitsLoadedSearchShelfAtBothDesktopSizes() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        try #require(app.activationPolicy() == .prohibited)
        let style = PosterCustomization()
        let item = MediaItem(id: "tmdb:100", type: .movie, name: "Offline title", year: 2024)
        for size in [CGSize(width: 1024, height: 680), CGSize(width: 1440, height: 900)] {
            let scale = NuvioDesktop.scale(width: size.width, height: size.height)
            let metrics = NuvioPosterMetrics(style: style, scale: scale)
            let poster = HomePosterCard(item: item, width: metrics.size.width)
                .environment(\.catalogCardStyle, style)
                .environment(\.nuvioDesktopScale, scale)
                .environment(\.screenIsActive, false)
            let actual = NSHostingView(rootView: poster).fittingSize.height
            #expect(actual <= metrics.rowHeight + 1)
            #expect(actual > metrics.size.height + 30 * scale)
            let shelf = HomeCatalogRowSection(title: "Featured", items: [item], onSeeAll: {})
                .environment(\.catalogCardStyle, style)
                .environment(\.nuvioDesktopScale, scale)
                .environment(\.screenIsActive, false)
                .frame(width: size.width - 68 * scale)
            let height = NSHostingView(rootView: shelf).fittingSize.height
            #expect(abs(height - metrics.height) <= 1)
        }
    }
}

extension NuvioThemeTests {
    @Test func catalogOrderKeepsEachAddonsRowsTogether() {
        let order = NuvioCatalogOrder.follow(
            addons: ["provider-a/movie/new", "provider-a/series/new", "provider-b/movie/new"],
            collections: ["collection/one", "collection/two"],
            reference: ["provider-a/movie/new", "collection/one", "provider-b/movie/new", "missing", "collection/one"])
        #expect(order == ["provider-a/movie/new", "provider-a/series/new", "collection/one", "provider-b/movie/new", "collection/two"])
        let moved = NuvioCatalogOrder.moving("collection/one", in: order, direction: -1)
        #expect(moved == ["collection/one", "provider-a/movie/new", "provider-a/series/new", "provider-b/movie/new", "collection/two"])
        #expect(NuvioCatalogOrder.moving("provider-a/movie/new", in: order, direction: 1) == nil)
    }

    @Test func newDesktopPreferencesKeepTheHistoricalDocumentIntact() throws {
        var current = HomePreferences.nuvioDefaults
        #expect(current.showTypeCaption && current.showUnairedNextUp && current.upNextFromFurthest)
        #expect(current.showPremieres && current.showResumePromptOnLaunch)
        #expect(current.continueWatchingAction == .stream && !current.followAddonsOrder)
        #expect(current.homeBackgroundMode == .normal)
        current.homeBackgroundMode = .cinematic
        current.followAddonsOrder = true
        current.continueWatchingAction = .detailsForUpcoming
        current.showResumePromptOnLaunch = false
        current.showPremieres = false
        let decoded = try JSONDecoder().decode(HomePreferences.self, from: JSONEncoder().encode(current))
        #expect(decoded == current)
        #expect(decoded.continueWatchingAction.opensDetails(unaired: true))
        #expect(!decoded.continueWatchingAction.opensDetails(unaired: false))
        let previous = HomePreferences()
        let previousData = try JSONEncoder().encode(previous)
        #expect(try JSONDecoder().decode(HomePreferences.self, from: previousData) == previous)
        #expect(!previous.showTypeCaption && !previous.showUnairedNextUp && !previous.upNextFromFurthest)
    }

    @Test func continueWatchingTracksDesktopMetricsAndReleaseWindows() throws {
        let style = PosterCustomization()
        let card = NuvioContinueMetrics(page: 1280, scale: 1, poster: style, style: .card)
        #expect(abs(card.size.width - 345.6) < 0.01)
        #expect(abs(card.size.width / card.size.height - 1.77) < 0.001)
        let wide = NuvioContinueMetrics(page: 1000, scale: 1, poster: style, style: .wide)
        #expect(wide.size == CGSize(width: 320, height: 130))
        let poster = NuvioContinueMetrics(page: 1280, scale: 1, poster: style, style: .poster)
        #expect(poster.size.width == 176 && poster.gap == 18)

        let now = try #require(homeReleaseDate("2026-12-21"))
        let first = Video(id: "new:1:1", season: 1, episode: 1, released: "2026-12-24")
        let later = Video(id: "old:1:2", season: 1, episode: 2, released: "2026-12-20")
        let fresh = LibraryItem(id: "new", type: "series", name: "New series")
        let old = LibraryItem(id: "old", type: "series", name: "Old series")
        let released = WatchHistoryEntry(id: later.id, itemID: old.id, mediaType: "series", title: old.name,
                                         updatedAt: now, season: 1, episode: 2)
        var prefs = HomePreferences.nuvioDefaults
        prefs.continueWatchingSort = .upcoming
        prefs.seriesMetadata["old"] = MediaItem(id: old.id, type: .series, name: old.name, videos: [later])
        prefs.seriesMetadata["new"] = MediaItem(id: fresh.id, type: .series, name: fresh.name, videos: [first])
        let candidates = NuvioPremiereCandidate.candidates(library: [old, fresh], watched: [], history: [released],
                                                           metadata: prefs.seriesMetadata, year: 2026)
        #expect(candidates.map(\.id) == ["new"])
        func projection(at date: Date) -> NuvioContinueRows {
            NuvioContinueRows(history: [released], preferences: prefs, candidates: candidates, fetched: [:], now: date)
        }
        #expect(projection(at: now).main.map(\.id) == [later.id])
        #expect(projection(at: now).upcoming.map(\.id) == [first.id])
        #expect(projection(at: now + 4 * 86400).main.first?.id == first.id)
        #expect(projection(at: now + 11 * 86400).main.map(\.id) == [later.id])
        prefs.showPremieres = false
        #expect(projection(at: now).upcoming.isEmpty)
        prefs.showPremieres = true
        prefs.dismissedEntries[first.id] = now
        #expect(projection(at: now).upcoming.isEmpty)
        let progress = WatchHistoryEntry(id: "film", itemID: "film", mediaType: "movie", title: "Film",
                                         positionSeconds: 61, durationSeconds: 4200)
        #expect(NuvioContinueStatus(entry: progress, release: nil) == .remaining("1h 8m left"))
    }
}

extension NuvioThemeTests {
    @Test func profileChooserLayoutMotionAndAddGate() {
        let full = NuvioProfileMetrics(size: CGSize(width: 1440, height: 900), profiles: 6, editing: true)
        #expect(full.tablet && full.cells == 6 && full.columns == 6)
        let normal = NuvioProfileMetrics(size: CGSize(width: 1024, height: 680), profiles: 4, editing: false)
        #expect(normal.cells == 4 && normal.columns == 4 && normal.width == 668)
        let editor = NuvioProfileMetrics(size: CGSize(width: 1024, height: 680), profiles: 4, editing: true)
        #expect(editor.cells == 5 && editor.columns == 5)
        let small = NuvioProfileMetrics(size: CGSize(width: 390, height: 844), profiles: 4, editing: true)
        #expect(small.columns == 2 && !small.tablet && small.width <= 342)
        #expect(abs(NuvioProfileMetrics.delay(index: 5) - 0.55) < 0.001)
        #expect(abs(NuvioLaunchPose.at(frame: 0).scale - 3.249) < 0.001)
        #expect(NuvioLaunchPose.at(frame: 72).scale == 1)
        #expect(NuvioLaunchPose.at(frame: 72).offset < -58)
    }

    @Test func detailGeometryUsesSourceMinimumHeightAndScrollFade() {
        let viewport = CGSize(width: 956, height: 680)
        let page = DetailLayout(viewport: viewport, series: true, reservePanel: false, desktopScale: 1)
        #expect(page.heroHeight == 660)
        #expect(page.leading == 24 && page.trailing == 24)
        #expect(page.panelSpace == 0)
        let image = NuvioHeroLayout(width: viewport.width, height: viewport.height, rail: 68,
                                    detailHeight: page.heroHeight, desktopScale: 1)
        #expect(image.imageSize(rail: 68) == CGSize(width: 1024, height: 680))
        #expect(image.detailOpacity(at: 0) == 1)
        #expect(abs(image.detailOpacity(at: 495) - 0.14) < 0.001)
        #expect(image.detailOpacity(at: 720) == image.detailOpacity(at: 495))
        let open = DetailLayout(viewport: viewport, series: false, reservePanel: true, desktopScale: 1)
        #expect(open.copyWidth >= 520 && open.panelSpace > 0)
    }

    @Test func libraryColumnsAndFacetIndexUseTheActiveSource() {
        for (width, expected) in [(800, 3), (840, 4), (1000, 5), (1200, 6), (1400, 7)] {
            let shape = CGSize(width: CGFloat(width), height: 1000)
            let metrics = LibraryWallLayout(desktop: shape, scale: 1, preferredWidth: 126)
            #expect(metrics.count == expected)
            #expect(abs(metrics.cardWidth * CGFloat(expected) + CGFloat(expected - 1) * 12 - (shape.width - 32)) < 0.01)
            #expect(metrics.destination(from: 1, direction: .down, total: 20) == expected + 1)
        }
        let wide = LibraryWallLayout(desktop: CGSize(width: 3200, height: 900), scale: 1, preferredWidth: 126)
        #expect(wide.count > 7)
        let local = LibraryItem(id: "1", type: "series", name: "Local", releaseInfo: "2021", genres: ["Comedy"])
        let remote = LibraryItem(id: "2", type: "movie", name: "Other", releaseInfo: "2024-10-01", genres: ["Drama", "Crime"])
        let facets = NuvioLibraryFacets(input: .init(local: [local], remote: [remote], source: .trakt))
        #expect(facets.types == ["movie"] && facets.years == ["2024"])
        #expect(facets.genres == ["Crime", "Drama"])
        #expect(facets.saved == [BrowseTitleKey(local)])
    }
}

extension NuvioThemeTests {
    @Test func resolvesDesktopLocalesAndDirectionWithoutLoadingEnglish() {
        #expect(NuvioLanguage.resolve("device", preferred: ["zh-TW"]) == "zh-Hant")
        #expect(NuvioLanguage.resolve("pt_BR") == "pt-BR")
        #expect(NuvioLanguage.resolve("no") == "nb")
        #expect(NuvioLanguage.resolve("zh-Hans") == "zh")
        #expect(NuvioLanguage.resolve("unknown") == "en")
        #expect(NuvioLanguage.isRTL("he") && NuvioLanguage.isRTL("ar") && NuvioLanguage.isRTL("ur"))
        #expect(!NuvioLanguage.isRTL("ru"))
        #expect(NuvioLanguage.load("en").isEmpty)
        #expect(NuvioLanguage.load("ta").isEmpty)
        #expect(NuvioLanguage.load("../unknown").isEmpty)
        #expect(Set(AppLanguageOption.desktop.map(\.code)) == Set(["device"] + NuvioLanguage.supported))
    }

    @Test func bundledDesktopLabelsMatchTheRelease() {
        for tag in NuvioLanguage.supported where tag != "en" && tag != "ta" {
            let table = NuvioLanguage.load(tag)
            #expect(!table.isEmpty)
            #expect(!table.values.contains { $0.contains("://") || $0.contains("@") })
        }
        #expect(NuvioLanguage.load("ru")["Search"] == "Поиск")
        #expect(NuvioLanguage.load("he")["Settings"] == "הגדרות")
        #expect(NuvioLanguage.load("ro")["Settings"] == "Setări")
        #expect(NuvioLanguage.load("zh-Hant")["Search"] == "搜尋")
    }

    @Test @MainActor func desktopSearchOpensNativeSettings() throws {
        let rows = SettingsSearchIndex.desktopEntries
        func page(_ title: String) throws -> NuvioSettingsPage {
            let row = try #require(rows.first { $0.title == title })
            return NuvioSettingsPage(search: row)
        }
        #expect(try page("Show Premieres in Continue Watching") == .route(.continueWatching))
        #expect(try page("Resume prompt on launch") == .route(.continueWatching))
        #expect(try page("Enable Hover Preview") == .hover)
        #expect(try page("Glass glow") == .layout)
        #expect(try page("Landscape Posters") == .route(.posters))
        #expect(try page("Follow addons order") == .route(.home))
    }
}

extension NuvioThemeTests {
    @Test func pointerTravelMatchesDesktopSlopLockAndDirection() {
        var pan = NuvioShelfDrag(point: .zero, time: 0, scale: 1.25)
        #expect(pan.move(to: CGPoint(x: -8, y: 5), time: 0.01) == nil)
        #expect(pan.move(to: CGPoint(x: -14, y: 6), time: 0.02) == 4)
        #expect(pan.axis == .horizontal)
        #expect(pan.move(to: CGPoint(x: -16, y: 42), time: 0.03) == 2)
        var vertical = NuvioShelfDrag(point: .zero, time: 0, scale: 1)
        #expect(vertical.move(to: CGPoint(x: 5, y: 17), time: 0.01) == 9)
        #expect(vertical.axis == .vertical)
        #expect(vertical.move(to: CGPoint(x: 50, y: -2), time: 0.02) == -19)
    }

    @Test func desktopShelfVelocityCancelsAfterPauseAndRejectsJitter() {
        var pan = NuvioShelfDrag(point: .zero, time: 0, scale: 1)
        for i in 1...4 {
            _ = pan.move(to: CGPoint(x: -10 * i, y: 0), time: Double(i) / 100)
        }
        #expect(abs(pan.release(time: 0.041) - 1000) < 0.001)
        _ = pan.move(to: CGPoint(x: -38, y: 0), time: 0.05)
        #expect(pan.release(time: 0.055) > 0)
        _ = pan.move(to: CGPoint(x: -35, y: 0), time: 0.06)
        #expect(pan.release(time: 0.061) < 0)
        #expect(pan.release(time: 0.11) == 0)
        _ = pan.move(to: CGPoint(x: -60, y: 0), time: 0.15)
        #expect(pan.release(time: 0.151) == 0)
        _ = pan.move(to: CGPoint(x: -2000, y: 0), time: 0.16)
        #expect(pan.release(time: 0.161) == 8000)
    }

    @Test func desktopShelfPagesAndCoastAreBounded() throws {
        #expect(NuvioShelfDrag.page(width: 1040, leading: 20, trailing: 20, direction: 1) == 900)
        #expect(NuvioShelfDrag.page(width: 1040, leading: 20, trailing: 20, direction: -1) == -900)
        #expect(NuvioShelfDrag.coast(velocity: 0, scale: 1, room: 100) == nil)
        #expect(NuvioShelfDrag.coast(velocity: 4000, scale: 1, room: 0) == nil)
        let limited = try #require(NuvioShelfDrag.coast(velocity: -3500, scale: 1, room: 30))
        #expect(limited.distance == -30)
        let free = try #require(NuvioShelfDrag.coast(velocity: 3500, scale: 1, room: 10000))
        #expect(free.distance > 30 && free.duration > limited.duration)
    }

    @MainActor @Test func pointerSwitchOnlyHidesTheCurrentlyFocusedAppKitCell() {
        final class Cell: NuvioFocusedCell {
            var events: [Bool] = []
            func showKeyboardRing(_ enabled: Bool) { events.append(enabled) }
        }
        let state = NuvioInputState()
        let first = Cell(), second = Cell()
        state.focus(first)
        state.setKeyboard(true)
        state.setKeyboard(true)
        state.focus(second)
        state.blur(first)
        state.setKeyboard(false)
        #expect(first.events == [false, true, false])
        #expect(second.events == [true, false])
    }
}

extension NuvioThemeTests {
    @MainActor @Test func desktopBumpersAndMenuShortcutsMatchMac() {
        #expect(NuvioNavigationMetrics.adjacent(to: .home, by: -1) == .settings)
        #expect(NuvioNavigationMetrics.adjacent(to: .settings, by: 1) == .home)
        #expect(NuvioNavigationMetrics.adjacent(to: .search, by: 1) == .library)
        #expect(PadAction.previousFocus.desktopKey(for: nil)?.flags == [.control, .shift])
        #expect(PadAction.nextFocus.desktopKey(for: nil)?.flags == .control)
        #expect(PadAction.search.desktopKey(for: nil)?.text == "k")
        #expect(PadAction.navigation.desktopKey(for: nil)?.text == "b")
        #expect(PadAction.view.desktopKey(for: nil)?.text == "b")
        #expect(PadAction.secondary.desktopKey(for: nil)?.code == 109)
        #expect(PadAction.secondary.desktopKey(for: NSTextView()) == nil)
        #expect(PadAction.pageUp.desktopKey(for: nil)?.code == 116)
        #expect(PadAction.pageDown.desktopKey(for: nil)?.code == 121)
        #expect(PadAction.navigation.key(for: nil) == nil)
    }

    @Test func gamepadPlaybackActionsUseOnlyReadyFiniteSamples() {
        var sample = PlaybackControlSample(sessionID: UUID(), mediaKey: "fixture", position: 33, duration: 100,
                                           paused: false, buffering: false, rate: 1, ready: true)
        #expect(NuvioPlayerPadCommand(.previousFocus, sample: sample) == .seek(23))
        #expect(NuvioPlayerPadCommand(.nextFocus, sample: sample) == .seek(43))
        #expect(NuvioPlayerPadCommand(.secondary, sample: sample) == .audio)
        #expect(NuvioPlayerPadCommand(.search, sample: sample) == .subtitles)
        #expect(NuvioPlayerPadCommand(.navigation, sample: sample) == .episodes)
        #expect(NuvioPlayerPadCommand(.view, sample: sample) == .sources)
        #expect(NuvioPlayerPadCommand(.back, sample: sample) == nil)
        sample.position = 2
        #expect(NuvioPlayerPadCommand(.pageUp, sample: sample) == .seek(0))
        sample.position = 99
        #expect(NuvioPlayerPadCommand(.pageDown, sample: sample) == .seek(100))
        sample.duration = .infinity
        #expect(NuvioPlayerPadCommand(.pageDown, sample: sample) == nil)
        sample.position = .nan
        sample.duration = 100
        #expect(NuvioPlayerPadCommand(.pageUp, sample: sample) == nil)
        sample.ready = false
        #expect(NuvioPlayerPadCommand(.navigation, sample: sample) == nil)
    }
}

extension NuvioThemeTests {
    @Test func liftedPostersPreserveTheAnchorAndFitTheActionList() {
        let full = NuvioOptionGeometry(viewport: CGSize(width: 1280, height: 900),
                                       source: CGSize(width: 135, height: 200), scale: 1, actions: 2)
        #expect(abs(full.size.height - 396) < 0.001)
        #expect(abs(full.size.width / full.size.height - 0.675) < 0.001)
        #expect(full.menuWidth == 280)
        let compact = NuvioOptionGeometry(viewport: CGSize(width: 320, height: 520),
                                          source: CGSize(width: 355, height: 200), scale: 1, actions: 5)
        #expect(compact.menuWidth == 272)
        #expect(compact.size.height + 5 * 53 + 118 <= 520)
        #expect(compact.size.width <= 256)
    }

    @MainActor @Test func optionShortcutDoesNotClaimNormalFunctionKeys() {
        #expect(NuvioOptionAnchor.isKeyboardOptions(code: 109, flags: [.shift, .function]))
        #expect(NuvioOptionAnchor.isKeyboardOptions(code: 110, flags: []))
        #expect(!NuvioOptionAnchor.isKeyboardOptions(code: 109, flags: [.function]))
        #expect(!NuvioOptionAnchor.isKeyboardOptions(code: 109, flags: [.shift, .option]))
        #expect(!NuvioOptionAnchor.isKeyboardOptions(code: 109, flags: [.shift, .command]))
        #expect(!NuvioOptionAnchor.isKeyboardOptions(code: 40, flags: .command))
        #expect(NuvioPosterOptions.Action.library(true, perform: {}).destructive)
        #expect(!NuvioPosterOptions.Action.library(false, perform: {}).destructive)
        #expect(!NuvioPosterOptions.Action.watched(true, perform: {}).destructive)
    }
}

extension NuvioThemeTests {
    @Test func detailDefaultsAndPerProfileEpisodeRatings() throws {
        var settings = MetaScreenSettings.nuvioDefaults
        #expect(settings.backgroundMode == .dominantColor)
        #expect(HomePreferences.nuvioDefaults.homeBackgroundMode == .normal)
        #expect(settings.episodeStyle == .horizontal)
        #expect(!settings.blurUnwatched && !settings.posterTransition)
        #expect(settings.episodeRatings == .show)
        #expect(settings.episodeRatings.shows(watched: false))
        #expect(settings.orderedKeys == [.actions, .overview, .episodes, .production, .cast, .comments, .trailers,
                                         .details, .collection, .moreLikeThis])
        settings.episodeRatings = .hideUnwatched
        #expect(settings.episodeRatingsVisible)
        #expect(!settings.episodeRatings.shows(watched: false))
        #expect(settings.episodeRatings.shows(watched: true))
        let encoded = try JSONEncoder().encode(settings)
        var decoded = try JSONDecoder().decode(MetaScreenSettings.self, from: encoded)
        #expect(decoded == settings)
        decoded.episodeRatingsVisible = false
        #expect(decoded.episodeRatings == .hide)
        #expect(!decoded.episodeRatings.shows(watched: true))
        let older = try JSONDecoder().decode(MetaScreenSettings.self, from:
            Data(#"{"episodeStyle":"list","episodeRatingsVisible":false,"blurUnwatched":true,"backgroundMode":"cinematic"}"#.utf8))
        #expect(older.episodeStyle == .list && older.episodeRatings == .hide)
        #expect(older.blurUnwatched && older.backgroundMode == .cinematic)
    }

    @Test func groupedDetailsTabsPreserveListEpisodesAndCapEachGroup() throws {
        var value = MetaScreenSettings.nuvioDefaults
        value.usesTabs = true
        value.assign(.actions, to: 1)
        value.assign(.episodes, to: 1)
        value.assign(.cast, to: 1)
        value.assign(.details, to: 1)
        value.assign(.trailers, to: 1)
        value.assign(.comments, to: 0)
        #expect(value.sections.first(where: { $0.key == .actions })?.tabGroup == nil)
        #expect(value.sections.first(where: { $0.key == .trailers })?.tabGroup == nil)
        #expect(value.sections.first(where: { $0.key == .comments })?.tabGroup == nil)
        let all: [MetaSectionKey] = [.episodes, .production, .cast, .trailers, .details]
        #expect(value.desktopGroups(available: all).map(\.sections) == [[.episodes, .cast, .details], [.production], [.trailers]])
        #expect(value.desktopGroups(available: [.details, .production]).map(\.sections) == [[.details], [.production]])
        value.episodeStyle = .list
        #expect(value.desktopGroups(available: all).map(\.sections) == [[.episodes], [.production], [.cast, .details], [.trailers]])
        value.episodeStyle = .horizontal
        #expect(value.desktopGroups(available: all).first?.sections == [.episodes, .cast, .details])
        value.assign(.episodes, to: nil)
        value.assign(.trailers, to: 1)
        let result = try JSONDecoder().decode(MetaScreenSettings.self, from: JSONEncoder().encode(value))
        #expect(result.desktopGroups(available: all).map(\.sections) == [[.episodes], [.production], [.cast, .trailers, .details]])
    }

    @Test func nativeDetailShelfSizesFollowThePinnedDesktopSource() {
        let full = NuvioDetailRailMetrics(kind: .cast, available: 1200, scale: 1, poster: .init())
        #expect(full.width == 112 && full.thumbnail.width == 100 && full.radius == 50 && full.spacing == 20)
        let medium = NuvioDetailRailMetrics(kind: .cast, available: 925, scale: 1, poster: .init())
        #expect(medium.width == 102 && medium.thumbnail.width == 90 && medium.spacing == 18)
        let trailer = NuvioDetailRailMetrics(kind: .trailers, available: 1120, scale: 1, poster: .init())
        #expect(trailer.width == 260 && trailer.spacing == 14)
        #expect(NuvioDetailRailMetrics.initials("  Renée   Elise Goldsberry ") == "RG")
        #expect(NuvioDetailRailMetrics.initials("Zendaya") == "ZE")
        #expect(NuvioDetailRailMetrics.initials("") == "")
        let sizes: [(CGFloat, CGFloat, CGFloat)] = [(600, 296, 184), (760, 340, 212), (1000, 384, 236), (1300, 420, 256)]
        for (viewport, width, height) in sizes {
            let card = EpisodeCardMetrics.desktop(width: viewport, scale: 1, radius: 9)
            #expect(card.width == width && card.height == height && card.radius == 9)
            #expect(card.overviewLines == (viewport < 1000 ? 2 : 3))
        }
    }

    @Test func episodeRatingAndRuntimeSurviveMetadataAndLegacyStorage() throws {
        let json = Data(#"[{"id":"show:2:3","rating":" 8.5 ","runtime":"1h 07m"},{"id":"show:2:4","rating":9.1,"runtime":43},{"id":"show:2:5","rating":"NaN","runtime":"9223372036854775807h"},{"id":"show:2:6","rating":0,"runtime":-3},{"id":"show:2:7","runtime":"1:25"},{"id":"old"}]"#.utf8)
        let rows = try JSONDecoder().decode([Video].self, from: json)
        #expect(rows[0].season == 2 && rows[0].episode == 3)
        #expect(rows[0].rating == 8.5 && rows[0].runtime == 67)
        #expect(rows[1].rating == 9.1 && rows[1].runtime == 43)
        #expect(rows[2].rating == nil && rows[2].runtime == nil)
        #expect(rows[3].rating == nil && rows[3].runtime == nil)
        #expect(rows[4].rating == nil && rows[4].runtime == 85)
        #expect(rows[5].rating == nil && rows[5].runtime == nil)
        let persisted = try JSONEncoder().encode(rows)
        let decoded = try JSONDecoder().decode([Video].self, from: persisted)
        #expect(decoded == rows)
    }

    @Test func desktopIconAndCategoryLabelsFollowAvailableLocales() {
        let he = NuvioLanguage.load("he")
        let ru = NuvioLanguage.load("ru")
        #expect(he["Original"] == "מקורי")
        #expect(he["Look"] == "מראה")
        #expect(ru["Original"] == "Оригинал")
        #expect(ru["Episode Ratings"] == "Рейтинги эпизодов")
    }
}

extension NuvioThemeTests {
    @Test func controllerHintBarUsesTheActiveModalAndFocusZone() {
        let home = NuvioControllerHint.hints(for: .home, context: [])
        #expect(home.map(\.id) == [.y, .bumpers, .menu])
        let focused = NuvioControllerHint.hints(for: .search, context: .options)
        #expect(focused.map(\.title) == ["Options", "Focus Search", "Tabs", "Navigation", "Back"])
        let dialog = NuvioControllerHint.hints(for: .settings, context: [.options, .modal, .navigation])
        #expect(dialog == [.init(.back, "Close")])
        let side = NuvioControllerHint.hints(for: .library, context: [.navigation, .options])
        #expect(side == [.init(.bumpers, "Tabs"), .init(.back, "Content")])
        let detail = NuvioControllerHint.hints(for: .home, context: [.detail, .options])
        #expect(detail == [.init(.x, "Options"), .init(.back, "Back")])
        #expect(NuvioControllerHint.hints(for: .settings, context: .settingsPage).last?.title == "Back")
        #expect(NuvioControllerHint.hints(for: .home, context: .pin).map(\.title) == ["Delete", "Cancel"])
    }

    @MainActor @Test func keyboardAndGamepadHaveSeparateDisplayModes() {
        let mode = NuvioInputState()
        mode.setKeyboard(true)
        #expect(mode.keyboard && !mode.controller)
        mode.beginControllerInput()
        #expect(mode.keyboard && mode.controller)
        mode.endControllerInput()
        #expect(mode.keyboard && !mode.controller)
        mode.beginControllerInput()
        mode.endControllerInput(clearFocus: true)
        #expect(!mode.keyboard && !mode.controller)
    }

    @MainActor @Test func controllerKeypadSkipsEmptyKeysAndMirrorsHorizontalMovement() {
        #expect(NuvioPINKeypad.next(4, direction: .up) == 1)
        #expect(NuvioPINKeypad.next(6, direction: .down) == 10)
        #expect(NuvioPINKeypad.next(10, direction: .left) == 10)
        #expect(NuvioPINKeypad.next(10, direction: .right) == 11)
        #expect(NuvioPINKeypad.next(4, direction: .right, rtl: true) == 3)
        #expect(NuvioPINKeypad.next(7, direction: .right) == 8)
        #expect(NuvioPINKeypad.next(8, direction: .right) == 8)
    }

    @Test func stickScrollUsesDesktopThresholdsAndTheStrongestActivePad() {
        #expect(NuvioStickVector(x: 0.279, y: -0.279) == .zero)
        #expect(NuvioStickVector(x: 0.5, y: 0.1).distance == CGPoint(x: 12, y: 0))
        #expect(NuvioStickVector(x: 0.8, y: -0.5).distance == CGPoint(x: 0, y: 16))
        #expect(NuvioStickVector(x: .nan, y: .infinity) == .zero)
        let strongest = NuvioStickVector.strongest([.init(x: 0.4, y: 0.8), .init(x: -0.75, y: 0.3)])
        #expect(strongest == NuvioStickVector(x: -0.75, y: 0.8))
    }

    @MainActor @Test func heldRightStickMustReturnToCenterAfterSwitchingWindows() throws {
        let controller = GCController.withExtendedGamepad()
        let stick = try #require(controller.extendedGamepad?.rightThumbstick)
        var allowed = true
        let binding = PadBinding(controller, canSend: { allowed }) { _, _ in }
        defer { binding.disconnect() }
        stick.setValueForXAxis(0.8, yAxis: 0)
        binding.changed()
        #expect(binding.scrollVector.x > 0.7)
        allowed = false
        binding.reset()
        allowed = true
        binding.changed()
        #expect(binding.scrollVector == .zero)
        stick.setValueForXAxis(0, yAxis: 0)
        binding.changed()
        stick.setValueForXAxis(0, yAxis: -0.75)
        binding.changed()
        #expect(binding.scrollVector.y < -0.7)
    }
}

extension NuvioThemeTests {
    @Test func shuffleHonoursReleaseGatesDeduplicationAndWatchedState() {
        let catalog = [
            Video(id: "special", season: 0, episode: 1),
            Video(id: "one", season: 1, episode: 1),
            Video(id: "copy", season: 1, episode: 1),
            Video(id: "two", season: 1, episode: 2),
            Video(id: "one", season: 1, episode: 3),
            Video(id: "four", season: 1, episode: 4, available: false),
            Video(id: "five", season: 1, episode: 5, released: "2999-01-01"),
            Video(id: " ", season: 1, episode: 6),
            Video(id: "seven", season: 1, episode: 7),
            Video(id: "premiere", season: 2, episode: 1, released: "2999-01-01"),
            Video(id: "missing-date", season: 2, episode: 2)
        ]
        let watched = WatchedItem(id: "series:show:1:1", itemID: "show", type: "series",
                                  name: "Show", season: 1, episode: 1)
        let progress = WatchHistoryEntry(id: "show:1:2", itemID: "show", mediaType: "series", title: "Show",
                                         positionSeconds: 1_440, durationSeconds: 1_500, season: 1, episode: 2)
        let pool = NuvioShufflePool(id: "show", videos: catalog, entries: [progress], marks: [watched])
        #expect(pool.all.map(\.id) == ["one", "two", "seven"])
        #expect(pool.unwatched.map(\.id) == ["seven"])
        #expect(pool.watched == Set(["one", "two"]))
        #expect(pool.resume == nil)
        // A short clip is a possible provider error page. The same effective
        // completion rule as normal playback must keep it out of watched.
        let clip = WatchHistoryEntry(id: "show:1:2", itemID: "show", mediaType: "series", title: "Show",
                                     positionSeconds: 100, durationSeconds: 100, season: 1, episode: 2)
        let retry = NuvioShufflePool(id: "show", videos: catalog, entries: [clip], marks: [watched])
        #expect(retry.unwatched.map(\.id) == ["two", "seven"])
        #expect(retry.watched == Set(["one"]))
        #expect(retry.resume?.video?.id == "two")
    }

    @Test func shuffleCyclesWithoutRepeatsAndHonoursSpeculativeReads() throws {
        let videos = (1...5).map { (number: Int) in Video(id: "show:1:\(number)", season: 1, episode: number) }
        var picker = NuvioShuffleSequence()
        let picks = (0..<videos.count).compactMap { _ in picker.next(videos)?.id }
        #expect(Set(picks) == Set(videos.map(\.id)))
        #expect(picker.next(videos)?.id != picks.last)
        var playback = NuvioShuffleSequence()
        let current = DetailEpisodeKey(1, 1)
        let first = playback.order(videos, current: current, consume: false)
        #expect(first.count == 4 && !first.contains(videos[0]))
        #expect(playback.order(videos, current: current, consume: false) == first)
        let chosen = try #require(first.first)
        let following = playback.order(videos, current: DetailEpisodeKey(chosen.season, chosen.episode), consume: false)
        #expect(!following.contains(chosen) && !following.contains(videos[0]))
        #expect(following == Array(first.dropFirst()))
        #expect(playback.order([chosen], current: DetailEpisodeKey(chosen.season, chosen.episode), consume: false).isEmpty)
    }

    @Test func shufflePersistsPerTitleAndPausesWithoutForgetting() throws {
        var value = MetaScreenSettings.nuvioDefaults
        #expect(!value.shuffleAvailable)
        value.shuffleAvailable = true
        value.shuffleShows["show"] = NuvioShowShuffle(enabled: true, includeWatched: true)
        #expect(value.shuffle(for: "show", type: .series).enabled)
        #expect(!value.shuffle(for: "show", type: .movie).enabled)
        #expect(!value.shuffle(for: "another", type: .series).enabled)
        value.shuffleAvailable = false
        #expect(!value.shuffle(for: "show", type: .series).enabled)
        var resumed = try JSONDecoder().decode(MetaScreenSettings.self, from: JSONEncoder().encode(value))
        resumed.shuffleAvailable = true
        #expect(resumed.shuffle(for: "show", type: .tv) == NuvioShowShuffle(enabled: true, includeWatched: true))
    }

    @Test func shufflePreservesLatestResumeAndChangesOnlyUnstartedRows() throws {
        let owner = ContinueWatchingMetadata.Owner(profile: UUID(), account: nil)
        var value = MetaScreenSettings.nuvioDefaults
        value.shuffleAvailable = true
        value.shuffleShows["show"] = NuvioShowShuffle(enabled: true)
        value.shuffleShows["second"] = NuvioShowShuffle(enabled: true)
        var first = WatchHistoryEntry(id: "show:1:1", itemID: "show", mediaType: "series", title: "Show",
                                      positionSeconds: 10, durationSeconds: 100, season: 1, episode: 1)
        first.updatedAt = .distantPast
        let latest = WatchHistoryEntry(id: "show:1:2", itemID: "show", mediaType: "series", title: "Show",
                                       positionSeconds: 20, durationSeconds: 100, season: 1, episode: 2)
        let future = WatchHistoryEntry(id: "second:1:3", itemID: "second", mediaType: "series", title: "Second",
                                       season: 1, episode: 3)
        let chosen = Video(id: "provider-specific-id", season: 2, episode: 4, runtime: 43)
        let rows = [first, latest, future]
        let request = try #require(NuvioHomeShuffle.Request(owner: owner, settings: value, rows: rows))
        let shuffled = NuvioHomeShuffle(request: request, episodes: ["second": chosen])
        let result = shuffled.apply(to: rows)
        #expect(result.count == 2)
        #expect(result.first == latest)
        #expect(result.last?.id == "second:2:4")
        #expect(result.last?.sourceVideoID == chosen.id && result.last?.durationSeconds == 2580)
        let cached = NuvioShufflePool(id: "show", videos: [], entries: rows, marks: [])
        #expect(cached.resume?.resumeEntry == latest)
    }
}

extension NuvioThemeTests {
    @Test func depthPadMatchesDesktopAxesAndOnlyRoundsOnCommit() {
        let original = CardDepthStyle(enabled: true, surfaces: [.episodes])
        let bounds = CGSize(width: 280, height: 180)
        var draft = NuvioDepthPad(original)
        draft.move(CGPoint(x: -1, y: 190), in: bounds)
        #expect(draft.point(in: bounds) == CGPoint(x: 0, y: 180))
        draft.move(CGPoint(x: 310, y: -3), in: bounds)
        #expect(draft.edge == 70)
        #expect(draft.sheen == 25)
        draft.move(CGPoint(x: 137, y: 90), in: bounds)
        draft.coverage = 37.75
        let live = draft.applying(to: original, rounded: false)
        #expect(live.edge == 34.25)
        #expect(live.sheen == 12.5)
        draft.move(.zero, in: .zero)
        let committed = draft.applying(to: original, rounded: true)
        #expect(committed.edge == 34 && committed.sheen == 13 && committed.coverage == 38)
        #expect(committed.enabled && committed.surfaces == [.episodes])
    }

    @Test func calendarArtworkHonorsSharedSpoilerControlsAndLegacyProfiles() {
        let item = MediaItem(id: "series", type: .series, name: "Series", poster: "poster", background: "banner")
        let episode = Video(id: "series:2:3", thumbnail: "still")
        var home = HomePreferences()
        home.blurNextUp = true
        func art(_ value: HomePreferences, watched: Bool = false, desktop: Bool = true) -> NuvioCalendarArt {
            NuvioCalendarArt(item: item, video: episode, home: value, watched: watched, desktop: desktop)
        }
        #expect(art(home).source == "still")
        #expect(art(home).blur)
        #expect(!art(home, watched: true).blur)
        home.useEpisodeThumbnails = false
        #expect(art(home).source == "banner")
        #expect(!art(home).blur)
        #expect(art(home, desktop: false).source == "still")
        #expect(!art(home, desktop: false).blur)
        let missing = NuvioCalendarArt(item: item, video: Video(id: "series:2:2"), home: HomePreferences(),
                                       watched: false, desktop: true)
        #expect(missing.source == "banner" && !missing.blur)
    }
}

extension NuvioThemeTests {
    @Test func expandedHoverCardIsCenteredOnItsPosterAndClampedToWindow() {
        let screen = NuvioHoverGeometry(viewport: CGSize(width: 1024, height: 680), scale: 1)
        #expect(screen.width == 420)
        let middle = CGRect(x: 350, y: 156, width: 126, height: 186)
        #expect(screen.origin(anchor: middle, height: 415) == CGPoint(x: 203, y: 132))
        #expect(screen.origin(anchor: .zero, height: 420) == CGPoint(x: 16, y: 16))
        let corner = CGRect(x: 946, y: 627, width: 126, height: 186)
        #expect(screen.origin(anchor: corner, height: 415) == CGPoint(x: 588, y: 249))
        let narrow = NuvioHoverGeometry(viewport: CGSize(width: 380, height: 620), scale: 1)
        #expect(narrow.width == 348)
        #expect(narrow.origin(anchor: middle, height: 660) == CGPoint(x: 16, y: 16))
        let title = MediaItem(id: "item", type: .movie, name: "Title", rating: 8.5, releaseInfo: "2022-10-01")
        #expect(NuvioHoverGeometry.metadata(title) == "Movie • 2022 • IMDb 8.5")
    }

    @MainActor @Test func desktopHoverMaintainsIndependentDwellAndTrailerDebounce() async {
        let id = UUID()
        let title = MediaItem(id: "movie", type: .movie, name: "Fixture")
        var waits: [Double] = []
        var opened = 0
        var resolved = 0
        let session = PosterHoverSession(wait: { waits.append($0) }, resolve: { _ in
            resolved += 1
            return "test"
        })
        let prefs = PosterHoverPreferences(delaySeconds: 2.5, trailers: true)
        session.begin(id, item: title, preferences: prefs, reduceMotion: false, desktop: true) { opened += 1 }
        for _ in 0..<1_000 where session.presentation?.videoID == nil { await Task.yield() }
        #expect(waits.sorted() == [1, 2.5])
        #expect(opened == 1 && resolved == 1)
        #expect(session.presentation?.videoID == "test")
        session.leave(id)
        waits.removeAll()
        session.begin(id, item: title, preferences: prefs, reduceMotion: true, desktop: true) { opened += 1 }
        for _ in 0..<1_000 where session.presentation == nil { await Task.yield() }
        #expect(waits == [2.5])
        #expect(opened == 2 && resolved == 1)
        #expect(!session.reservesTrailer)
        session.leave(id)
    }
}

extension NuvioThemeTests {
    @Test func shuffledAdvanceKeepsPrefetchedTailAfterPlaybackUpdatesEligibility() throws {
        let catalog = (1...8).map { (number: Int) in Video(id: "show:3:\(number)", season: 3, episode: number) }
        var session = NuvioShuffleSequence()
        let initial = session.order(catalog, current: DetailEpisodeKey(3, 1), consume: false)
        try #require(initial.count == 7)
        let played = try #require(initial.first)
        let position = try #require(DetailEpisodeKey(played.season, played.episode))
        let unavailable = initial[2]
        let nowEligible = catalog.filter { $0 != played && $0 != unavailable }
        let following = session.order(nowEligible, current: position, consume: false)
        #expect(following == initial.dropFirst().filter { $0 != unavailable })
        #expect(following.first == initial[1])
        #expect(session.order(nowEligible, current: position, consume: false) == following)
        let second = try #require(following.first)
        let after = session.order(nowEligible, current: DetailEpisodeKey(second.season, second.episode), consume: false)
        #expect(after == Array(following.dropFirst()))
    }
}

extension NuvioThemeTests {
    @Test func desktopDetailSettingsHideHeroRowsAndPreserveIndependentShuffleAndProviders() {
        var value = MetaScreenSettings.nuvioDefaults
        #expect(value.desktopSections.map(\.key) == [
            .episodes, .production, .cast, .comments, .trailers, .details, .collection, .moreLikeThis
        ])
        let pinned = value.moveDesktop(.overview, to: .cast)
        let target = value.moveDesktop(.cast, to: .actions)
        #expect(!pinned && !target)
        value.assign(.cast, to: 3)
        value.setEnabled(false, for: .details)
        let moved = value.moveDesktop(.cast, to: .details)
        #expect(moved)
        #expect(value.desktopSections[5].key == .cast && value.desktopSections[5].tabGroup == 3)
        #expect(value.desktopSections[4].key == .details && !value.desktopSections[4].enabled)
        value.shuffleAvailable = true
        value.shuffleShows["show"] = .init(enabled: true, includeWatched: true)
        value.externalRatingsEnabled = true
        value.externalRatingSources = []
        value.resetDesktopLayout()
        #expect(value.desktopSections == MetaScreenSettings.nuvioDefaults.desktopSections)
        #expect(value.externalRatingsEnabled == true && value.externalRatingSources == [])
        #expect(value.shuffle(for: "show", type: .series) == NuvioShowShuffle(enabled: true, includeWatched: true))
        #expect(!value.posterTransition)
        #expect(!SettingsSearchIndex.desktopEntries.contains { $0.title == "Poster transition" })
        #expect(SettingsSearchIndex.desktopEntries.contains { $0.title == "Tab Layout" && $0.route == .meta })
    }

    @Test func detailDragCrossesActualRowCentersAndHonoursReducedMotion() {
        let rows: [MetaSectionKey] = [.episodes, .production, .cast, .comments]
        let heights: [MetaSectionKey: CGFloat] = [.episodes: 180, .production: 100, .cast: 110, .comments: 140]
        let before = NuvioSectionDrag(key: .production, translation: 54)
        #expect(before.destination(in: rows, heights: heights) == .production)
        let end = NuvioSectionDrag(key: .production, translation: 182)
        #expect(end.destination(in: rows, heights: heights) == .comments)
        #expect(end.offset(for: .cast, in: rows, heights: heights, reduced: false) == -100)
        #expect(end.offset(for: .comments, in: rows, heights: heights, reduced: true) == 0)
        let start = NuvioSectionDrag(key: .cast, translation: -192)
        #expect(start.destination(in: rows, heights: heights) == .episodes)
        #expect(start.offset(for: .episodes, in: rows, heights: heights, reduced: false) == 110)
        #expect(start.offset(for: .cast, in: rows, heights: heights, reduced: true) == -192)
    }
}

extension NuvioThemeTests {
    @Test func translatedPresetsWrapAtMeasuredEdgesAndRespectTallLabels() {
        let sizes = [CGSize(width: 90, height: 32), CGSize(width: 102, height: 36),
                     CGSize(width: 100, height: 32), CGSize(width: 120, height: 32)]
        let plan = NuvioPresetFlow.Plan(width: 200, sizes: sizes)
        #expect(plan.boxes.map(\.origin) == [.zero, CGPoint(x: 98, y: 0),
                                           CGPoint(x: 0, y: 44), CGPoint(x: 0, y: 84)])
        #expect(plan.size == CGSize(width: 200, height: 116))
        let narrow = NuvioPresetFlow.Plan(width: 70, sizes: sizes)
        #expect(narrow.boxes.allSatisfy { $0.minX == 0 && $0.maxX == 70 })
        #expect(NuvioPresetFlow.Plan(width: nil, sizes: sizes).size == CGSize(width: 436, height: 36))
    }
}
