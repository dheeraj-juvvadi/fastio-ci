// Desktop SettingsScreen.kt, SettingsRootPage.kt and SettingsComponents.kt.
// SwiftUI adaptation by Fastio, 2026-12-21. See Notices/NuvioDesktop.
import AppKit
import SwiftUI

struct NuvioSettingsScreen: View {
    @State private var page: NuvioSettingsPage
    @State private var query: String
    @State private var target: String?
    @State private var switchingProfile = false
    @State private var searchSelection = 0
    @State private var searchRows: [SettingsSearchEntry] = []
    @FocusState private var searching: Bool
    @FocusState private var sidebarFocus: NuvioSettingsCategory?
    @Environment(\.selectAppTab) private var selectTab
    @Environment(\.screenIsActive) private var active
    @Environment(\.mountsBrowseContent) private var mounted
    @Environment(\.artworkIsVisible) private var selected
    @Environment(\.railWidth) private var railWidth
    @Environment(\.nuvioNavigationScroll) private var scroll

    init(route: SettingsRoute? = nil, chapter: SettingsChapter? = nil, search: String? = nil,
         initialPage: NuvioSettingsPage? = nil) {
        _page = State(initialValue: initialPage ?? NuvioSettingsPage(route: route, chapter: chapter))
        _query = State(initialValue: search ?? "")
    }

    var body: some View {
        GeometryReader { geometry in
            if mounted || selected != false {
                let scale = NuvioDesktop.scale(width: geometry.size.width + railWidth, height: geometry.size.height)
                if page == .collections {
                    NuvioCollectionsPage(scale: scale, onBack: back)
                } else {
                    let width = geometry.size.width / scale
                    let height = geometry.size.height / scale
                    let narrow = width < 768
                    let sidebarWidth: CGFloat = narrow ? 0 : 280
                    let contentWidth = max(0, width - sidebarWidth - (narrow ? 32 : 80))
                    HStack(spacing: 0) {
                        if !narrow { sidebar }
                        workspace(width: contentWidth, narrow: narrow)
                    }
                    .frame(width: width, height: height, alignment: .topLeading)
                    .scaleEffect(scale, anchor: .topLeading)
                    .environment(\.settingsContentWidth, contentWidth)
                    .environment(\.settingsInlinePage, true)
                    .environment(\.settingsEmbeddedPage, true)
                    .environment(\.settingsCanNavigateBack, false)
                    .environment(\.settingsRowTarget, target)
                    .environment(\.settingsLedger, nil)
                }
            }
        }
        .background(Theme.canvas)
        .foregroundStyle(Theme.ink).font(NuvioDesktop.font(15))
        .preferredColorScheme(.dark).tint(Theme.accent).artContext(false)
        .background {
            if active {
                HStack {
                    Button("Search settings", action: focusSearch).keyboardShortcut("k", modifiers: .command)
                    Button("Search settings", action: focusSearch).keyboardShortcut("k", modifiers: .control)
                    Button("Find settings", action: focusSearch).keyboardShortcut("f", modifiers: .command)
                    Button("Back", action: back).keyboardShortcut("[", modifiers: .command).disabled(page.parent == nil)
                }
                .frame(width: 0, height: 0).clipped().accessibilityHidden(true)
            }
        }
        .sheet(isPresented: $switchingProfile) {
            ProfileSwitcherSheet(onManage: { open(.route(.profiles)) }, onOpenAccount: { open(.account) })
        }
        .onReceive(AppNavigator.shared.$requestedSettings) { destination in
            guard let destination else { return }
            AppNavigator.shared.requestedSettings = nil
            open(NuvioSettingsPage(route: destination))
        }
        .onExitCommand(perform: back)
        .nuvioControllerContext(active ? (searching ? .editing : (page.parent == nil ? [] : .settingsPage)) : [])
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(NuvioText.string("Settings"))
                .font(NuvioDesktop.font(38, .bold)).tracking(-1.296)
                .frame(maxWidth: .infinity, minHeight: 45, alignment: .leading)
                .padding(.horizontal, 24).padding(.bottom, 20)
                .accessibilityAddTraits(.isHeader)
            Rectangle().fill(Color(hex: "49454F")).frame(height: 1).padding(.bottom, 10)
            ForEach(NuvioSettingsCategory.allCases) { category in
                categoryButton(category)
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 112).frame(width: 280)
        .background(Theme.surface)
    }

