import AppKit
import SwiftUI

/// The player's subtitle, audio and speed menu. A glass shape starts exactly
/// on the dock button that opened it and springs open into the panel. The
/// rows stay in place and are revealed as the glass grows over them. Closing
/// runs the same way back into the button.
struct PlayerMenuView: View {
    @ObservedObject var model: PlayerMenuModel
    /// Bitmap captures cannot composite system glass; exercise the same opaque
    /// surface used by Reduce Transparency without changing system preferences.
    var opaqueBackground = false
    @FocusState private var focusedTab: PlayerMenuTab?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    static let pad: CGFloat = 10
    static let tabHeight: CGFloat = 42
    static let rowHeight: CGFloat = 44
    static let footerRowHeight: CGFloat = 38
    static let footerHeight: CGFloat = 10 + 3 * footerRowHeight

    var body: some View {
        GeometryReader { proxy in
            if let payload = model.payload {
                let size = proxy.size
                let panel = panelRect(payload, in: size)
                let button = buttonRect(payload, in: size)
                let shape = reduceMotion || model.expanded ? panel : button
                // Reduce Motion keeps the full panel stationary and fades it.
                let radius: CGFloat = reduceMotion || model.expanded ? 26 : button.height / 2
                ZStack(alignment: .topLeading) {
                    // A click anywhere else folds the menu away.
                    Color.black.opacity(0.001)
                        .contentShape(Rectangle())
                        .onTapGesture { model.close() }
                    glass(radius)
                        .frame(width: shape.width, height: shape.height)
                        .offset(x: shape.minX, y: shape.minY)
                        .opacity(model.expanded ? 1 : 0)
                    content(payload, panel: panel, size: size)
                        .frame(width: panel.width, height: panel.height, alignment: .top)
                        .opacity(model.contentVisible ? 1 : 0)
                        .blur(radius: reduceMotion || model.contentVisible ? 0 : 6)
                        .mask(alignment: .topLeading) {
                            RoundedRectangle(cornerRadius: radius, style: .continuous)
                                .frame(width: shape.width, height: shape.height)
                                .offset(x: shape.minX - panel.minX, y: shape.minY - panel.minY)
                        }
                        .offset(x: panel.minX, y: panel.minY)
                }
                .frame(width: size.width, height: size.height, alignment: .topLeading)
            }
        }
        .onExitCommand { model.close() }
    }

    @ViewBuilder
    private func glass(_ radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if reduceTransparency || opaqueBackground {
            shape.fill(Theme.canvas.opacity(0.95))
        } else {
            Color.clear
                .glassEffect(.regular.tint(Theme.canvas.opacity(0.35)), in: shape)
        }
    }

    // MARK: Geometry

    /// About six tracks show at once; longer lists scroll.
    private func rowsHeight(limit: CGFloat) -> CGFloat {
        let rows = CGFloat(model.entries.count) * (Self.rowHeight + 2)
        return max(Self.rowHeight, min(rows, (Self.rowHeight + 2) * 6.5, limit))
    }

    /// The panel's bottom-right corner sits just above the dock's button
    /// row; it never grows over the dock or past the top of the video.
    private func panelRect(_ payload: PlayerMenuPayload, in size: CGSize) -> CGRect {
        let width = min(model.tab == .speed ? 176.0 : 360.0, max(0, size.width - 16))
        let tabs = model.tab == .speed ? 0 : Self.tabHeight
        let footer = footerHeight
        let right = min(size.width - 8, max(width + 8, payload.right * size.width))
        let bottom = min(size.height - 8, max(120, payload.bottom * size.height))
        let chrome = Self.pad * 2 + tabs + footer
        let rows = rowsHeight(limit: max(Self.rowHeight, bottom - 16 - chrome))
        let height = min(chrome + rows, bottom - 16)
        return CGRect(x: right - width, y: bottom - height, width: width, height: height)
    }

