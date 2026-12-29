// Nuvio Desktop 0.1.44-beta, GPL-3.0. SwiftUI adaptation by Fastio, 2026-12-21.
// AppShellComponents.kt, MainTabsDestination.kt and ProfileSwitcherTab.kt.
// See fastio/Notices/NuvioDesktop.
import SwiftUI

struct NuvioNavigationMetrics: Equatable {
    static let tabs: [AppTab] = [.home, .search, .library, .settings]
    static let extras: [AppTab] = [.movies, .series, .liveTV, .downloads, .party, .stats]
    static let profileWidth: CGFloat = 156
    let scale: CGFloat
    let width: CGFloat
    let top: Bool
    let style: NavBarStyle

    init(size: CGSize, layout: DesktopNavigationLayout, style: NavBarStyle) {
        scale = NuvioDesktop.scale(width: size.width, height: size.height)
        width = size.width / scale
        top = layout == .topBar || width < 768
        self.style = style
    }

    var leading: CGFloat { top ? 0 : (style == .expanded ? 192 : 68) * scale }

    static func adjacent(to tab: AppTab, by step: Int) -> AppTab {
        let index = tabs.firstIndex(of: tab) ?? 0
        return tabs[(index + step % tabs.count + tabs.count) % tabs.count]
    }

    /// The profile button occupies slot zero. Up and Down wrap at either
    /// end, so held directions always have a distinct next target.
    static func sidebarTarget(from tab: AppTab?, by step: Int) -> AppTab? {
        let count = tabs.count + 1
        let current = tab.flatMap { tabs.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        let next = (current + step % count + count) % count
        return next == 0 ? nil : tabs[next - 1]
    }

    func expanded(hover: Bool, profiles: Bool) -> Bool {
        switch style {
        case .expanded: true
        case .compact: profiles
        default: hover || profiles
        }
    }

    static func columnOffset(height: CGFloat, profiles: Int) -> CGFloat {
        guard profiles > 0, height.isFinite else { return 0 }
        // The list and the inline PIN prompt share this space. Reserve the
        // header and four keypad rows before a locked profile is selected.
        let slots = max(5, profiles)
        let room = max(0, (height - 56 * CGFloat(tabs.count)) / 2)
        let stack = 18 + 56 + 6 + 44 * CGFloat(slots) + 4 * CGFloat(slots - 1) + 12
        return min(room, max(0, stack - room))
    }

    func showTopLabels(tab: AppTab, hover: Bool, scrolled: Bool, hero: Bool) -> Bool {
        switch style {
        case .expanded: true
        case .compact: false
        default: hover || tab != .home || (!hero && !scrolled)
        }
    }
}

/// Coarse threshold crossings keep the shell out of the per-frame scroll path.
@Observable @MainActor
final class NuvioNavigationScroll {
    private var home = false
    private var settings = false

    func update(_ tab: AppTab, moved: Bool) {
        if tab == .home, home != moved { home = moved }
        if tab == .settings, settings != moved { settings = moved }
    }

    func scrolled(_ tab: AppTab) -> Bool {
        (tab == .home && home) || (tab == .settings && settings)
    }
}

extension EnvironmentValues {
    @Entry var nuvioNavigationScroll: NuvioNavigationScroll? = nil
    @Entry var nuvioTopNavigation = false
    /// Physical points per Desktop dp. Nil keeps the original Fastio layout.
    @Entry var nuvioDesktopScale: CGFloat? = nil
}

struct NuvioNavigation: View {
    let tab: AppTab
    let metrics: NuvioNavigationMetrics
    let profile: Profile?
    let glow: Bool
    let select: (AppTab) -> Void
    let manage: () -> Void
    let account: () -> Void

    @State private var profiles = false
    @State private var hovered = false
    @FocusState private var focus: AppTab?
    @FocusState private var avatarFocused: Bool
    @Environment(\.railForcedTab) private var forcedTab
    @Environment(\.motionPolicy) private var motion
    @Environment(\.nuvioNavigationScroll) private var scroll

    private var expanded: Bool {
        let keyboardFocus = (focus != nil || avatarFocused) && NuvioInputState.shared.keyboard
        return metrics.expanded(hover: hovered || forcedTab != nil, profiles: profiles || keyboardFocus)
    }

    private var profileCount: Int {
        guard profiles else { return 0 }
        let count = Settings.shared.profiles.count
        return min(Profile.maxProfiles, count + 1)
    }

