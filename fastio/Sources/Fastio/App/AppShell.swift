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

    /// Repeating the search shortcut refocuses the field even on the current
    /// tab. The generation also survives the first mount of SearchScreen.
    @MainActor func activate(searchFocus: SearchFocusState, select: (AppTab) -> Void) {
        Motion.immediately {
            select(self)
            if self == .search { searchFocus.request() }
        }
    }
}

/// Keep first mount and selection in the same update. Party can be entered
/// from Downloads, whose own return destination must survive the round trip.
struct ShellSelection: Equatable {
    private(set) var tab = AppTab.home
    private(set) var visited: Set<AppTab> = [.home]
    private(set) var partyBackTab = AppTab.settings

    mutating func display(_ destination: AppTab) {
        guard destination != tab else { return }
        if destination == .party { partyBackTab = tab }
        visited.insert(destination)
        tab = destination
    }

    func returnTab(in destinations: NuvioDestinations) -> AppTab {
        tab == .party ? partyBackTab : destinations.returnTab
    }
}

/// Resolve the chrome and its insets together, before an immersive page
/// can publish its first preference.
struct ShellChrome: Equatable {
    let visible: Bool
    let topBar: Bool
    let leading: CGFloat

    init(tab: AppTab, nuvio: Bool, destinations: NuvioDestinations, acceptsNavigation: Bool,
         usesTopBar: Bool, sidebarWidth: CGFloat) {
        visible = acceptsNavigation && !destinations.hidesNavigation(on: tab, nuvio: nuvio)
        topBar = visible && usesTopBar
        leading = visible && !usesTopBar ? sidebarWidth : 0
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
    @Published private(set) var destinations = NuvioDestinations()

    func expand(_ expanded: Bool, on tab: AppTab) {
        guard destinations.expanded.contains(tab) != expanded else { return }
        destinations.setExpanded(expanded, on: tab)
    }

    func leaving(_ previous: AppTab, for next: AppTab) {
        guard next.isNuvioUtility, !previous.isNuvioUtility, previous != destinations.returnTab else { return }
        destinations.leaving(previous, for: next)
    }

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
    @ObservedObject private var embeddedPlayer = EmbeddedPlayerPresenter.shared
    @Environment(\.motionPolicy) private var motion
    @FocusState private var avatarFocused: Bool
    @State private var selection = ShellSelection()
    private var tab: AppTab { selection.tab }
    @State private var showingAccount = false
    @State private var showingProfileSwitcher = false
    @State private var managingProfiles = false
    @State private var profileDestination: ProfileDestination?
    private enum ProfileDestination { case manage, account }

    @State private var desktopSize = CGSize(width: 1280, height: 820)
    @State private var desktopScroll = NuvioNavigationScroll()

    private var nuvio: Bool { appearance.settings.interfaceTheme == .nuvio }
    private var navigation: NuvioNavigationMetrics {
        NuvioNavigationMetrics(size: desktopSize, layout: appearance.settings.desktopNavigationLayout,
                               style: appearance.settings.activeNavBarStyle)
    }
    private var usesTopBar: Bool {
        nuvio ? navigation.top : appearance.settings.navBarStyle == NavBarStyle.topBar.rawValue
    }
    private var acceptsNavigation: Bool {
        !showingProfileSwitcher && !managingProfiles && !showingAccount && embeddedPlayer.overlay == nil
    }

    private var chrome: ShellChrome {
        ShellChrome(tab: tab, nuvio: nuvio, destinations: settings.destinations,
                    acceptsNavigation: acceptsNavigation, usesTopBar: usesTopBar,
                    sidebarWidth: nuvio ? navigation.leading : RailMetrics.width)
    }

    /// Formatting follows the selected app language. The Desktop static
    /// labels and layout direction are supplied by NuvioLanguageHost.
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
        let chrome = self.chrome
        ZStack(alignment: .leading) {
            content
                .shellViewport()
                // A safe area rather than padding: pages lay out beside the
                // rail while their art and wash continue underneath it.
                .safeAreaPadding(.leading, chrome.leading)
                .safeAreaInset(edge: .top, spacing: 0) {
                    if chrome.topBar && !nuvio {
                        HStack(spacing: 10) {
                            ScrollView(.horizontal) {
                                HStack(spacing: 4) {
                                    ForEach(AppTab.allCases) { destination in
                                        Button { activate(destination) } label: {
                                            Label(destination.title, systemImage: destination.symbol)
                                                .fixedSize().padding(.horizontal, 10).frame(height: 34)
                                                .background(tab == destination ? Theme.fill2 : .clear, in: Capsule())
                                        }
                                        .buttonStyle(FPressStyle())
                                        .preheatTarget(id: "tab/" + destination.rawValue, destination: .navigation(destination))
                                        .accessibilityAddTraits(tab == destination ? .isSelected : [])
                                        .help(destination.title)
                                    }
                                }.padding(.vertical, 4)
                            }.scrollIndicators(.hidden)
                            avatarButton
                        }
                        .padding(.leading, 80).padding(.trailing, 20).padding(.vertical, 6)
                        .background {
                            if motion.opaqueSurfaces { Theme.surface }
                            else { Rectangle().fill(.bar) }
                        }
                        .accessibilityElement(children: .contain).accessibilityLabel("Navigation")
                    }
                }
                .environment(\.railWidth, chrome.leading)
                .environment(\.selectAppTab, settings.action)
                .environment(\.nuvioReturnTab, selection.returnTab(in: settings.destinations))
            if chrome.visible && nuvio {
                NuvioNavigation(tab: tab, metrics: navigation, profile: settings.activeProfile,
                    glow: appearance.settings.activeNavBarGlow, select: displayTab,
                    manage: { managingProfiles = true }, account: { showingAccount = true })
                    .overlay(alignment: .leading) { PreheatSidebar(metrics: navigation) }
                    .zIndex(20)
            } else if chrome.visible && !chrome.topBar {
                rail.background { WindowLayoutMarker(name: "rail") }.zIndex(20)
            }
        }
        .environment(\.nuvioNavigationScroll, nuvio && chrome.topBar ? desktopScroll : nil)
        .environment(\.nuvioTopNavigation, nuvio && chrome.topBar)
        .environment(\.nuvioDesktopScale, nuvio ? navigation.scale : nil)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            if desktopSize != size && size.width > 0 && size.height > 0 { desktopSize = size }
        }
        .background { WindowLayoutMarker(name: "shell") }
        .background { BrowseWindowAnchor().allowsHitTesting(false).accessibilityHidden(true) }
        .background {
            NuvioMembershipHost(enabled: nuvio && acceptsNavigation && tab != .settings && tab != .stats && tab != .party)
        }
        .background(Theme.canvas)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ReleaseNotice {
                AppNavigator.shared.requestedSettings = .advanced
                select(.settings)
            }
            .frame(height: chrome.visible && tab != .settings ? nil : 0)
            .clipped()
            .allowsHitTesting(chrome.visible && tab != .settings)
            .accessibilityHidden(!chrome.visible || tab == .settings)
        }
        .background(shortcutButtons)
        .modifier(NuvioOptionsHost(enabled: nuvio && acceptsNavigation && tab != .party, profile: settings.activeProfileID,
                                   tab: tab, scale: navigation.scale))
        .modifier(PreheatShell(tab: tab, enabled: acceptsNavigation && motion.active,
                               desktopScale: nuvio ? navigation.scale : nil))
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
        .sheet(isPresented: $showingAccount) { AnyView(AccountScreen()) }
        .sheet(isPresented: $showingProfileSwitcher, onDismiss: {
            let destination = profileDestination
            profileDestination = nil
            switch destination {
            case .manage: managingProfiles = true
            case .account: showingAccount = true
            case nil: break
            }
        }) {
            AnyView(ProfileSwitcherSheet(onManage: { profileDestination = .manage },
                                         onOpenAccount: { profileDestination = .account }))
        }
        .sheet(isPresented: $managingProfiles) {
            AnyView(ProfilesScreen(onBack: { managingProfiles = false }, startsManaging: true)
                .frame(minWidth: 720, minHeight: 620)
                .preferredColorScheme(.dark))
        }
        .modifier(ShellPlaybackPresentations(profileID: settings.activeProfileID))
    }

    // MARK: Keyboard shortcuts

    /// Zero-size buttons that exist only to register the shell's shortcuts.
    private var shortcutButtons: some View {
        ZStack {
            ForEach(AppTab.allCases) { item in
                if let number = item.shortcutNumber {
                    Button("") { activate(item) }
                        .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
                }
            }
            Button("") { activate(.settings) }
                .keyboardShortcut(",", modifiers: .command)
            if tab.searchShortcutDestination == .search {
                Button("") { activate(.search) }
                    .keyboardShortcut("k", modifiers: .command)
                if nuvio {
                    Button("") {
                        ControllerNavigation.navigationShortcut()
                        activate(.search)
                    }
                    .keyboardShortcut("k", modifiers: .control)
                }
                Button("") { activate(.search) }
                    .keyboardShortcut("f", modifiers: .command)
            }
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .disabled(!acceptsNavigation)
        .accessibilityHidden(true)
    }

    private func activate(_ destination: AppTab) {
        destination.activate(searchFocus: .shared, select: displayTab)
    }

    private func select(_ destination: AppTab) {
        Motion.immediately { displayTab(destination) }
    }

    /// Insert a first visit in the same update as the selection. Otherwise
    /// the outgoing tab vanishes before the incoming one even exists.
    private func displayTab(_ destination: AppTab) {
        guard tab != destination else { return }
        settings.leaving(tab, for: destination)
        selection.display(destination)
    }

    // MARK: Content

    private var content: some View {
        let selected = tab
        let visited = selection.visited
        let keyboard = motion.active && acceptsNavigation && !ArtworkVisibility.shared.suspended
        let still = motion.reduceMotion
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

/// Source repair and the next-episode picker follow the same playback
/// session. Their updates do not need to re-evaluate the rail and every
/// mounted tab on each change to the player's published state.
private struct ShellPlaybackPresentations: ViewModifier {
    let profileID: UUID?
    @ObservedObject private var player = PlayerBridge.shared
    @State private var showingPlaybackError = false
    private struct SourceRecovery: Identifiable {
        let identity: PlaybackIdentity
        let position: Double?
        var id: String { identity.id }
    }
    @State private var playbackRecovery: SourceRecovery?

    func body(content: Content) -> some View {
        content
        .sheet(item: $player.nextPicker) { plan in
            AnyView(StreamListView(item: plan.item, video: plan.video, onClose: { player.nextPicker = nil },
                           initialStartFromBeginning: true, choosingReplacement: true))
        }
        .sheet(item: $player.resumePicker) { attempt in
            let request = attempt.context
            AnyView(StreamListView(item: request.item, video: request.video, onClose: { player.resumePicker = nil },
                initialStartFromBeginning: request.startOver, choosingReplacement: true,
                replacementPosition: request.position, resumeRepair: attempt))
        }
        .sheet(item: $playbackRecovery) { recovery in
            let identity = recovery.identity
            AnyView(StreamListView(item: MediaItem(id: identity.itemID, type: identity.mediaType,
                name: identity.title, poster: identity.poster),
                video: identity.season.flatMap { season in
                    identity.episode.map { Video(id: "\(identity.itemID):\(season):\($0)", season: season, episode: $0) }
                }, onClose: { playbackRecovery = nil }, initialStartFromBeginning: false, choosingReplacement: true, replacementPosition: recovery.position,
                originalLanguage: identity.originalLanguage))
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
        .onChange(of: profileID) { _, _ in
            playbackRecovery = nil
        }
    }
}

/// Changes to keyboard focus concern only the visible page. Likewise, a
/// switch between two other pages leaves every input of this pane identical.
struct ShellPaneVisibility: Equatable {
    let selected: Bool
    let active: Bool
    let offset: CGFloat
    private let reduceMotion: Bool

    init(selected: Bool, keyboard: Bool, reduceMotion: Bool) {
        self.selected = selected
        self.reduceMotion = reduceMotion
        active = selected && keyboard
        offset = selected || reduceMotion ? 0 : 8
    }

    func apply(to transaction: inout Transaction) {
        // Clear inherited page movement. Reduced controls may still opt into
        // short fades. Hidden panes and continuous input suppress both.
        if !active || transaction.isContinuous || reduceMotion { transaction.animation = nil }
        if !active || transaction.isContinuous { transaction.disablesAnimations = true }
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
            .disabled(!selected)
            .onPreferenceChange(NuvioDestinationKey.self) { [profile, item = screen.item] expanded in
                profile.expand(expanded, on: item)
            }
            .onPreferenceChange(ArtContextPreferenceKey.self) { [profile, item = screen.item] value in
                profile.setArt(value, for: item)
            }
            .transformPreference(AmbientArtKey.self) { if !selected { $0 = nil } }
            .transformPreference(NuvioControllerContextKey.self) { [visibility] value in
                if !visibility.active { value = [] }
            }
            .opacity(selected ? 1 : 0)
            .offset(y: Theme.isNuvio ? 0 : visibility.offset)
            .allowsHitTesting(selected)
            .accessibilityHidden(!selected)
            .environment(\.artworkIsVisible, selected)
            .environment(\.screenIsActive, visibility.active)
            .modifier(BrowseContentLifetime(selected: selected))
            .transaction { [visibility] transaction in visibility.apply(to: &transaction) }
            .transition(.identity)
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
// The caption and plate fit inside a fixed slot. Each icon keeps its centre
// and size when the pointer or keyboard focus crosses a neighbouring item.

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
    /// Each tab's centre in the rail, for the current selection marker.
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
        GlassEffectContainer(spacing: 0) { VStack(spacing: 0) {
            FastioMark(size: 20)
                .frame(width: 30, height: 30)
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
                 isFocused: focused == tab, focus: $focused) {
            tab.activate(searchFocus: .shared) { selection = $0 }
        }
        .onKeyPress(.upArrow) { moveRailFocus(from: tab, step: -1) }
        .onKeyPress(.downArrow) { moveRailFocus(from: tab, step: 1) }
        .onHover { inside in
            if inside { pointed = tab } else if pointed == tab { pointed = nil }
        }
        .preheatTarget(id: "tab/" + tab.rawValue, destination: .navigation(tab))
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
    let focus: FocusState<AppTab?>.Binding
    let action: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast

    /// One short word fits the tile; the tooltip and VoiceOver say it in full.
    private var caption: String { tab == .party ? "Party" : tab.title }
    private var foreground: Color {
        isActive ? Theme.canvas : (isRaised || contrast == .increased ? Theme.ink : Theme.ink.opacity(0.82))
    }

    var body: some View {
        Button(action: action) {
            let size = isRaised ? CGSize(width: RailMetrics.tile.width, height: min(slot, RailMetrics.tile.height))
                                : CGSize(width: RailMetrics.disc, height: RailMetrics.disc)
            let shape = RoundedRectangle(cornerRadius: isRaised ? 18 : RailMetrics.disc / 2, style: .continuous)
            icon
                .frame(width: 24, height: 22)
                .frame(width: size.width, height: size.height)
                .overlay(alignment: .bottom) {
                    if isRaised {
                        Text(caption)
                            .jbs(slot < 49 ? 10 : 11, .semibold)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.bottom, max(0, (size.height - 48) / 2))
                            .transition(.identity)
                            .allowsHitTesting(false)
                    }
                }
                .foregroundStyle(foreground)
                .modifier(RailPlate(shape: shape, isActive: isActive))
                .overlay {
                    if isFocused {
                        shape.strokeBorder(isActive ? Theme.canvas : Theme.ink, lineWidth: contrast == .increased ? 3 : 2)
                            .allowsHitTesting(false)
                    }
                }
                // The whole slot takes the pointer even while the plate changes.
                .frame(width: RailMetrics.width, height: slot)
                .contentShape(Rectangle())
        }
        .buttonStyle(FPressStyle())
        .focused(focus, equals: tab)
        .onKeyPress(.return) { action(); return .handled }
        .focusEffectDisabled()
        .animation(nil, value: isRaised)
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

/// Glass is passive. The shared press style owns the only scale change.
private struct RailPlate: ViewModifier {
    let shape: RoundedRectangle
    let isActive: Bool
    @Environment(\.motionPolicy) private var motion

    func body(content: Content) -> some View {
        if isActive {
            content.background(Theme.ink, in: shape)
        } else if motion.opaqueSurfaces {
            content.background(Theme.raised2, in: shape)
                .overlay {
                    if motion.increaseContrast {
                        shape.strokeBorder(Theme.ink2, lineWidth: 1).allowsHitTesting(false)
                    }
                }
        } else {
            content.glassEffect(.regular, in: shape)
        }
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
                .fPressFeedback(configuration.isPressed)
                .onHover { if hovering != $0 { hovering = $0 } }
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