    /// The button's hover pill: the script draws it 7/46 of the row in from
    /// the top and bottom.
    private func buttonRect(_ payload: PlayerMenuPayload, in size: CGSize) -> CGRect {
        guard payload.origin.count == 4 else {
            return CGRect(x: payload.right * size.width - 44, y: payload.bottom * size.height + 20,
                          width: 44, height: 30)
        }
        let rect = CGRect(x: payload.origin[0] * size.width, y: payload.origin[1] * size.height,
                          width: payload.origin[2] * size.width, height: payload.origin[3] * size.height)
        return rect.insetBy(dx: 0, dy: rect.height * 7 / 46)
    }

    // MARK: Content

    private func content(_ payload: PlayerMenuPayload, panel: CGRect, size: CGSize) -> some View {
        VStack(spacing: 0) {
            if model.tab != .speed { tabs }
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        ForEach(Array(model.entries.enumerated()), id: \.offset) { index, entry in
                            PlayerMenuRow(entry: entry) { model.select(entry) }
                                .id(index)
                        }
                    }
                }
                .scrollIndicators(.automatic)
                .task(id: model.tab) {
                    if let index = model.entries.firstIndex(where: \.selected) {
                        proxy.scrollTo(index, anchor: .center)
                    }
                }
            }
            .frame(height: max(0, panel.height - Self.pad * 2
                - (model.tab == .speed ? 0 : Self.tabHeight)
                - footerHeight))
            if model.tab == .sub || model.tab == .secondary { footer(payload) }
        }
        .padding(Self.pad)
    }

    private var tabs: some View {
        HStack(spacing: 3) {
            tab("Subtitles", .sub)
            if model.payload?.secondaryID != nil { tab("Second subtitles", .secondary) }
            tab("Audio", .audio)
        }
        .padding(3)
        .frame(height: 38)
        .background(Theme.fill, in: Capsule())
        .padding(.bottom, Self.tabHeight - 38)
    }

    private func tab(_ title: String, _ value: PlayerMenuTab) -> some View {
        let on = model.tab == value
        return Button { model.switchTab(value) } label: {
            Text(title)
                .font(FFont.caption.weight(.semibold))
                .foregroundStyle(on ? Theme.canvas : Theme.ink2)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    if on {
                        Capsule().fill(Theme.ink)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focused($focusedTab, equals: value).focusEffectDisabled()
        .fFocusRing(Capsule(), isFocused: focusedTab == value)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var footerHeight: CGFloat {
        switch model.tab {
        case .sub: return Self.footerHeight
        case .secondary: return 10 + 2 * Self.footerRowHeight
        default: return 0
        }
    }

    private func footer(_ payload: PlayerMenuPayload) -> some View {
        let sizes: [Double] = [0.8, 1.0, 1.25]
        let sizeIndex = sizes.firstIndex { abs(payload.scale - $0) < 0.05 }
        let delay = model.tab == .secondary ? payload.secondaryDelay ?? 0 : payload.delay
        return VStack(spacing: 0) {
            if model.tab == .secondary {
                footerRow("Position") {
                    ForEach([0, 50, 100], id: \.self) { value in
                        PlayerMenuChip(title: value == 0 ? "Top" : value == 50 ? "Middle" : "Bottom",
                                       on: payload.secondaryPosition == Double(value)) {
                            model.setSecondaryPosition(Double(value))
                        }
                    }
                }
            } else {
                footerRow("Size") {
                    ForEach(0..<3, id: \.self) { index in
                        PlayerMenuChip(title: ["S", "M", "L"][index], on: sizeIndex == index, accessibilityTitle: ["Small subtitles", "Medium subtitles", "Large subtitles"][index]) {
                            model.setScale(sizes[index])
                        }
                    }
                }
                footerRow("Style") {
                    PlayerMenuChip(title: "Shadow", on: !payload.boxed) { model.setBoxed(false) }
                    PlayerMenuChip(title: "Box", on: payload.boxed) { model.setBoxed(true) }
                }
            }
            footerRow("Sync") {
                PlayerMenuChip(title: "−", on: false, accessibilityTitle: "Show subtitles 0.1 seconds earlier") { model.nudgeDelay(-0.1) }
                Text(String(format: "%+.1f s", delay))
                    .font(FFont.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(Theme.ink)
                    .frame(minWidth: 56)
                    .accessibilityLabel("Subtitle delay")
                    .accessibilityValue(String(format: "%+.1f seconds", delay))
                PlayerMenuChip(title: "+", on: false, accessibilityTitle: "Show subtitles 0.1 seconds later") { model.nudgeDelay(0.1) }
            }
        }
        .disabled(model.tab == .secondary && payload.secondaryID == "no")
        .padding(.top, 10)
    }

    private func footerRow<Controls: View>(
        _ label: String, @ViewBuilder controls: () -> Controls
    ) -> some View {
        HStack(spacing: 4) {
            Text(label).font(FFont.caption).foregroundStyle(Theme.ink2)
            Spacer(minLength: 8)
            controls()
        }
        .padding(.horizontal, 8)
        .frame(height: Self.footerRowHeight)
    }
}

/// Track names keep a full accessible label even when their visual copy truncates.
private struct PlayerMenuRow: View {
    let entry: PlayerMenuPayload.Entry
    let action: () -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark")
                    .font(FFont.caption.weight(.bold))
                    .opacity(entry.selected ? 1 : 0)
                    .frame(width: 14)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name).font(FFont.body.weight(.semibold)).lineLimit(1)
                    if let meta = entry.meta, !meta.isEmpty {
                        Text(meta).font(FFont.caption).lineLimit(1)
                            .foregroundStyle(entry.selected ? Theme.canvas.opacity(0.7) : Theme.ink3)
                    }
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(entry.selected ? Theme.canvas : entry.id == nil ? Theme.ink3 : Theme.ink)
            .padding(.horizontal, 12)
            .frame(height: PlayerMenuView.rowHeight)
            .background(entry.selected ? Theme.ink : hovering ? Theme.fill : .clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(entry.id == nil)
        .focused($focused).focusEffectDisabled()
        .fFocusRing(Capsule(), isFocused: focused)
        .padding(.bottom, 2)
        .onHover { hovering = $0 }
        .fMotion(Motion.tap, value: hovering)
        .accessibilityLabel([entry.name, entry.meta].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(entry.selected ? .isSelected : [])
        .help([entry.name, entry.meta].compactMap { $0 }.joined(separator: " · "))
    }
}

private struct PlayerMenuChip: View {
    let title: String
    let on: Bool
    var accessibilityTitle: String? = nil
    let action: () -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(FFont.caption.weight(.semibold))
                .foregroundStyle(on ? Theme.canvas : Theme.ink2)
                .padding(.horizontal, 12)
                .frame(minWidth: 32, minHeight: 32)
                .background(on ? Theme.ink : hovering ? Theme.fill2 : Theme.fill, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focused($focused).focusEffectDisabled()
        .fFocusRing(Capsule(), isFocused: focused)
        .onHover { hovering = $0 }
        .fMotion(Motion.tap, value: on)
        .fMotion(Motion.tap, value: hovering)
        .accessibilityLabel(accessibilityTitle ?? title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Hosts the dock and the menu over the video. It takes clicks only on the
/// dock and on an open menu; every other click reaches the player.
final class PlayerMenuHost: NSHostingView<AnyView> {
    /// Point in the host's top-left space.
    var accepts: @MainActor (CGPoint) -> Bool = { _ in false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        let topLeft = CGPoint(x: local.x, y: isFlipped ? local.y : bounds.height - local.y)
        guard accepts(topLeft) else { return nil }
        return super.hitTest(point)
    }
}
