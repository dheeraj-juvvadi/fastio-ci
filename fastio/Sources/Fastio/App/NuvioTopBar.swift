// Nuvio Desktop 0.1.44-beta. DesktopNavigationBar.kt and core/ui/jelly.
// SwiftUI adaptation by Fastio, 2026-12-21. See Notices/NuvioDesktop.
import SwiftUI

/// A single continuous scrub target over four keyboard-accessible buttons.
/// The mask follows the pointer directly and snaps to a slot on release.
struct NuvioTopBar: View {
    let tab: AppTab
    let metrics: NuvioNavigationMetrics
    let profile: Profile?
    let glow: Bool
    let scrolled: Bool
    @Binding var profiles: Bool
    @FocusState.Binding var focused: AppTab?
    let select: (AppTab) -> Void
    @Environment(\.motionPolicy) private var motion
    @Environment(\.layoutDirection) private var direction
    @State private var hovered = false
    @GestureState private var drag: DragGesture.Value?

    private var icon: CGFloat { metrics.width < 800 ? 26 : metrics.width > 1600 ? 30 : 28 }
    private var highlighted: Bool { hovered || drag != nil || profiles || (focused != nil && NuvioInputState.shared.keyboard) }
    private var frosted: Bool { highlighted || scrolled }
    private var expanded: Bool {
        metrics.showTopLabels(tab: tab, hover: highlighted, scrolled: scrolled, hero: Settings.shared.home.showHero)
    }

    private var width: CGFloat {
        min(max(0, metrics.width - 40) / 4, icon + 20 + (expanded ? 64 : 0))
    }

    static func position(x: CGFloat, width: CGFloat, rtl: Bool) -> CGFloat {
        guard width.isFinite, width > 0, x.isFinite else { return 0 }
        let index = min(3, max(0, (x - 4) / width - 0.5))
        return rtl ? 3 - index : index
    }

    private var selected: CGFloat {
        if let drag {
            let index = Self.position(x: drag.location.x, width: width, rtl: direction == .rightToLeft)
            return motion.allowsMotion ? index : index.rounded()
        }
        return CGFloat(NuvioNavigationMetrics.tabs.firstIndex(of: tab) ?? 0)
    }

    private var indicator: some View {
        let x = selected * width + 4
        return Capsule()
            .frame(width: width, height: icon + 12)
            .offset(x: direction == .rightToLeft ? -x : x)
            .animation(nil, value: selected)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        let size = CGSize(width: width * 4 + 8, height: icon + 20)
        return ZStack {
            base
            if glow, let drag, motion.allowsMotion, !motion.opaqueSurfaces {
                RadialGradient(colors: [Theme.accent.opacity(0.15), Theme.accent.opacity(0.0645), .clear],
                    center: UnitPoint(x: drag.location.x / size.width, y: drag.location.y / size.height),
                    startRadius: 0, endRadius: 300)
            }
            row(active: false)
            if NuvioNavigationMetrics.tabs.contains(tab) || drag != nil {
                ZStack {
                    if motion.increaseContrast { Theme.ink }
                    else { Theme.accent.opacity(0.15) }
                    row(active: true)
                }
                .mask { indicator }
            }
            targets
        }
        .frame(width: size.width, height: size.height)
        .clipShape(Capsule())
        .contentShape(Capsule())
        .onHomeHover { inside in if hovered != inside { hovered = inside } }
        .simultaneousGesture(scrub)
        .animation(nil, value: expanded)
        .scaleEffect(metrics.scale, anchor: .top)
        .frame(height: size.height * metrics.scale)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Navigation")
    }

    private var base: some View {
        ZStack {
            if motion.opaqueSurfaces { Theme.surface }
            else {
                if frosted { Capsule().fill(.ultraThinMaterial) }
                (frosted ? Color(hex: "1C1C1E").opacity(0.30) : Color(hex: "0F0F11").opacity(0.20))
                LinearGradient(colors: [.white.opacity(0.14), .white.opacity(0.03), .clear],
                               startPoint: .top, endPoint: .bottom).opacity(frosted ? 1 : 0)
            }
        }
    }

    private func row(active: Bool) -> some View {
        let ink = motion.increaseContrast ? (active ? Theme.canvas : Theme.ink) : (active ? Theme.ink : Theme.ink3)
        return HStack(spacing: 0) {
            ForEach(NuvioNavigationMetrics.tabs) { item in
                HStack(spacing: expanded ? 6 : 0) {
                    if item == .settings, profile != nil {
                        Color.clear.frame(width: icon, height: icon)
                    } else {
                        NuvioTabGlyph(tab: item)
                            .fill(ink, style: FillStyle(eoFill: true))
                            .frame(width: icon, height: icon)
                    }
                    if expanded {
                        Text(NuvioText.string(item.title)).font(NuvioDesktop.font(14))
                            .foregroundStyle(ink)
                            .lineLimit(1).minimumScaleFactor(0.8).transition(.opacity)
                    }
                }
                .frame(width: width, height: icon + 12)
            }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }

    private var targets: some View {
        HStack(spacing: 0) {
            ForEach(NuvioNavigationMetrics.tabs) { item in
                Button { select(item) } label: {
                    HStack(spacing: expanded ? 6 : 0) {
                        if item == .settings, let profile {
                            NuvioNavigationAvatar(profile: profile, size: icon, selected: tab == .settings)
                            if expanded { Text(NuvioText.string(item.title)).font(NuvioDesktop.font(14)).hidden() }
                        }
                    }
                    .frame(width: width, height: icon + 12)
                    .contentShape(Capsule())
                }
                .buttonStyle(NuvioNavigationFeedback(radius: (icon + 12) / 2))
                .focused($focused, equals: item).focusEffectDisabled()
                .fFocusRing(Capsule(), isFocused: focused == item)
                .accessibilityLabel(NuvioText.string(item.title))
                .accessibilityAddTraits(tab == item ? .isSelected : [])
                .accessibilityIdentifier("nuvio-top-" + item.rawValue)
                .onKeyPress(.leftArrow) {
                    focused = NuvioNavigationMetrics.adjacent(to: item, by: direction == .rightToLeft ? 1 : -1)
                    return .handled
                }
                .onKeyPress(.rightArrow) {
                    focused = NuvioNavigationMetrics.adjacent(to: item, by: direction == .rightToLeft ? -1 : 1)
                    return .handled
                }
                .onLongPressGesture {
                    if item == .settings { profiles.toggle() }
                }
            }
        }
    }

    private var scrub: some Gesture {
        DragGesture(minimumDistance: 4)
            .updating($drag) { value, state, transaction in
                transaction.animation = nil
                transaction.disablesAnimations = true
                state = value
            }
            .onEnded { value in
                guard motion.active, value.location.x.isFinite, width.isFinite, width > 0 else { return }
                let index = Int(Self.position(x: value.location.x, width: width, rtl: direction == .rightToLeft).rounded())
                select(NuvioNavigationMetrics.tabs[index])
            }
    }
}
