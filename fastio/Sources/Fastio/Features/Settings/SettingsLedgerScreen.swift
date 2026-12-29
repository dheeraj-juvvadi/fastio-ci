import SwiftUI
import AppKit

struct SettingsScreen: View {
    var initialRoute: SettingsRoute? = nil
    var initialChapter: SettingsChapter? = nil
    var initialSearch: String? = nil
    var showChanges = false
    @ObservedObject private var appearance = AppearanceStore.shared

    var body: some View {
        if appearance.settings.interfaceTheme == .nuvio && !showChanges {
            NuvioSettingsScreen(route: initialRoute, chapter: initialChapter, search: initialSearch)
        } else {
            FastioSettingsLedger(initialRoute: initialRoute, initialChapter: initialChapter,
                                 initialSearch: initialSearch, showChanges: showChanges)
        }
    }

    static func needsWorkspace(mounted: Bool, selected: Bool?, area: SettingsArea, chapter: SettingsChapter?,
                               searchOpen: Bool, showingChanges: Bool) -> Bool {
        FastioSettingsLedger.needsWorkspace(mounted: mounted, selected: selected, area: area, chapter: chapter,
                                           searchOpen: searchOpen, showingChanges: showingChanges)
    }
}

private struct FastioSettingsLedger: View {
    @State private var area: SettingsArea
    @State private var chapter: SettingsChapter?
    @State private var rowTarget: String?
    @State private var navigationRevision = 0
    @State private var searchOpen: Bool
    @State private var query: String
    @State private var searchSelection = 0
    @State private var showingChanges: Bool
    @State private var showingProfileSwitcher = false
    @State private var history = SettingsLedgerHistory()
    @State private var undoVisible = false
    @FocusState private var searchFocused: Bool
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var playback = PlaybackStore.shared
    @ObservedObject private var appearance = AppearanceStore.shared
    @ObservedObject private var debrid = DebridStore.shared
    @ObservedObject private var skipSources = SkipSourceStore.shared
    @ObservedObject private var searchHistory = SearchHistoryStore.shared
    @ObservedObject private var tracking = TrackingSyncPreferences.shared
    @ObservedObject private var crashes = CrashReporting.shared
    @ObservedObject private var discord = DiscordPresence.shared
    @ObservedObject private var agent = AgentControl.shared
    @Environment(\.selectAppTab) private var selectAppTab
    @Environment(\.screenIsActive) private var screenIsActive
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    init(initialRoute: SettingsRoute? = nil, initialChapter: SettingsChapter? = nil,
         initialSearch: String? = nil, showChanges: Bool = false) {
        let destination = SettingsArea.destination(for: initialRoute ?? .root)
        _area = State(initialValue: initialChapter?.area ?? destination.0)
        _chapter = State(initialValue: initialChapter ?? destination.1)
        _searchOpen = State(initialValue: initialSearch != nil)
        _query = State(initialValue: initialSearch ?? "")
        _showingChanges = State(initialValue: showChanges)
    }

    private var changed: [SettingsLedgerField] { SettingsLedgerFields.all.filter { $0.isChanged() } }
    private var title: String { showingChanges ? "Changed" : area == .overview ? "Settings" : area.title }
    private var textQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    @Environment(\.mountsBrowseContent) private var mountsBrowseContent
    @Environment(\.artworkIsVisible) private var tabVisible

    /// The integrations editor already retires on tab exit. Its surroundings
    /// can follow it after the transition. A covered window or a file picker
    /// must keep active fields, navigation, and sheets in place.
    static func needsWorkspace(mounted: Bool, selected: Bool?, area: SettingsArea, chapter: SettingsChapter?,
                               searchOpen: Bool, showingChanges: Bool) -> Bool {
        if mounted || searchOpen || showingChanges { return true }
        if area == .overview { return false }
        return chapter != .route(.integrations) || selected != false
    }