    var body: some View {
        ZStack(alignment: metrics.top ? .top : .leading) {
            if profiles {
                Color.clear.contentShape(Rectangle())
                    .onTapGesture { profiles = false }
                    .accessibilityHidden(true)
            }
            if metrics.top {
                VStack(spacing: 8) {
                    NuvioTopBar(tab: tab, metrics: metrics, profile: profile, glow: glow,
                                scrolled: scroll?.scrolled(tab) ?? false, profiles: $profiles,
                                focused: $focus, select: choose)
                        .contextMenu { extraActions }
                    if profiles {
                        profileStack
                            .padding(12).background(Theme.surface, in: RoundedRectangle(cornerRadius: 24))
                            .transition(.opacity)
                    }
                }
                .padding(.top, 10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                sidebar
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: metrics.top ? .top : .leading)
        .background { shortcuts }
        .nuvioControllerContext(profiles ? .modal : (focus != nil || avatarFocused ? .navigation : []))
        .onKeyPress(.escape) {
            // The profile stack handles Escape, including PIN → choices.
            guard !profiles else { return .ignored }
            guard focus != nil || avatarFocused else { return .ignored }
            focus = nil
            avatarFocused = false
            return .handled
        }
        .onChange(of: tab) { _, _ in if profiles { profiles = false } }
        .onChange(of: metrics.top) { _, _ in
            if profiles { profiles = false }
            if hovered { hovered = false }
        }
    }

    private var shortcuts: some View {
        HStack(spacing: 0) {
            Button("") { changeTab(-1) }.keyboardShortcut(.tab, modifiers: [.control, .shift])
            Button("") { changeTab(1) }.keyboardShortcut(.tab, modifiers: .control)
            Button("", action: focusNavigation).keyboardShortcut("b", modifiers: .command)
            Button("", action: focusNavigation).keyboardShortcut("b", modifiers: .control)
        }
        .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
    }

    private func focusNavigation() {
        ControllerNavigation.navigationShortcut()
        if profiles { profiles = false }
        focus = NuvioNavigationMetrics.tabs.contains(tab) ? tab : .home
    }

    private func changeTab(_ offset: Int) {
        ControllerNavigation.navigationShortcut()
        let next = NuvioNavigationMetrics.adjacent(to: tab, by: offset)
        if focus != nil { focus = next }
        choose(next)
    }

    private var sidebar: some View {
        let expanded = expanded
        let scale = metrics.scale
        let width: CGFloat = expanded ? 192 : 68
        let background: Double = motion.opaqueSurfaces || tab != .home || (expanded && metrics.style != .expanded) ? 1 : 0
        let count = profileCount
        return GeometryReader { proxy in
            let height = proxy.size.height / scale
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    ForEach(NuvioNavigationMetrics.tabs) { item in navigationButton(item, expanded: expanded) }
                }
                .offset(y: NuvioNavigationMetrics.columnOffset(height: height, profiles: count))
                .animation(nil, value: count)
                .frame(height: height, alignment: .center)
                VStack(alignment: .leading, spacing: 6) {
                    profileButton(expanded: expanded)
                    if profiles { profileStack.padding(.leading, 18).transition(.opacity) }
                }
                .padding(.top, 18)
            }
            .frame(width: 192, height: height, alignment: .topLeading)
            .frame(width: width, height: height, alignment: .leading)
            .background(Theme.canvas.opacity(background))
            .clipped()
            .contentShape(Rectangle())
            .onHomeHover { inside in if hovered != inside { hovered = inside } }
            .contextMenu { extraActions }
            .animation(nil, value: expanded)
            .scaleEffect(scale, anchor: .topLeading)
            .background { WindowLayoutMarker(name: "rail") }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Navigation")
        }
        .frame(width: width * scale)
    }

    private func profileButton(expanded: Bool) -> some View {
        Button { profiles.toggle() } label: {
            HStack(spacing: 10) {
                Group {
                    if let profile { NuvioNavigationAvatar(profile: profile, size: 32) }
                    else { Image(systemName: "person.crop.circle").font(.system(size: 27)) }
                }
                .frame(width: 38, height: 38)
                label(profile?.name ?? "Profile", expanded: expanded, color: Theme.ink)
            }
            .padding(.leading, 9)
            .frame(width: expanded ? 180 : 56, height: 48, alignment: .leading)
            .clipped().contentShape(Rectangle())
        }
        .buttonStyle(NuvioNavigationFeedback()).focusEffectDisabled().focused($avatarFocused)
        .fFocusRing(RoundedRectangle(cornerRadius: 16, style: .circular), isFocused: avatarFocused)
        .onKeyPress(.upArrow) { move(from: nil, by: -1) }
        .onKeyPress(.downArrow) { move(from: nil, by: 1) }
        .frame(width: expanded ? 192 : 68, height: 56)
        .accessibilityLabel("Switch profile, " + (profile?.name ?? "Profile"))
        .accessibilityIdentifier("nuvio-sidebar-profile")
    }

