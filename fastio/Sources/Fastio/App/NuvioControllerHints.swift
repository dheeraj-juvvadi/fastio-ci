// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// ControllerHintToolbar.kt and ControllerNavigationHost.kt. See Notices/NuvioDesktop.
import SwiftUI

/// Combined by the current native window. Offscreen destinations contribute
/// no context, and a modal or an editor takes priority over its parent.
struct NuvioControllerContext: OptionSet, Sendable {
    let rawValue: UInt16
    static let navigation = Self(rawValue: 1 << 0)
    static let editing = Self(rawValue: 1 << 1)
    static let modal = Self(rawValue: 1 << 2)
    static let options = Self(rawValue: 1 << 3)
    static let detail = Self(rawValue: 1 << 4)
    static let settingsPage = Self(rawValue: 1 << 5)
    static let catalog = Self(rawValue: 1 << 6)
    static let profile = Self(rawValue: 1 << 7)
    static let pin = Self(rawValue: 1 << 8)
    static let seasons = Self(rawValue: 1 << 9)
}

struct NuvioControllerContextKey: PreferenceKey {
    static let defaultValue: NuvioControllerContext = []

    static func reduce(value: inout NuvioControllerContext, nextValue: () -> NuvioControllerContext) {
        value.formUnion(nextValue())
    }
}

extension View {
    func nuvioControllerContext(_ context: NuvioControllerContext) -> some View {
        preference(key: NuvioControllerContextKey.self, value: context)
    }
}

struct NuvioControllerHint: Equatable, Identifiable {
    enum Glyph: Hashable { case x, y, back, bumpers, menu }
    let id: Glyph
    let title: String

    init(_ glyph: Glyph, _ title: String) {
        self.id = glyph
        self.title = title
    }

    static func hints(for tab: AppTab, context: NuvioControllerContext) -> [Self] {
        if context.contains(.pin) { return [Self(.x, "Delete"), Self(.back, "Cancel")] }
        if context.contains(.modal) { return [Self(.back, "Close")] }
        if context.contains(.editing) { return [Self(.back, tab == .search ? "Home" : "Back")] }
        if context.contains(.navigation) { return [Self(.bumpers, "Tabs"), Self(.back, "Content")] }
        if context.contains(.profile) { return [Self(.back, "Back")] }
        var list: [Self] = []
        if context.contains(.options) { list.append(Self(.x, "Options")) }
        if context.contains(.detail) {
            if context.contains(.seasons) { list.append(Self(.bumpers, "Season")) }
            list.append(Self(.back, "Back"))
            return list
        }
        if context.contains(.catalog) {
            list.append(Self(.menu, "Navigation"))
            list.append(Self(.back, "Back"))
            return list
        }
        if tab != .settings { list.append(Self(.y, tab == .search ? "Focus Search" : "Search")) }
        list.append(Self(.bumpers, "Tabs"))
        list.append(Self(.menu, "Navigation"))
        if tab == .settings { list.append(Self(.back, context.contains(.settingsPage) ? "Back" : "Menu")) }
        if tab == .search { list.append(Self(.back, "Back")) }
        return list
    }
}

/// Xbox glyphs are only presented after gamepad input. Keyboard and pointer
/// users retain the same focusable controls without controller chrome.
struct NuvioControllerHints: View {
    let tab: AppTab
    let context: NuvioControllerContext
    let scale: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @ObservedObject private var appearance = AppearanceStore.shared

    private static let preview = SnapshotHarness.isActive &&
        ProcessInfo.processInfo.environment["FASTIO_SNAPSHOT_GAMEPAD"] == "1"

    var body: some View {
        let state = NuvioInputState.shared
        let visible = (state.controller || Self.preview) && appearance.settings.controllerInputEnabled
        ZStack {
            if visible {
                let context = state.nativeOptions ? self.context.union(.options) : self.context
                let hints = NuvioControllerHint.hints(for: tab, context: context)
                strip(hints)
                    .id(hints.map(\.id))
                    .transition(transition)
            }
        }
        .animation(NuvioDesktop.tween(visible ? 200 : 140, reduced: reduced), value: visible)
        .animation(NuvioDesktop.tween(150, reduced: reduced), value: context)
        .padding(.trailing, 24 * scale)
        .padding(.bottom, 20 * scale)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var transition: AnyTransition {
        if reduced { return .identity }
        let enter = AnyTransition.opacity.animation(NuvioDesktop.tween(180))
            .combined(with: .offset(y: 20 * scale).animation(NuvioDesktop.tween(200)))
        let exit = AnyTransition.opacity.animation(NuvioDesktop.tween(120))
            .combined(with: .offset(y: 20 * scale).animation(NuvioDesktop.tween(140)))
        return .asymmetric(insertion: enter, removal: exit)
    }

    private func strip(_ hints: [NuvioControllerHint]) -> some View {
        HStack(spacing: 14 * scale) {
            ForEach(hints) { hint in
                if hint.id != hints.first?.id {
                    Rectangle().fill(.white.opacity(0.12)).frame(width: scale, height: 14 * scale)
                }
                HStack(spacing: 6 * scale) {
                    glyph(hint.id)
                    Text(NuvioText.string(hint.title)).font(NuvioDesktop.font(12.5 * scale, .semibold))
                        .tracking(0.1 * scale).foregroundStyle(.white.opacity(0.92)).lineLimit(1)
                }
            }
        }
        .fixedSize()
        .padding(.horizontal, 14 * scale).padding(.vertical, 9 * scale)
        .background(Color(hex: "101012").opacity(opaque ? 1 : 0.68), in: RoundedRectangle(cornerRadius: 8 * scale))
    }

    @ViewBuilder private func glyph(_ key: NuvioControllerHint.Glyph) -> some View {
        switch key {
        case .x: face("X", color: Color(hex: "2899FF"))
        case .y: face("Y", color: Color(hex: "FFC800"))
        case .back: face("B", color: Color(hex: "FF3B30"))
        case .menu:
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 10 * scale, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 22 * scale, height: 22 * scale)
                .overlay { Circle().strokeBorder(.white, lineWidth: 1.75 * scale) }
        case .bumpers:
            HStack(spacing: 4 * scale) {
                bumper("LB")
                bumper("RB")
            }
        }
    }

    private func face(_ label: String, color: Color) -> some View {
        Text(label).font(NuvioDesktop.font(11 * scale, .bold))
            .foregroundStyle(color).frame(width: 22 * scale, height: 22 * scale)
            .overlay { Circle().strokeBorder(color, lineWidth: 1.75 * scale) }
    }

    private func bumper(_ label: String) -> some View {
        Text(label).font(NuvioDesktop.font(10 * scale, .bold)).foregroundStyle(.white)
            .frame(height: 20 * scale).padding(.horizontal, 6 * scale)
            .overlay {
                UnevenRoundedRectangle(topLeadingRadius: 7 * scale, bottomLeadingRadius: 4 * scale,
                                       bottomTrailingRadius: 4 * scale, topTrailingRadius: 7 * scale)
                    .strokeBorder(.white, lineWidth: 1.65 * scale)
            }
    }
}