    var body: some View {
        Group {
            if Self.needsWorkspace(mounted: mountsBrowseContent, selected: tabVisible, area: area, chapter: chapter,
                                   searchOpen: searchOpen, showingChanges: showingChanges) {
                let edits = changed
                GeometryReader { geometry in
                    let compact = geometry.size.width < 1100
                    let width = geometry.size.width - (compact ? 48 : 68)
                    let gap: CGFloat = compact ? 28 : 56
                    let columns = width >= 780
                    let rowWidth = columns ? min(640, width * (compact ? 0.65 : 0.54)) : width
                    VStack(alignment: .leading, spacing: 0) {
                        header(compact: compact)
                        if !searchOpen && !showingChanges && area != .overview { chapterBar(edits) }
                        workspace(width: width, rowWidth: rowWidth, gap: gap, columns: columns, edits: edits)
                        footer(changedCount: edits.count)
                    }
                    .padding(.leading, compact ? 20 : 28)
                    .padding(.trailing, compact ? 28 : 40)
                    .overlay(alignment: .bottomTrailing) {
                        if undoVisible, let action = history.lastAction {
                            HStack(spacing: 14) {
                                Text(action).lineLimit(1)
                                Button("Undo ⌘Z") { history.undo(); undoVisible = false }
                                    .buttonStyle(.bordered)
                            }
                            .font(.system(size: 13))
                            .padding(.leading, 14).padding(.trailing, 6).frame(height: 40)
                            .background(Color(white: 0.15), in: Capsule())
                            .overlay(Capsule().strokeBorder(SettingsLedgerStyle.line))
                            .padding(.trailing, compact ? 28 : 40).padding(.bottom, 46)
                            .accessibilityElement(children: .contain)
                        }
                    }
                }
            } else {
                Color.clear.allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(SettingsLedgerStyle.ink)
        .tint(.white)
        .background(SettingsLedgerStyle.canvas)
        .artContext(false)
        .environment(\.settingsLedger, history)
        .background {
            if screenIsActive {
                HStack {
                    shortcut("Search settings", key: "k", modifiers: .command, action: openSearch)
                    shortcut("Find settings", key: "f", modifiers: .command, action: openSearch)
                    if searchOpen {
                        shortcut("Open selected setting", key: .return, modifiers: .command) { submitSearch(openOnly: true) }
                    }
                    if history.lastAction != nil && !searchFocused {
                        shortcut("Undo setting change", key: "z", modifiers: .command) { history.undo(); undoVisible = false }
                    }
                }
                .frame(width: 0, height: 0).clipped().accessibilityHidden(true)
            }
        }
        .onReceive(AppNavigator.shared.$requestedSettings) { route in
            guard let route else { return }
            AppNavigator.shared.requestedSettings = nil
            open(route)
        }
        .onAppear { history.observeProfile(settings.$activeProfileID) }
        .task(id: history.revision) {
            guard history.lastAction != nil else {
                if undoVisible { undoVisible = false }
                return
            }
            undoVisible = true
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { undoVisible = false }
        }
        .sheet(isPresented: $showingProfileSwitcher) {
            AnyView(ProfileSwitcherSheet { open(.profiles) }.environment(\.settingsLedger, nil))
        }
        .onExitCommand {
            if searchOpen { closeSearch() }
            else if area != .overview || showingChanges { navigate(.overview, nil) }
        }
    }

    // Erase only the selected workspace. Otherwise the generic type of the
    // overview also includes every chapter, search result and inspector.
    private func workspace(width: CGFloat, rowWidth: CGFloat, gap: CGFloat, columns: Bool,
                           edits: [SettingsLedgerField]) -> AnyView {
        if !searchOpen && !showingChanges {
            if area == .overview {
                return AnyView(ScrollView {
                    SettingsLedgerOverview { navigate($0, $1) }
                        .padding(.bottom, 32)
                }
                .scrollIndicators(.hidden))
            }
            if chapter == .connection {
                return AnyView(ConnectionLedgerView(profileID: settings.activeProfileID, width: width) {
                    navigate(.playback, .buffer)
                })
            }
            if chapter == .route(.integrations) {
                return AnyView(IntegrationsWorkspace(width: width, rowWidth: rowWidth, gap: gap) { available in
                    ledger(width: available) { integrations }
                })
            }
        }
        return AnyView(HStack(alignment: .top, spacing: gap) {
            ledger(width: rowWidth) {
                if searchOpen { searchResults }
                else if showingChanges { changedRows(edits) }
                else { areaContent }
            }
            if columns {
                ScrollView {
                    SettingsLedgerPreview(area: previewArea, changed: showingChanges ? edits : nil,
                                          history: history, proposedCacheSeconds: proposedCacheSeconds)
                        .padding(.top, 8)
                }
                .scrollIndicators(.hidden)
                .frame(maxWidth: .infinity)
            }
        })
    }

    private var integrations: some View {
        IntegrationsSettingsScreen(onBack: {}, onOpenDebrid: { open(.debrid) },
            onOpenTracking: { open(.tracking, target: $0) },
            onOpenNextEpisode: { navigate(.playback, .nextEpisode) },
            scrobbleControls: true)
    }

    // Only the narrow window needs a fallback menu. Avoid resolving a
    // second set of keyboard commands alongside the full-width switcher.
    private func header(compact: Bool) -> AnyView {
        if searchOpen {
            return AnyView(HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").foregroundStyle(SettingsLedgerStyle.secondary)
                TextField("Search settings", text: $query)
                    .textFieldStyle(.plain).font(.system(size: 24, weight: .medium))
                    .focused($searchFocused)
                    .onSubmit { submitSearch() }
                    .onKeyPress(.upArrow) { moveSearch(-1) }
                    .onKeyPress(.downArrow) { moveSearch(1) }
                    .onChange(of: query) { _, _ in searchSelection = 0 }
                Button("Done") { closeSearch() }.buttonStyle(.bordered)
                keycap("esc")
            }.frame(height: 104))
        }
        if !compact {
            return AnyView(ZStack {
                areaSwitcher
                HStack {
                    pageTitle
                    Spacer(minLength: 0)
                    searchButton(compact: false)
                }
            }.padding(.top, 8).frame(height: 104))
        }
        return AnyView(ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                pageTitle
                Spacer(minLength: 0)
                areaSwitcher
                Spacer(minLength: 0)
                searchButton(compact: true)
            }
            HStack {
                pageTitle
                Spacer(minLength: 0)
                Menu(area.title) {
                    ForEach(SettingsArea.allCases) { item in
                        Button(item.title) { navigate(item, nil) }
                            .keyboardShortcut(screenIsActive ? KeyboardShortcut(item.shortcut, modifiers: .option) : nil)
                    }
                }
                searchButton(compact: true)
            }
        }.padding(.top, 8).frame(height: 104))
    }

    private var pageTitle: some View {
        Text(title).font(.system(size: 28, weight: .semibold)).tracking(-0.56)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityAddTraits(.isHeader)
    }

    private var areaSwitcher: some View {
        HStack(spacing: 1) {
            ForEach(SettingsArea.allCases) { item in
                let selected = item == area && !showingChanges
                Button { navigate(item, nil) } label: {
                    Text(item.title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(selected ? SettingsLedgerStyle.ink : SettingsLedgerStyle.secondary)
                        .padding(.horizontal, 12).frame(height: 30)
                        .background(selected ? Color.white.opacity(0.15) : .clear, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(screenIsActive ? KeyboardShortcut(item.shortcut, modifiers: .option) : nil)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .fixedSize()
        .padding(3)
        .background(Color.white.opacity(reduceTransparency ? 0.12 : 0.06), in: Capsule())
        .glassEffect(reduceTransparency ? .identity : .regular.interactive(), in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Settings areas")
    }

    private func searchButton(compact: Bool) -> some View {
        Button(action: openSearch) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                if !compact {
                    Text("Search settings")
                    Spacer(minLength: 0)
                    keycap("⌘K")
                }
            }
            .foregroundStyle(SettingsLedgerStyle.secondary)
            .padding(.horizontal, compact ? 0 : 12)
            .frame(width: compact ? 36 : 232, height: 36)
            .background(Color.white.opacity(0.07), in: Capsule())
            .overlay(Capsule().strokeBorder(SettingsLedgerStyle.line))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Search settings")
        .help("Search settings (⌘K)")
    }

    private func chapterBar(_ edits: [SettingsLedgerField]) -> some View {
        let counts = Dictionary(grouping: edits, by: \.chapter).mapValues(\.count)
        return ScrollView(.horizontal) {
            HStack(spacing: 24) {
                ForEach(area.chapters.filter { $0 != .liveTV || selectAppTab != nil }) { item in
                    let count = counts[item, default: 0]
                    Button { navigate(area, item) } label: {
                        HStack(alignment: .top, spacing: 4) {
                            Text(item.title).font(.system(size: 15, weight: .medium))
                            if count > 0 {
                                Text("\(count)").font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(SettingsLedgerStyle.muted)
                            }
                        }
                        .foregroundStyle(item == chapter ? SettingsLedgerStyle.ink : SettingsLedgerStyle.muted)
                        .padding(.bottom, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(item == chapter ? .isSelected : [])
                }
            }
        }
        .scrollIndicators(.hidden)
        .frame(height: 32, alignment: .topLeading)
    }

    private func ledger<Rows: View>(width: CGFloat, @ViewBuilder rows: @escaping () -> Rows) -> some View {
        LedgerScroll(width: width, area: area, chapter: chapter, rowTarget: rowTarget,
                     navigationRevision: navigationRevision, searchOpen: searchOpen, showingChanges: showingChanges,
                     searchSelection: searchSelection, selectedSearchID: { searchOpen ? selectedSearchID : nil },
                     rows: rows)
    }

    // The inspector only needs the selected rows. Keep the scroll modifiers
    // and environment below that boundary so they aren't part of its type.
    private struct LedgerScroll<Rows: View>: View {
        let width: CGFloat
        let area: SettingsArea
        let chapter: SettingsChapter?
        let rowTarget: String?
        let navigationRevision: Int
        let searchOpen: Bool
        let showingChanges: Bool
        let searchSelection: Int
        let selectedSearchID: () -> String?
        let rows: () -> Rows

        var body: some View {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                        rows()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 8).padding(.bottom, 44)
                    .id("ledger-start")
                }
                .scrollIndicators(.hidden)
                .onChange(of: searchSelection) { _, _ in
                    if let id = selectedSearchID() { proxy.scrollTo(id) }
                }
                .task(id: navigationRevision) {
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    if let rowTarget {
                        proxy.scrollTo("ledger-start", anchor: .top)
                        proxy.scrollTo(rowTarget, anchor: .center)
                    } else if !searchOpen && !showingChanges && (chapter?.isPlaybackAnchor == true || area == .subtitles),
                              let chapter, chapter != area.chapters.first {
                        proxy.scrollTo(chapter, anchor: .top)
                    } else {
                        proxy.scrollTo("ledger-start", anchor: .top)
                    }
                }
            }
            .frame(width: width)
            .environment(\.settingsContentWidth, width)
            .environment(\.settingsInlinePage, true)
            .environment(\.settingsEmbeddedPage, true)
            .environment(\.settingsCanNavigateBack, false)
            .environment(\.settingsRowTarget, rowTarget)
            .environment(\.settingsEditChapter, chapter)
        }
    }

    @ViewBuilder private var areaContent: some View {
        if area == .subtitles || chapter?.isPlaybackAnchor == true {
            PlaybackSettingsScreen(onBack: {}, subtitlesOnly: area == .subtitles, onOpenStreams: {
                open(.streams)
            })
        } else if let chapter {
            switch chapter {
            case .account:
                AccountScreen(ledgerPart: .account)
            case .leave:
                AccountScreen(ledgerPart: .leave)
            case .route(let route):
                routeContent(route)
            default:
                EmptyView()
            }
        }
    }

    // Dispatch one destination without building a nested ConditionalContent
    // type over every page. The selected page keeps its own typed row tree.
    private func routeContent(_ route: SettingsRoute) -> AnyView {
        switch route {
        case .root, .sources, .playback, .subtitles: AnyView(EmptyView())
        case .debrid:
            AnyView(Group {
                DebridSettingsScreen(onBack: {})
                AddonsSettingsScreen(onBack: {})
                    .environment(\.settingsEditChapter, .route(.addons))
                    .environment(\.settingsRowTarget, nil)
            })
        case .addons: AnyView(AddonsSettingsScreen(onBack: {}))
        case .streams: AnyView(StreamsSettingsScreen(onBack: {}))
        case .mediaServers: AnyView(MediaServersSettingsScreen(onBack: {}))
        case .plugins: AnyView(PluginsSettingsScreen(onBack: {}))
        case .skipSources: AnyView(SkipSourcesSettingsSection())
        case .appearance:
            AnyView(Group {
                AppearanceSettingsScreen(onBack: {})
                HomeSettingsScreen(onBack: {}).environment(\.settingsEditChapter, .route(.home))
            })
        case .home: AnyView(HomeSettingsScreen(onBack: {}))
        case .continueWatching: AnyView(ContinueWatchingSettingsScreen(onBack: {}))
        case .posters: AnyView(PosterCustomizationScreen(onBack: {}))
        case .meta: AnyView(MetaScreenSettingsScreen(onBack: {}))
        case .downloads: AnyView(DownloadsScreen())
        case .profiles: AnyView(ProfilesScreen())
        case .integrations: AnyView(integrations)
        case .tracking: AnyView(TrackingSettingsView(onBack: {}))
        case .notifications: AnyView(NotificationSettingsScreen(onBack: {}))
        case .privacy: AnyView(privacy)
        case .contentDiscovery:
            AnyView(ContentDiscoverySettingsScreen(onBack: {}, onOpenAddons: { open(.addons) }))
        case .backup: AnyView(BackupSettingsScreen(onBack: {}))
        case .advanced: AnyView(AdvancedSettingsScreen(onBack: {}))
        case .about:
            AnyView(SettingsSection(title: "Fastio") {
                SettingsGroup {
                    SettingsValueRow(title: "Version", value: "\(AppVersion.display) (\(AppVersion.build))")
                    SettingsNavigationRow(title: "Backup & restore") { open(.backup) }
                    SettingsNavigationRow(title: "Licenses & attribution") { open(.licenses) }
                    SettingsNavigationRow(title: "Advanced") { open(.advanced) }
                }
            })
        case .licenses: AnyView(LicensesSettingsScreen(onBack: {}))
        }
    }

    private var privacy: some View {
        VStack(alignment: .leading, spacing: 28) {
            SettingsSection(title: "Account and data") {
                SettingsGroup {
                    SettingsNavigationRow(title: "Account", subtitle: "Sign in, sync or manage your account.") {
                        navigate(.accounts, .account)
                    }
                    if let address = Bundle.main.object(forInfoDictionaryKey: "FastioPrivacyPolicyURL") as? String,
                       let policy = URL(string: address), policy.scheme == "https", policy.host != nil {
                        SettingsNavigationRow(title: "Fastio privacy policy") { NSWorkspace.shared.open(policy) }
                    }
                    SettingsNavigationRow(title: "Nuvio privacy policy") {
                        if let url = URL(string: "https://nuvio.tv/privacy") { NSWorkspace.shared.open(url) }
                    }
                    SettingsNavigationRow(title: "Advanced", subtitle: "Diagnostics and caches.") { open(.advanced) }
                }
            }
            SettingsSection(title: "How Fastio uses data") {
                SettingsGroup {
                    SettingsInfoRow(text: "Watch history and viewing statistics are stored by profile on this Mac. Viewing time is counted while playback advances.", symbol: "clock")
                    SettingsNavigationRow(title: "Tracking and sync", subtitle: "Services connected to this profile.") { open(.tracking) }
                    SettingsNavigationRow(title: "Addon requests", subtitle: "Enabled addons may receive search and title or stream lookup requests.") { open(.addons) }
                    SettingsNavigationRow(title: "Local app control", subtitle: "Read and control permissions for apps running as your macOS user.") { open(.advanced) }
                    SettingsNavigationRow(title: "Recent searches") { open(.contentDiscovery, target: "Recent searches") }
                }
            }
        }
    }

    private var searches: [(SettingsLedgerField, SettingsLedgerProposal)] {
        let parts = textQuery.split(whereSeparator: \.isWhitespace)
        guard let number = parts.firstIndex(where: { Double($0.replacingOccurrences(of: "%", with: "")) != nil }),
              number > 0 else { return [] }
        let name = parts[..<number].joined(separator: " ")
        let value = parts[number...].joined(separator: " ")
        return SettingsLedgerFields.all.compactMap { field in
            guard field.title.localizedCaseInsensitiveContains(name), field.isAvailable(),
                  let proposal = field.proposal?(value) else { return nil }
            return (field, proposal)
        }
    }

    private var matches: [SettingsLedgerField] {
        guard !textQuery.isEmpty else { return [] }
        let proposals = searches
        let proposed = Set(proposals.map { $0.0.id })
        let term = proposals.isEmpty ? textQuery : textQuery.split(whereSeparator: \.isWhitespace)
            .prefix(while: { Double($0.replacingOccurrences(of: "%", with: "")) == nil })
            .joined(separator: " ")
        return SettingsLedgerFields.all.filter { $0.matches(term) && !proposed.contains($0.id) }
    }

    private var indexedMatches: [SettingsSearchEntry] {
        let titles = Set(matches.map { $0.title.lowercased() })
        return SettingsSearchIndex.results(for: textQuery).filter { !titles.contains($0.targetTitle.lowercased()) }
    }

    private var searchResults: some View {
        let proposals = searches
        let matchingFields = matches
        let entries = indexedMatches
        let selection = selectedSearchID
        return VStack(alignment: .leading, spacing: 28) {
            if !proposals.isEmpty {
                SettingsSection(title: "Set") {
                    SettingsGroup {
                        ForEach(proposals, id: \.0.id) { field, proposal in
                            searchHighlight(field.id, selected: selection) { ledgerRow(field, proposal: proposal) }
                        }
                    }
                }
            }
            if !textQuery.isEmpty {
                SettingsSection(title: "Settings", caption: "\(matchingFields.count + entries.count)") {
                    SettingsGroup {
                        ForEach(matchingFields) { field in
                            searchHighlight(field.id, selected: selection) { ledgerRow(field) }
                        }
                        ForEach(entries) { entry in
                            searchHighlight(entry.id, selected: selection) {
                                SettingsNavigationRow(title: entry.title, subtitle: entry.context) { open(entry) }
                            }
                        }
                        if matchingFields.isEmpty && entries.isEmpty && proposals.isEmpty {
                            SettingsInfoRow(text: "No setting matches", symbol: "magnifyingglass")
                        }
                    }
                }
            }
        }
    }

    private var searchIDs: [String] {
        searches.map { $0.0.id } + matches.map(\.id) + indexedMatches.map(\.id)
    }

    private var selectedSearchID: String? {
        let ids = searchIDs
        return ids.indices.contains(searchSelection) ? ids[searchSelection] : ids.first
    }

    private func moveSearch(_ step: Int) -> KeyPress.Result {
        let ids = searchIDs
        guard !ids.isEmpty else { return .ignored }
        searchSelection = min(ids.count - 1, max(0, searchSelection + step))
        return .handled
    }

    private func searchHighlight<Content: View>(_ id: String, selected: String?, @ViewBuilder content: () -> Content) -> some View {
        content()
            .background(id == selected ? Color.white.opacity(0.055) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .padding(.horizontal, 4)
            .id(id)
    }

    private func changedRows(_ changed: [SettingsLedgerField]) -> some View {
        VStack(alignment: .leading, spacing: 28) {
            if changed.isEmpty { Text("All tracked settings are at their defaults.").foregroundStyle(SettingsLedgerStyle.secondary) }
            ForEach(SettingsArea.allCases) { item in
                let fields = changed.filter { $0.chapter.area == item }
                if !fields.isEmpty {
                    SettingsSection(title: item.title, caption: "\(fields.count)") {
                        SettingsGroup {
                            ForEach(fields) { ledgerRow($0) }
                        }
                        Button("Reset \(fields.count)") { history.reset(fields, label: "\(item.title) reset") }
                            .buttonStyle(.bordered).controlSize(.small)
                    }
                }
            }
        }
    }

    private func ledgerRow(_ field: SettingsLedgerField, proposal: SettingsLedgerProposal? = nil) -> some View {
        SettingsStaticRow(title: field.title, subtitle: field.chapter.title) {
            Text(field.current()).font(.system(size: 12, design: .monospaced))
                .foregroundStyle(SettingsLedgerStyle.secondary).lineLimit(1)
                .accessibilityLabel("Current value, \(field.current())")
            if let proposal {
                Button("Set \(proposal.value)") { proposal.apply(history) }.buttonStyle(.borderedProminent)
            } else if let control = field.control, field.isAvailable() {
                control(history)
            }
            Button {
                navigate(field.chapter.area, field.chapter, target: field.title)
            } label: {
                Image(systemName: "arrow.up.right")
            }
            .buttonStyle(.borderless).help("Open \(field.title)").accessibilityLabel("Open \(field.title)")
            if field.isChanged() {
                Button("Reset") { history.reset([field], label: "\(field.title) reset") }
                    .buttonStyle(.bordered).controlSize(.small)
                    .help("Default: \(field.defaultValue)")
            }
        }
    }

    private var proposedCacheSeconds: Int? {
        guard searchOpen,
              let item = searches.first(where: { $0.0.id == selectedSearchID }),
              item.0.chapter == .buffer, item.0.title == "Cache seconds" else { return nil }
        let seconds = Int(item.1.number)
        return seconds == playback.settings.cacheSeconds ? nil : seconds
    }

    private var previewArea: SettingsArea {
        if searchOpen {
            if let id = selectedSearchID {
                return searches.first(where: { $0.0.id == id })?.0.chapter.area
                    ?? matches.first(where: { $0.id == id })?.chapter.area
                    ?? indexedMatches.first(where: { $0.id == id })?.area ?? area
            }
        }
        return area
    }

    private func footer(changedCount: Int) -> some View {
        HStack(spacing: 14) {
            if searchOpen {
                HStack(spacing: 6) { keycap("↑↓"); Text("select") }
                HStack(spacing: 6) { keycap("↩"); Text("set or open") }
                HStack(spacing: 6) { keycap("⌘↩"); Text("open") }
            } else {
                HStack(spacing: 6) { keycap("⌥1–7"); Text("area") }
                if area != .overview || showingChanges {
                    HStack(spacing: 6) { keycap("⌘Z"); Text("undo") }
                }
            }
            Spacer()
            Button("\(changedCount) changed from default") {
                closeSearch()
                showingChanges = true
                navigationRevision += 1
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(showingChanges ? .isSelected : [])
        }
        .font(.system(size: 12))
        .foregroundStyle(SettingsLedgerStyle.muted)
        .frame(height: 40)
    }

    private func keycap(_ text: String) -> some View {
        Text(text).font(.system(size: 11, design: .monospaced))
            .foregroundStyle(SettingsLedgerStyle.secondary)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
            .accessibilityHidden(true)
    }

    private func shortcut(_ title: String, key: KeyEquivalent, modifiers: EventModifiers, action: @escaping () -> Void) -> some View {
        Button(title, action: action).keyboardShortcut(key, modifiers: modifiers)
    }

    private func openSearch() {
        searchOpen = true
        query = ""
        navigationRevision += 1
        Task { @MainActor in
            await Task.yield()
            if searchOpen { searchFocused = true }
        }
    }

    private func closeSearch() {
        searchOpen = false
        searchFocused = false
        query = ""
    }

    private func submitSearch(openOnly: Bool = false) {
        guard let selectedSearchID else { return }
        if let (field, proposal) = searches.first(where: { $0.0.id == selectedSearchID }) {
            if openOnly { navigate(field.chapter.area, field.chapter, target: field.title) }
            else { proposal.apply(history) }
        } else if let field = matches.first(where: { $0.id == selectedSearchID }) {
            navigate(field.chapter.area, field.chapter, target: field.title)
        } else if let entry = indexedMatches.first(where: { $0.id == selectedSearchID }) {
            open(entry)
        }
    }

    private func navigate(_ area: SettingsArea, _ targetChapter: SettingsChapter?, target: String? = nil) {
        if targetChapter == .liveTV { selectAppTab?(.liveTV); return }
        self.area = area
        chapter = targetChapter ?? area.chapters.first
        rowTarget = target
        showingChanges = false
        closeSearch()
        navigationRevision += 1
    }

    private func open(_ route: SettingsRoute, target: String? = nil) {
        let (area, chapter) = SettingsArea.destination(for: route)
        navigate(area, chapter, target: target)
    }

    private func open(_ entry: SettingsSearchEntry) {
        if entry.id == "live-tv" { navigate(.sources, .liveTV) }
        else if entry.id == "connection" { navigate(.sources, .connection) }
        else if entry.id == "switch-profile" { open(.profiles); showingProfileSwitcher = true }
        else if entry.presentsAccount {
            navigate(.accounts, ["Sign Out", "Delete account", "Delete Account"].contains(entry.targetTitle) ? .leave : .account,
                     target: entry.targetTitle)
        } else if let field = SettingsLedgerFields.all.first(where: {
            $0.title == entry.targetTitle && ($0.chapter.area == SettingsArea.destination(for: entry.route).0
                || entry.route == .playback && [.sources, .subtitles].contains($0.chapter.area))
        }) {
            navigate(field.chapter.area, field.chapter, target: field.title)
        } else {
            open(entry.route, target: entry.targetTitle)
        }
    }
}

extension SettingsChapter {
    var isPlaybackAnchor: Bool { area == .playback && self != .route(.downloads) }
}
