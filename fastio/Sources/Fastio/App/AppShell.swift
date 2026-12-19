import FastioRecsBridge
import SwiftUI
import AppKit
import Combine

// MARK: - Screen activity
//
// Set by AppShell for every tab. Offscreen tabs keep their view identity (A5)
// but stop animating: the hero timer and shimmer read this.

private struct ScreenActiveKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var screenIsActive: Bool {
        get { self[ScreenActiveKey.self] }
        set { self[ScreenActiveKey.self] = newValue }
    }
}

// MARK: - Tabs

/// Lets a page switch the rail destination (e.g. Library's "Browse Home").
struct SelectAppTabAction {
    let perform: (AppTab) -> Void
    func callAsFunction(_ tab: AppTab) { perform(tab) }
}

private struct SelectAppTabKey: EnvironmentKey {
    static let defaultValue: SelectAppTabAction? = nil
}

extension EnvironmentValues {
    var selectAppTab: SelectAppTabAction? {
        get { self[SelectAppTabKey.self] }
        set { self[SelectAppTabKey.self] = newValue }
    }
}

enum AppTab: String, CaseIterable, Identifiable {
    case home, search, movies, series, liveTV, library, downloads, party, stats, settings

    var id: String { rawValue }

    /// Rail order (docs/design/home-v2.md §2). Settings lives at the bottom.
    static let railOrder: [AppTab] = [.search, .home, .movies, .series, .liveTV, .library, .downloads, .party, .stats]

    var title: String {
        switch self {
        case .home: return "Home"
        case .search: return "Search"
        case .movies: return "Movies"
        case .series: return "Series"
        case .liveTV: return "Live TV"
        case .library: return "Library"
        case .downloads: return "Downloads"
        case .party: return "Watch Party"
        case .stats: return "Stats"
        case .settings: return "Settings"
        }
    }

    /// One line style, never filled (spec: "never mix filled and line icons").
    var symbol: String {
        switch self {
        case .home: return "house"
        case .search: return "magnifyingglass"
        case .movies: return "film"
        case .series: return "tv"
        case .liveTV: return "antenna.radiowaves.left.and.right"
        case .library: return "books.vertical"
        case .downloads: return "arrow.down.circle"
        case .party: return "person.2"
        case .stats: return "chart.bar"
        case .settings: return "gearshape"
        }
    }

    /// Number shortcuts follow the five content sections; search uses Cmd+K.
    var shortcutNumber: Int? {
        switch self {
        case .home: return 1
        case .movies: return 2
        case .series: return 3
        case .library: return 4
        case .downloads: return 5
        case .stats: return 6
        case .search, .liveTV, .party, .settings: return nil
        }
    }

    var shortcutLabel: String {
        switch self {
        case .search: return "⌘K"
        case .settings: return "⌘,"
        default: return shortcutNumber.map { "⌘\($0)" } ?? ""
        }
    }

    var searchShortcutDestination: AppTab {
        self == .settings ? .settings : .search
    }

    static func tab(forShortcut number: Int) -> AppTab? {
        allCases.first { $0.shortcutNumber == number }
    }
}