    private func categoryButton(_ category: NuvioSettingsCategory) -> some View {
        let chosen = page.category == category
        let shape = RoundedRectangle(cornerRadius: 10)
        return Button { open(.root(category)) } label: {
            HStack(spacing: 12) {
                ServiceNavigationGlyph(name: category.icon, size: 24)
                    .foregroundStyle(chosen ? Theme.accent : Theme.ink3)
                    .frame(width: 32, height: 32)
                    .background(Theme.accent.opacity(chosen ? 0.15 : 0), in: RoundedRectangle(cornerRadius: 8))
                Text(NuvioText.string(category.rawValue))
                    .font(NuvioDesktop.font(15, chosen ? .semibold : .regular))
                    .foregroundStyle(chosen ? Theme.ink : Theme.ink3)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .background(Theme.accent.opacity(chosen ? 0.08 : 0), in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain).focused($sidebarFocus, equals: category).focusEffectDisabled()
        .fFocusRing(shape, isFocused: sidebarFocus == category)
        .padding(.horizontal, 12).padding(.vertical, 2)
        .accessibilityLabel(NuvioText.string(category.rawValue))
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .onKeyPress(.rightArrow) {
            if page.parent == nil { searching = true; return .handled }
            return .ignored
        }
    }

    private func workspace(width: CGFloat, narrow: Bool) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header(narrow: narrow)
                    if case let .root(category) = page {
                        searchField
                        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            root(category)
                            footer
                        } else {
                            results
                        }
                    } else {
                        detail(width: width)
                    }
                }
                .frame(width: width, alignment: .leading)
                .padding(.horizontal, narrow ? 16 : 40)
                .padding(.top, narrow ? 90 : 112).padding(.bottom, 40)
                .id("settings-top")
                .nuvioStickScrollTarget()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y > 70 } action: { _, moved in
                scroll?.update(.settings, moved: moved)
            }
            .task(id: NavigationTarget(page: page, target: target)) {
                await Task.yield()
                guard !Task.isCancelled else { return }
                proxy.scrollTo("settings-top", anchor: .top)
                if let target { proxy.scrollTo(target, anchor: .center) }
            }
            .onChange(of: searchSelection) { _, index in
                if !query.isEmpty { proxy.scrollTo("settings-result-\(index)") }
            }
        }
    }

    private struct NavigationTarget: Hashable {
        let page: NuvioSettingsPage
        let target: String?
    }

    private func header(narrow: Bool) -> some View {
        HStack(spacing: 12) {
            if page.parent != nil {
                Button(action: back) {
                    Image(systemName: "arrow.backward").font(.system(size: 18))
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel(NuvioText.string("Back"))
            }
            Text(NuvioText.string(query.isEmpty ? page.title : "Settings"))
                .font(NuvioDesktop.font(26, .semibold)).tracking(-0.864)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if narrow {
                Menu("Settings") {
                    ForEach(NuvioSettingsCategory.allCases) { category in
                        Button(NuvioText.string(category.rawValue)) { open(.root(category)) }
                    }
                }.fixedSize()
            }
        }
        .frame(minHeight: 32)
    }

    private var searchField: some View {
        HStack(spacing: 12) {
            NuvioTabGlyph(tab: .search).fill(Theme.ink3, style: FillStyle(eoFill: true))
                .frame(width: 24, height: 24)
            TextField("", text: $query)
                .overlay(alignment: .leading) {
                    if query.isEmpty {
                        Text(NuvioText.string("Search settings..."))
                            .foregroundStyle(Theme.ink3).lineLimit(1)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .textFieldStyle(.plain).focused($searching).accessibilityLabel(NuvioText.string("Search settings"))
                .onSubmit { activateSearchResult() }
                .onChange(of: query, initial: true) { _, value in refreshSearch(value) }
                .onChange(of: NuvioText.string("Settings")) { _, _ in refreshSearch(query) }
                .onKeyPress(.downArrow) { moveSearch(1) }
                .onKeyPress(.upArrow) { moveSearch(-1) }
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark").frame(width: 28, height: 28) }
                    .buttonStyle(.plain).foregroundStyle(Theme.ink3).accessibilityLabel(NuvioText.string("Clear search"))
            }
        }
        .padding(.horizontal, 14).frame(minHeight: 56)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(searching ? Theme.focusRing : Theme.border, lineWidth: searching ? 2 : 1)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder private var results: some View {
        if searchRows.isEmpty {
            SettingsGroup { SettingsInfoRow(text: "No settings found", symbol: "magnifyingglass") }
        } else {
            SettingsSection(title: "Results") {
                LazyVStack(spacing: 0) {
                    ForEach(searchRows.indices, id: \.self) { index in
                        let item = searchRows[index]
                        SettingsNavigationRow(title: item.title, subtitle: item.context, systemImage: item.systemImage) {
                            open(entry: item)
                        }
                        .padding(.horizontal, 20).padding(.vertical, 14)
                        .background(Theme.accent.opacity(index == searchSelection ? 0.08 : 0))
                        .id("settings-result-\(index)")
                    }
                }
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 24))
                .clipShape(RoundedRectangle(cornerRadius: 24))
            }
        }
    }

    private func refreshSearch(_ value: String) {
        if searchSelection != 0 { searchSelection = 0 }
        let next = SettingsSearchIndex.results(for: value, desktop: true)
        if searchRows != next { searchRows = next }
    }

    private func moveSearch(_ delta: Int) -> KeyPress.Result {
        guard !query.isEmpty else { return .ignored }
        let count = searchRows.count
        guard count > 0 else { return .ignored }
        let next = min(count - 1, max(0, searchSelection + delta))
        if next != searchSelection { searchSelection = next }
        return .handled
    }

    private func activateSearchResult() {
        if searchRows.indices.contains(searchSelection) { open(entry: searchRows[searchSelection]) }
    }

    private func focusSearch() {
        if page.parent != nil { open(.root(page.category)) }
        searching = true
    }

    private func open(entry: SettingsSearchEntry) {
        if entry.id == "switch-profile" { switchingProfile = true; return }
        if entry.id == "live-tv", let selectTab { selectTab(.liveTV); return }
        open(NuvioSettingsPage(search: entry), target: ServiceSettingsSearch.target(for: entry))
    }

    private func open(_ destination: NuvioSettingsPage, target: String? = nil) {
        if searching { searching = false }
        if !query.isEmpty { query = "" }
        if self.target != target { self.target = target }
        if page != destination { page = destination }
    }

    private func back() {
        if !query.isEmpty { query = "" }
        else if searching { searching = false }
        else if let parent = page.parent { open(parent) }
        else if NuvioInputState.shared.controller { sidebarFocus = page.category }
    }

    @ViewBuilder private func root(_ category: NuvioSettingsCategory) -> some View {
        SettingsGroup {
            switch category {
            case .you:
                link(.account, "Account and sync status", "person.fill")
                SettingsNavigationRow(title: "Switch Profile", subtitle: "Change to a different profile.",
                                      systemImage: "person.2.fill") { switchingProfile = true }
                if let selectTab {
                    SettingsNavigationRow(title: "Watch party", subtitle: "Join friends with a party code",
                                          systemImage: "person.3.fill") { selectTab(.party) }
                }
            case .look:
                link(.route(.appearance), "Themes, app icon, and language", "paintpalette.fill")
                link(.layout, "Home, cards, details, streams, and navigation", "square.grid.2x2.fill")
            case .media:
                link(.route(.contentDiscovery), "Manage addons and discovery sources.", "safari.fill")
                link(.route(.playback), "Player, subtitles, and auto-play", "play.fill")
            case .services:
                link(.route(.integrations), "Manage available integrations", "link")
                link(.route(.tracking), "Connect tracking providers and choose which one powers your Library and Continue Watching.", "arrow.triangle.2.circlepath")
            case .system:
                link(.route(.advanced), "Startup and profile behavior.", "wrench.fill")
                link(.route(.about), "App info, updates, and acknowledgements", "info.circle.fill")
            }
        }
        if category == .system {
            SettingsGroup {
                link(.extras, "Library tools, integrations, downloads, and connection history", "square.stack.3d.up.fill")
            }
        }
    }

    private func link(_ destination: NuvioSettingsPage, _ description: String, _ symbol: String? = nil) -> some View {
        SettingsNavigationRow(title: destination.title, subtitle: description, systemImage: symbol) { open(destination) }
    }

    private var footer: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                FastioMark(size: 30).accessibilityHidden(true)
                Text("Fastio").font(NuvioDesktop.font(22, .bold)).foregroundStyle(Theme.ink)
            }
            .padding(.bottom, 10)
            Text(NuvioText.string("Made with ❤️ by Tapframe and friends"))
            Text("Version \(AppVersion.display) (\(AppVersion.build))")
            Text("Based on Nuvio 0.1.45-beta")
        }
        .font(NuvioDesktop.font(12)).tracking(0.4).lineSpacing(2).foregroundStyle(Theme.ink3)
        .multilineTextAlignment(.center)
        .padding(20).frame(maxWidth: .infinity)
    }

    private func detail(width: CGFloat) -> AnyView {
        switch page {
        case .root: return AnyView(EmptyView())
        case .account:
            return AnyView(ServiceAccountPage(openProfiles: { open(.route(.profiles)) },
                                              openSupporters: { open(.contributors, target: "Supporters") }))
        case .catalogs: return AnyView(NuvioHomeSettings(onBack: back, catalogsOnly: true))
        case .collections: return AnyView(EmptyView()) // Full-width workspace above.
        case .tmdb: return AnyView(ServiceTMDBPage())
        case .ratings:
            return AnyView(MetaScreenSettingsScreen(openRatingsKey: {
                open(.trackingTools, target: "MDBList API key (optional)")
            }))
        case .usenet: return AnyView(ServiceUsenetPage(openAccounts: { open(.route(.debrid), target: "TorBox") }))
        case .trackingTools: return AnyView(TrackingSettingsView(onBack: back))
        case .connections:
            return AnyView(IntegrationsSettingsScreen(onBack: back, onOpenDebrid: { open(.route(.debrid)) },
                onOpenTracking: { open(.trackingTools, target: $0) },
                onOpenNextEpisode: { open(.playback(.upNext)) }, scrobbleControls: true))
        case .contributors: return AnyView(ServiceContributorsPage())
        case .updates: return AnyView(SoftwareUpdateSettings())
        case .maintenance: return AnyView(AdvancedSettingsScreen(onBack: back, maintenanceOnly: true))
        case .layout:
            return AnyView(NuvioLayoutSettings(open: { open($0) }))
        case .hover:
            return AnyView(PosterCustomizationScreen(onBack: back, hoverOnly: true))
        case .connection:
            return AnyView(ConnectionLedgerView(profileID: Settings.shared.activeProfileID,
                width: width, openBuffer: { open(.playback(.buffer)) }).frame(minHeight: 520))
        case .extras: return AnyView(extras)
        case .playback(let section):
            return AnyView(Group {
                PlaybackSettingsScreen(onBack: back, subtitlesOnly: section == .subtitles,
                                       onOpenStreams: { open(.route(.streams)) })
                    .environment(\.nuvioPlaybackSection, section)
                if section == .skipSegments {
                    SettingsGroup { link(.route(.skipSources), "IntroDB, AnimeSkip, and local timing sources") }
                }
            })
        case .route(let route): return nativePage(route)
        }
    }

    private func nativePage(_ route: SettingsRoute) -> AnyView {
        switch route {
        case .root: return AnyView(root(.look))
        case .playback:
            return AnyView(SettingsGroup {
                ForEach(NuvioPlaybackSection.allCases.filter { $0 != .buffer }) { section in
                    link(.playback(section), section.detail)
                }
            })
        case .subtitles: return AnyView(PlaybackSettingsScreen(onBack: back, subtitlesOnly: true))
        case .appearance: return AnyView(NuvioAppearanceScreen())
        case .home: return AnyView(NuvioHomeSettings(onBack: back))
        case .continueWatching: return AnyView(NuvioContinueSettings(onBack: back))
        case .posters: return AnyView(PosterCustomizationScreen(onBack: back))
        case .meta: return AnyView(MetaScreenSettingsScreen(onBack: back))
        case .addons: return AnyView(AddonsSettingsScreen(onBack: back))
        case .debrid: return AnyView(DebridSettingsScreen(onBack: back))
        case .plugins: return AnyView(PluginsSettingsScreen(onBack: back))
        case .mediaServers: return AnyView(MediaServersSettingsScreen(onBack: back))
        case .skipSources: return AnyView(SkipSourcesSettingsSection())
        case .integrations:
            return AnyView(ServiceSection(title: "Integrations") {
                SettingsGroup {
                    ServiceBrandRow(mark: .tmdb, title: "TMDB Enrichment",
                                    detail: "Metadata enrichment controls") { open(.tmdb) }
                    ServiceBrandRow(mark: .mdblist, title: "MDBList Ratings",
                                    detail: "External ratings providers") { open(.ratings) }
                    link(.route(.debrid), "Connect accounts for links and library access")
                    link(.usenet, "Manage Usenet downloads in your TorBox cloud library")
                }
            })
        case .tracking:
            return AnyView(ServiceTrackingPage(openTools: { open(.trackingTools, target: $0) }))
        case .streams: return AnyView(NuvioStreamDisplaySettings { open(.playback(.streamSelection)) })
        case .sources, .contentDiscovery:
            return AnyView(Group {
                ContentDiscoverySettingsScreen(onBack: back, onOpenAddons: { open(.route(.addons)) }, searchOnly: true)
                ServiceSection(title: "Sources") {
                    SettingsGroup {
                        link(.route(.addons), "Install, remove, refresh, and sort your content sources.")
                        link(.route(.mediaServers), "Connect Jellyfin, Emby, Plex or Silo to browse and play your own library.")
                        link(.route(.plugins), "Install JavaScript scraper repositories and test providers internally.")
                    }
                }
                ServiceSection(title: "Home") {
                    SettingsGroup {
                        link(.catalogs, "Choose, rename, and reorder the catalogs and collections shown on Home.")
                        link(.collections, "Create custom catalog groupings with folders shown on Home.")
                    }
                }
            })
        case .downloads: return AnyView(DownloadsScreen().frame(minHeight: 540))
        case .profiles: return AnyView(ProfilesScreen(onBack: back, embedded: true))
        case .backup: return AnyView(BackupSettingsScreen(onBack: back))
        case .notifications: return AnyView(NotificationSettingsScreen(onBack: back))
        case .advanced: return AnyView(AdvancedSettingsScreen(onBack: back))
        case .about:
            return AnyView(Group {
                ServiceSection(title: "About") {
                    SettingsGroup {
                        link(.contributors, "Open recognition and project credits", "heart.fill")
                        link(.route(.privacy), "Learn how Fastio and Nuvio handle your data", "hand.raised.fill")
                        link(.route(.licenses), "Data sources, acknowledgements, and platform licenses", "info.circle.fill")
                        SettingsNavigationRow(title: "Check for updates", subtitle: "Installed version and release availability",
                                              systemImage: "icloud.and.arrow.down.fill") { open(.updates) }
                    }
                }
                footer
            })
        case .licenses: return AnyView(LicensesSettingsScreen(onBack: back))
        case .privacy:
            return AnyView(SettingsGroup {
                link(.account, "Sign in, sync or manage your account.", "person.fill")
                link(.route(.tracking), "Services connected to this profile.", "link")
                link(.maintenance, "Local app control, diagnostics and caches.", "wrench.fill")
                link(.route(.contentDiscovery), "Recent searches and addon requests.", "safari.fill")
                if let address = Bundle.main.object(forInfoDictionaryKey: "FastioPrivacyPolicyURL") as? String,
                   let url = URL(string: address), url.scheme == "https", url.host != nil {
                    SettingsNavigationRow(title: "Fastio privacy policy") { NSWorkspace.shared.open(url) }
                }
                SettingsNavigationRow(title: "Nuvio privacy policy") {
                    if let url = URL(string: "https://nuvio.tv/privacy") { NSWorkspace.shared.open(url) }
                }
            })
        }
    }

    private var extras: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let selectTab {
                SettingsSection(title: "Browse") {
                    SettingsGroup {
                        ForEach(NuvioNavigationMetrics.extras) { tab in
                            SettingsNavigationRow(title: tab.title, systemImage: tab.symbol) { selectTab(tab) }
                        }
                    }
                }
            }
            SettingsSection(title: "This Mac") {
                SettingsGroup {
                    link(.connections, "Letterboxd, Moctale, Apple Music, Stremio and scrobbling", "link")
                    link(.maintenance, "App control, diagnostic exports and cache sizes", "wrench.fill")
                    link(.playback(.buffer), "Memory, buffering, and disk cache", "memorychip")
                    link(.connection, "Speed, servers and connection diagnostics", "network")
                    link(.route(.notifications), "Episode release alerts", "bell.fill")
                    link(.route(.backup), "Export or restore the local settings document.", "externaldrive.fill")
                    link(.route(.appearance), "Switch between Fastio and Nuvio.", "paintpalette.fill")
                }
            }
        }
    }
}