    private func navigationButton(_ item: AppTab, expanded: Bool) -> some View {
        let selected = item == tab
        let focused = focus == item
        let shape = RoundedRectangle(cornerRadius: 16, style: .circular)
        return Button { choose(item) } label: {
            HStack(spacing: 10) {
                NuvioTabGlyph(tab: item)
                    .fill(selected ? Theme.palette.onSecondary : (motion.increaseContrast ? Theme.ink : Theme.ink3),
                          style: FillStyle(eoFill: true))
                    .frame(width: 24, height: 24)
                    .frame(width: 38, height: 38)
                    .background(selected ? Theme.accent : Color.clear, in: RoundedRectangle(cornerRadius: 14, style: .circular))
                label(NuvioText.string(item.title), expanded: expanded, color: selected ? Theme.ink : Theme.ink3)
            }
            .padding(.leading, 9)
            .frame(width: expanded ? 180 : 56, height: 48, alignment: .leading)
            .clipped().contentShape(shape)
        }
        .buttonStyle(NuvioNavigationFeedback(selected: selected))
        .focused($focus, equals: item)
        .focusEffectDisabled()
        .fFocusRing(shape, isFocused: focused)
        .frame(width: expanded ? 192 : 68, height: 56)
        .accessibilityLabel(NuvioText.string(item.title))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("nuvio-sidebar-" + item.rawValue)
        .onKeyPress(.upArrow) { move(from: item, by: -1) }
        .onKeyPress(.downArrow) { move(from: item, by: 1) }
    }

    private func label(_ title: String, expanded: Bool, color: Color) -> some View {
        Text(title).font(NuvioDesktop.font(16, .semibold)).foregroundStyle(motion.increaseContrast ? Theme.ink : color)
            .lineLimit(1).frame(width: 118, alignment: .leading)
            .opacity(expanded ? 1 : 0)
            .animation(motion.fade(expanded ? 0.1 : 0.07), value: expanded)
    }

    private var profileStack: some View {
        NuvioRailProfileStack(dismiss: { profiles = false }, add: { profiles = false; manage() })
            .frame(width: NuvioNavigationMetrics.profileWidth)
    }

    @ViewBuilder private var extraActions: some View {
        Button("Switch Profile") { profiles.toggle() }
        Button("Manage Profiles", action: manage)
        Button("Account", action: account)
        Divider()
        ForEach(NuvioNavigationMetrics.extras) { item in
            Button { choose(item) } label: { Label(item.title, systemImage: item.symbol) }
        }
    }

    private func choose(_ item: AppTab) {
        if profiles { profiles = false }
        item.activate(searchFocus: .shared, select: select)
    }

    private func move(from item: AppTab?, by offset: Int) -> KeyPress.Result {
        guard !profiles else { return .ignored }
        if let next = NuvioNavigationMetrics.sidebarTarget(from: item, by: offset) { focus = next }
        else { avatarFocused = true }
        return .handled
    }
}

/// Keep the rail's stroke independent of the large profile chooser. The
/// border belongs above the photo as well as above its initial fallback.
struct NuvioNavigationAvatar: View {
    let profile: Profile
    let size: CGFloat
    var selected = false
    private var color: Color { Color(hex: profile.avatarColorHex) }

    var body: some View {
        ZStack {
            Circle().fill(color.opacity(0.15))
            if let source = ProfileAssetURL.validated(profile.avatarURL ?? ""), let url = URL(string: source) {
                AsyncImage(url: url) { phase in
                    if let image = phase.image { image.resizable().scaledToFill() }
                    else { initial }
                }
            } else { initial }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay { Circle().strokeBorder(selected ? Theme.ink.opacity(0.8) : color.opacity(0.5), lineWidth: 1.5) }
        .accessibilityHidden(true)
    }

    @ViewBuilder private var initial: some View {
        if let letter = profile.name.first {
            Text(String(letter).uppercased()).font(NuvioDesktop.font(size * 0.45, .bold)).foregroundStyle(color)
        } else {
            Image(systemName: "person.fill").font(.system(size: size * 0.6)).foregroundStyle(color)
        }
    }
}

/// Press feedback stays inside the item's fixed slot.
struct NuvioNavigationFeedback: ButtonStyle {
    var selected = false
    var radius: CGFloat = 16
    @State private var hovering = false
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        let strong = contrast == .increased
        let opacity = configuration.isPressed ? (strong ? 0.28 : 0.14) : hovering ? (strong ? 0.16 : 0.08) : 0
        return configuration.label
            .overlay {
                let shape = RoundedRectangle(cornerRadius: radius, style: .circular)
                shape
                    .fill((selected ? Color.black : Color.white).opacity(opacity))
                    .allowsHitTesting(false)
                if strong && (hovering || configuration.isPressed) {
                    shape.strokeBorder(Theme.ink, lineWidth: 1.5).allowsHitTesting(false)
                }
            }
            .fPressFeedback(configuration.isPressed)
            .onHomeHover { if hovering != $0 { hovering = $0 } }
    }
}