extension View {
    /// A retained NavigationStack may still report its full-screen ideal width
    /// while the rail reappears. Accept the window's proposal even then, and
    /// keep each sibling's origin fixed at the leading edge.
    func shellViewport() -> some View {
        frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - Shell

/// Selected profile and tab-specific artwork state for the app chrome.
/// Keep the action in the environment stable when the player, keyboard focus
/// or rail changes. The lifetime of the subject is local to this window.
@MainActor
private final class ShellProfile: ObservableObject {
    private struct Selection: Equatable {
        let id: UUID?
        let profile: Profile?
    }

    @Published private var selected: Selection
    @Published private var artTabs: [AppTab: Bool] = [:]
    var activeProfileID: UUID? { selected.id }
    var activeProfile: Profile? { selected.profile }
    let requests: PassthroughSubject<AppTab, Never>
    let action: SelectAppTabAction

    func hasArt(_ tab: AppTab) -> Bool { artTabs[tab] ?? false }

    func setArt(_ value: Bool, for tab: AppTab) {
        if hasArt(tab) != value { artTabs[tab] = value }
    }

    init() {
        let settings = Settings.shared
        selected = Selection(id: settings.activeProfileID, profile: settings.activeProfile)
        let channel = PassthroughSubject<AppTab, Never>()
        requests = channel
        action = SelectAppTabAction { channel.send($0) }
        settings.$activeProfileID.combineLatest(settings.$profiles)
            .map { id, profiles in Selection(id: id, profile: profiles.first { $0.id == id }) }
            .removeDuplicates()
            .dropFirst()
            .assign(to: &$selected)
    }
}

/// Root shell. The rail is content-safe: pages are laid out beside it while
/// their artwork runs underneath, and it never opens over the page. See `Rail`.
struct AppShell: View {
    var snapshotRecommendations: RecsPage? = nil
    @StateObject private var settings = ShellProfile()
    @ObservedObject private var appearance = AppearanceStore.shared
    @ObservedObject private var player = PlayerBridge.shared
    @ObservedObject private var embeddedPlayer = EmbeddedPlayerPresenter.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var avatarFocused: Bool
    @State private var tab: AppTab = .home
    @State private var showingAccount = false
    @State private var showingProfileSwitcher = false
    @State private var managingProfiles = false
    @State private var profileDestination: ProfileDestination?
    private enum ProfileDestination { case manage, account }
    @State private var showingPlaybackError = false
    private struct SourceRecovery: Identifiable {
        let identity: PlaybackIdentity
        let position: Double?
        var id: String { identity.id }
    }
    @State private var playbackRecovery: SourceRecovery?
    /// Tabs become live on first visit and stay alive thereafter, so switching
    /// back never rebuilds or refetches the screen (A5).
    @State private var visitedTabs: Set<AppTab> = [.home]
    /// Pauses hero/shimmer animation while the window is not key (A11).
    @State private var windowIsKey = true

    private var usesTopBar: Bool { appearance.settings.navBarStyle == NavBarStyle.topBar.rawValue }
    private var railWidth: CGFloat { railIsVisible && !usesTopBar ? RailMetrics.width : 0 }

    private var railIsVisible: Bool {
        !showingProfileSwitcher && !managingProfiles && embeddedPlayer.overlay == nil
    }

    /// Appearance › App language. There are no translated UI resources yet, so
    /// this drives the locale used for dates, numbers and relative time.
    private var appLocale: Locale? {
        let code = appearance.settings.appLanguage
        guard code != "device", !code.isEmpty else { return nil }
        return Locale(identifier: code)
    }

    private var rail: some View {
        Rail(selection: Binding(get: { tab }, set: displayTab)) { avatarButton }
            .environment(\.artContext, settings.hasArt(tab))
    }

    private var avatarButton: some View {
        Button {
            showingProfileSwitcher = true
        } label: {
            Group {
                if let profile = settings.activeProfile {
                    RailAvatar(profile: profile)
                } else {
                    Image(systemName: "person.crop.circle")
                        .font(.system(size: 22, weight: .regular))
                        .foregroundStyle(Theme.ink2)
                        .frame(width: 40, height: 40)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(FButtonStyle())
        .focused($avatarFocused)
        .focusEffectDisabled()
        .environment(\.fButtonFocused, avatarFocused)
        .accessibilityLabel("Switch profile: \(settings.activeProfile?.name ?? "Profiles")")
        .help(settings.activeProfile?.name ?? "Profiles")
    }

    var body: some View {
        ZStack(alignment: .leading) {
            content
                .shellViewport()
                // A safe area rather than padding: pages lay out beside the
                // rail while their art and wash continue underneath it.
                .safeAreaPadding(.leading, railWidth)
                .safeAreaInset(edge: .top, spacing: 0) {
                    if railIsVisible && usesTopBar {
                        HStack(spacing: 10) {
                            ScrollView(.horizontal) {
                                HStack(spacing: 4) {
                                    ForEach(AppTab.allCases) { destination in
                                        Button {
                                            select(destination)
                                            if destination == .search { SearchFocusState.shared.request() }
                                        } label: {
                                            Label(destination.title, systemImage: destination.symbol)
                                                .fixedSize().padding(.horizontal, 10).frame(height: 34)
                                                .background(tab == destination ? Theme.fill2 : .clear, in: Capsule())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityAddTraits(tab == destination ? .isSelected : [])
                                        .help(destination.title)
                                    }
                                }.padding(.vertical, 4)
                            }.scrollIndicators(.hidden)
                            avatarButton
                        }
                        .padding(.leading, 80).padding(.trailing, 20).padding(.vertical, 6)
                        .background(.bar)
                        .accessibilityElement(children: .contain).accessibilityLabel("Navigation")
                    }
                }
                .environment(\.railWidth, railWidth)
                .environment(\.selectAppTab, settings.action)
            if railIsVisible && !usesTopBar {
                rail.background { WindowLayoutMarker(name: "rail") }.zIndex(20)
            }
        }
        .background { WindowLayoutMarker(name: "shell") }
        .background { BrowseWindowAnchor().allowsHitTesting(false).accessibilityHidden(true) }
        .background(Theme.canvas)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ReleaseNotice {
                AppNavigator.shared.requestedSettings = .advanced
                select(.settings)
            }
            .frame(height: railIsVisible && tab != .settings ? nil : 0)
            .clipped()
            .accessibilityHidden(!railIsVisible || tab == .settings)
        }
        .background(shortcutButtons)
        // Draw under the transparent titlebar: the hero backdrop reaches y = 0
        // on every tab and the traffic lights float over the content.
        .ignoresSafeArea(edges: .top)
        .preferredColorScheme(.dark)
        .task { await PartySession.shared.run() }
        .task {
            guard !SnapshotHarness.isActive else { return }
            ViewingLedger.shared.start()
            AgentControl.shared.start()
        }
        .onAppear { AppNavigator.shared.tab = tab }
        .onDisappear { AppNavigator.shared.tab = nil }
        .onChange(of: tab) { _, value in AppNavigator.shared.tab = value }
        .onReceive(settings.requests) { select($0) }
        .onReceive(AppNavigator.shared.$requestedTab) { requested in
            guard let requested else { return }
            AppNavigator.shared.requestedTab = nil
            select(requested)
        }
        .environment(\.locale, appLocale ?? Locale.autoupdatingCurrent)
        .sheet(isPresented: $showingAccount) { AccountScreen() }
        .sheet(isPresented: $showingProfileSwitcher, onDismiss: {
            let destination = profileDestination
            profileDestination = nil
            switch destination {
            case .manage: managingProfiles = true
            case .account: showingAccount = true
            case nil: break
            }
        }) {
            ProfileSwitcherSheet(onManage: { profileDestination = .manage },
                                 onOpenAccount: { profileDestination = .account })
        }
        .sheet(isPresented: $managingProfiles) {
            ProfilesScreen(onBack: { managingProfiles = false }, startsManaging: true)
                .frame(minWidth: 720, minHeight: 620)
                .preferredColorScheme(.dark)
        }
        .sheet(item: $player.nextPicker) { plan in
            StreamListView(item: plan.item, video: plan.video, onClose: { player.nextPicker = nil },
                           initialStartFromBeginning: true, choosingReplacement: true)
        }
        .sheet(item: $player.resumePicker) { attempt in
            let request = attempt.context
            StreamListView(item: request.item, video: request.video, onClose: { player.resumePicker = nil },
                initialStartFromBeginning: request.startOver, choosingReplacement: true,
                replacementPosition: request.position, resumeRepair: attempt)
        }
        .sheet(item: $playbackRecovery) { recovery in
            let identity = recovery.identity
            StreamListView(item: MediaItem(id: identity.itemID, type: identity.mediaType,
                name: identity.title, poster: identity.poster),
                video: identity.season.flatMap { season in
                    identity.episode.map { Video(id: "\(identity.itemID):\(season):\($0)", season: season, episode: $0) }
                }, onClose: { playbackRecovery = nil }, initialStartFromBeginning: false, choosingReplacement: true, replacementPosition: recovery.position,
                originalLanguage: identity.originalLanguage)
        }
        .alert("Playback unavailable", isPresented: $showingPlaybackError) {
            Button("Try another source") {
                let identity = player.failedIdentity
                player.stop()
                playbackRecovery = identity.map { SourceRecovery(identity: $0, position: nil) }
            }
            Button("Dismiss", role: .cancel) {}
        } message: {
            Text(player.state.label)
        }
        .onChange(of: player.state) { _, state in
            if case .failed = state { showingPlaybackError = true }
        }
        .onChange(of: player.sourceRequestID) { _, _ in
            let identity = player.failedIdentity ?? player.nowPlaying
            let sample = player.playbackControlSample
            player.stop()
            playbackRecovery = identity.map { SourceRecovery(identity: $0, position: sample?.ready == true ? sample?.position : nil) }
        }
        .onChange(of: settings.activeProfileID) { _, _ in
            playbackRecovery = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            if !windowIsKey { windowIsKey = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            if windowIsKey { windowIsKey = false }
        }
    }

    // MARK: Keyboard shortcuts

    /// Zero-size buttons that exist only to register the shell's shortcuts.
    private var shortcutButtons: some View {
        ZStack {
            ForEach(AppTab.allCases) { item in
                if let number = item.shortcutNumber {
                    Button("") {
                        select(item)
                    }
                    .keyboardShortcut(KeyEquivalent(Character(String(number))),
                                      modifiers: .command)
                }
            }
            Button("") {
                select(.settings)
            }
            .keyboardShortcut(",", modifiers: .command)
            if tab.searchShortcutDestination == .search {
                Button("") {
                    select(.search)
                    SearchFocusState.shared.request()
                }
                .keyboardShortcut("k", modifiers: .command)
                Button("") {
                    select(.search)
                    SearchFocusState.shared.request()
                }
                .keyboardShortcut("f", modifiers: .command)
            }
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .disabled(!railIsVisible)
        .accessibilityHidden(true)
    }

    private func select(_ destination: AppTab) {
        withAnimation(Motion.animation(Motion.page, reduceMotion: reduceMotion)) {
            displayTab(destination)
        }
    }

    /// Insert a first visit in the same update as the selection. Otherwise
    /// the outgoing tab vanishes before the incoming one even exists.
    private func displayTab(_ destination: AppTab) {
        guard tab != destination else { return }
        if !visitedTabs.contains(destination) { visitedTabs.insert(destination) }
        tab = destination
    }

    // MARK: Content

    private var content: some View {
        let selected = tab
        let visited = visitedTabs
        let keyboard = windowIsKey
        let still = reduceMotion
        let profile = settings
        let snapshot = snapshotRecommendations
        return ZStack {
            ForEach(AppTab.allCases) { item in
                if visited.contains(item) {
                    ShellPane(screen: ShellScreen(item: item, liveTVSelected: item == .liveTV && selected == item,
                                                  snapshotRecommendations: item == .home ? snapshot : nil),
                              visibility: ShellPaneVisibility(selected: selected == item, keyboard: keyboard,
                                                              reduceMotion: still),
                              profile: profile).equatable()
                }
            }
        }
    }
}

/// Changes to keyboard focus concern only the visible page. Likewise, a
/// switch between two other pages leaves every input of this pane identical.
struct ShellPaneVisibility: Equatable {
    let selected: Bool
    let active: Bool
    let offset: CGFloat

    init(selected: Bool, keyboard: Bool, reduceMotion: Bool) {
        self.selected = selected
        active = selected && keyboard
        offset = selected || reduceMotion ? 0 : 8
    }
}

private struct ShellPane: View, Equatable {
    let screen: ShellScreen
    let visibility: ShellPaneVisibility
    let profile: ShellProfile

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.visibility == rhs.visibility && lhs.profile === rhs.profile && lhs.screen == rhs.screen
    }

    var body: some View {
        let selected = visibility.selected
        screen.equatable()
            .shellViewport()
            .onPreferenceChange(ArtContextPreferenceKey.self) { [profile, item = screen.item] value in
                profile.setArt(value, for: item)
            }
            .transformPreference(AmbientArtKey.self) { if !selected { $0 = nil } }
            .opacity(selected ? 1 : 0)
            .offset(y: visibility.offset)
            .allowsHitTesting(selected)
            .accessibilityHidden(!selected)
            .environment(\.artworkIsVisible, selected)
            .environment(\.screenIsActive, visibility.active)
            .modifier(BrowseContentLifetime(selected: selected))
    }
}

/// Keep input changes to the rail and player out of unrelated tab bodies.
/// Each screen still observes its own model and its active environment.
private struct ShellScreen: View, Equatable {
    let item: AppTab
    let liveTVSelected: Bool
    let snapshotRecommendations: RecsPage?

    var body: some View {
        switch item {
        case .home: HomeScreen(snapshotRecommendations: snapshotRecommendations)
        case .search: SearchScreen().environment(\.customPosterSurface, .search)
        case .movies: DiscoverScreen(initialType: "movie")
        case .series: DiscoverScreen(initialType: "series")
        case .liveTV: LiveTVScreen(isSelected: liveTVSelected)
        case .library: LibraryScreen()
        case .downloads: DownloadsScreen()
        case .party: PartyScreen()
        case .stats: StatsScreen()
        case .settings: SettingsScreen()
        }
    }
}

// MARK: - Rail
//
// Floating discs over the art. A disc names itself by swelling in place: under
// the pointer or the keyboard it becomes a captioned tile that still fits inside
// the rail's own column. Labels used to grow sideways, which carried them across
// the page and over the hero's Play button.
//
//   • Every item owns a fixed slot, so nothing shifts beneath the pointer.
//   • The tile is never wider than the rail, so nothing is covered at any width.
//   • Neighbours lean in a little, like the Dock. Reduce Motion drops the lean
//     and the swell's spring; the caption and tile still appear.

enum RailMetrics {
    static let width: CGFloat = 76
    static let disc: CGFloat = 40
    static let slot: CGFloat = 54
    static let tile = CGSize(width: 68, height: 54)
    static func slot(forHeight height: CGFloat) -> CGFloat {
        // Mark, top/bottom safe space and minimum gap consume 132 points.
        min(slot, max(45, floor((height - 132) / CGFloat(AppTab.railOrder.count + 2))))
    }
}

private struct RailForcedTabKey: EnvironmentKey { static let defaultValue: AppTab? = nil }

extension EnvironmentValues {
    /// Opens one tile without a pointer, for captures.
    var railForcedTab: AppTab? {
        get { self[RailForcedTabKey.self] }
        set { self[RailForcedTabKey.self] = newValue }
    }
}

struct Rail<Avatar: View>: View {
    @Binding var selection: AppTab
    let avatar: Avatar
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Each tab's centre in the rail, for the dot that hops to the active one.
    @State private var centers: [AppTab: CGFloat] = [:]
    @State private var slot = RailMetrics.slot(forHeight: 680)
    @State private var pointed: AppTab?
    @FocusState private var focused: AppTab?

    init(selection: Binding<AppTab>, @ViewBuilder avatar: () -> Avatar) {
        _selection = selection
        self.avatar = avatar()
    }

    @Environment(\.railForcedTab) private var forcedTab
    private var raised: AppTab? { pointed ?? focused ?? forcedTab }

    var body: some View {
        GlassEffectContainer(spacing: 10) { VStack(spacing: 0) {
            FastioMark(size: 30)
                .padding(.bottom, 16)
                .accessibilityHidden(true)
            ForEach(AppTab.railOrder) { item($0) }
            Spacer(minLength: 16)
            item(.settings)
            avatar
                .frame(height: slot)
        } }
        .overlay(alignment: .topLeading) {
            // Sits in the rail's left margin. It steps back while its own tile
            // is open, which fills that margin.
            if let y = centers[selection] {
                BounceDot(y: y)
                    .offset(x: 8)
                    .opacity(raised == selection ? 0 : 1)
                    .fMotion(Motion.snap, value: raised)
            }
        }
        .coordinateSpace(.named(RailCenter.space))
        .padding(.top, 52)
        .padding(.bottom, 18)
        .frame(width: RailMetrics.width)
        .frame(maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Navigation")
        .onGeometryChange(for: CGFloat.self) { RailMetrics.slot(forHeight: $0.size.height) } action: { slot = $0 }
    }

    private func item(_ tab: AppTab) -> some View {
        RailItem(tab: tab, slot: slot, isActive: selection == tab, isRaised: raised == tab,
                 isFocused: focused == tab, lean: lean(tab), focus: $focused) {
            select(tab)
            if tab == .search { SearchFocusState.shared.request() }
        }
        .onKeyPress(.upArrow) { moveRailFocus(from: tab, step: -1) }
        .onKeyPress(.downArrow) { moveRailFocus(from: tab, step: 1) }
        .onHover { inside in
            if inside { pointed = tab } else if pointed == tab { pointed = nil }
        }
        .modifier(RailCenter(tab: tab, centers: $centers))
    }

    private func moveRailFocus(from tab: AppTab, step: Int) -> KeyPress.Result {
        let tabs = AppTab.railOrder + [.settings]
        guard let current = tabs.firstIndex(of: tab), tabs.indices.contains(current + step) else {
            return .ignored
        }
        focused = tabs[current + step]
        return .handled
    }

    /// Direct neighbours of the raised tile grow slightly.
    private func lean(_ tab: AppTab) -> CGFloat {
        guard !reduceMotion, let raised, raised != tab,
              let from = AppTab.railOrder.firstIndex(of: raised),
              let to = AppTab.railOrder.firstIndex(of: tab), abs(from - to) == 1 else { return 1 }
        return 1.08
    }

    private func select(_ destination: AppTab) {
        withAnimation(Motion.animation(Motion.page, reduceMotion: reduceMotion)) {
            selection = destination
        }
    }
}

/// Reports a rail item's vertical centre in the rail's coordinate space.
private struct RailCenter: ViewModifier {
    static let space = "fastio-rail"
    let tab: AppTab
    @Binding var centers: [AppTab: CGFloat]

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGFloat.self) { proxy in
            proxy.frame(in: .named(Self.space)).midY
        } action: { centers[tab] = $0 }
    }
}

private struct RailItem: View {
    let tab: AppTab
    let slot: CGFloat
    let isActive: Bool
    let isRaised: Bool
    let isFocused: Bool
    let lean: CGFloat
    let focus: FocusState<AppTab?>.Binding
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// One short word fits the tile; the tooltip and VoiceOver say it in full.
    private var caption: String { tab == .party ? "Party" : tab.title }
    private var foreground: Color {
        isActive ? Theme.canvas : (isRaised ? Theme.ink : Theme.ink.opacity(0.82))
    }

    var body: some View {
        Button(action: action) {
            let size = isRaised ? CGSize(width: RailMetrics.tile.width, height: min(slot, RailMetrics.tile.height)) : CGSize(width: RailMetrics.disc, height: RailMetrics.disc)
            let shape = RoundedRectangle(cornerRadius: isRaised ? 18 : RailMetrics.disc / 2, style: .continuous)
            VStack(spacing: isRaised ? 3 : 0) {
                icon.frame(width: 24, height: 22)
                if isRaised {
                    Text(caption)
                        .jbs(11, .semibold)
                        .lineLimit(1)
                        .fixedSize()
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.8, anchor: .top)))
                }
            }
            .foregroundStyle(foreground)
            .frame(width: size.width, height: size.height)
            .modifier(RailPlate(shape: shape, isActive: isActive))
            .overlay {
                if isFocused { shape.strokeBorder(isActive ? Theme.canvas.opacity(0.5) : Theme.ink, lineWidth: 2) }
            }
            .scaleEffect(lean)
            // The slot, not the disc, takes the pointer: no dead gaps between
            // items, and the target never changes size while you aim at it.
            .frame(width: RailMetrics.width, height: slot)
            .contentShape(Rectangle())
        }
        .buttonStyle(RailPressStyle())
        .focused(focus, equals: tab)
        .onKeyPress(.return) { action(); return .handled }
        .focusEffectDisabled()
        .animation(reduceMotion ? .easeOut(duration: 0.12) : Motion.lift, value: isRaised)
        .animation(reduceMotion ? nil : Motion.lift, value: lean)
        .zIndex(isRaised ? 1 : 0)
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .help(tab.shortcutLabel.isEmpty ? tab.title : "\(tab.title) (\(tab.shortcutLabel))")
    }

    @ViewBuilder
    private var icon: some View {
        if tab == .downloads {
            DownloadsRailBell(isActive: isActive)
        } else {
            Image(systemName: tab.symbol).font(.system(size: 17, weight: .regular))
        }
    }
}

/// Ink when current; otherwise glass, which adapts to the art behind it and
/// merges with a neighbour as it swells.
private struct RailPlate: ViewModifier {
    let shape: RoundedRectangle
    let isActive: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if isActive {
            content.background(Theme.ink, in: shape)
        } else if reduceTransparency {
            content.background(Theme.raised2, in: shape)
        } else {
            content.glassEffect(.regular.interactive(), in: shape)
        }
    }
}

private struct RailPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
            .opacity(configuration.isPressed && reduceMotion ? 0.8 : 1)
            .fMotion(Motion.tap, value: configuration.isPressed)
    }
}

/// Hover, press and focus for quiet text rows (crew, settings lists).
struct QuietRowStyle: ButtonStyle {
    var focused = false
    var radius: CGFloat = 12

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, focused: focused, radius: radius)
    }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let focused: Bool
        let radius: CGFloat
        @State private var hovering = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            configuration.label
                .background(Theme.ink.opacity(configuration.isPressed ? 0.14 : hovering ? 0.07 : 0), in: shape)
                .overlay {
                    if focused { shape.strokeBorder(Theme.ink, lineWidth: 2) }
                }
                .onHover { hovering = $0 }
                .fMotion(Motion.tap, value: hovering)
        }
    }
}

private struct RailAvatar: View {
    let profile: Profile

    var body: some View {
        CachedImage(
            url: profile.avatarURL.flatMap { URL(string: $0) },
            targetSize: CGSize(width: 40, height: 40)
        ) {
            fallback
        } failure: {
            fallback
        }
        .frame(width: 40, height: 40)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }

    private var fallback: some View {
        Image(systemName: "person.crop.circle")
            .font(.system(size: 24, weight: .regular))
            .foregroundStyle(Theme.ink2)
            .frame(width: 40, height: 40)
    }
}
