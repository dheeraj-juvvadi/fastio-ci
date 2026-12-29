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
    @State private var hoveredTab: PlayerMenuTab?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    static let pad: CGFloat = 8
    static let tabHeight: CGFloat = 46
    static let rowHeight: CGFloat = 44
    static let footerRowHeight: CGFloat = 38

    var body: some View {
        GeometryReader { proxy in
            if let payload = model.payload {
                let size = proxy.size
                let rows = model.rows
                let anchor = model.buttonFrame(in: size)
                let panel = Self.panelRect(payload, in: size, rowCount: rows.count, tab: model.tab,
                                           showsOutline: showsOutline, anchor: anchor)
                let button = anchor ?? buttonRect(payload, in: size)
                let shape = reduceMotion || model.expanded ? panel : button
                // Reduce Motion keeps the full panel stationary and fades it.
                let radius: CGFloat = reduceMotion || model.expanded ? 18 : button.height / 2
                ZStack(alignment: .topLeading) {
                    // A click anywhere else folds the menu away.
                    Color.black.opacity(0.001)
                        .contentShape(Rectangle())
                        .onTapGesture(coordinateSpace: .local) { model.tapOutside(at: $0) }
                    glass(radius)
                        .frame(width: shape.width, height: shape.height)
                        .offset(x: shape.minX, y: shape.minY)
                        .opacity(model.expanded ? 1 : 0)
                    content(payload, panel: panel, rows: rows)
                        .frame(width: panel.width, height: panel.height, alignment: .top)
                        .contentShape(Rectangle())
                        .allowsHitTesting(model.contentVisible && model.isPresented)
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
                .accessibilityAction(.escape) { model.close() }
            }
        }
        .onExitCommand { model.close() }
    }

    @ViewBuilder
    private func glass(_ radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if reduceTransparency || opaqueBackground {
            shape.fill(Theme.canvas).overlay(shape.strokeBorder(Theme.fill2, lineWidth: 1))
        } else {
            Color.clear
                .glassEffect(.regular.tint(Theme.canvas.opacity(0.72)), in: shape)
        }
    }

    // MARK: Geometry

    /// Nuvio has real native button frames. The classic OSC supplies its own
    /// anchor fractions. Both keep the last control above the seek surface.
    static func panelRect(_ payload: PlayerMenuPayload, in size: CGSize, rowCount: Int,
                          tab: PlayerMenuTab, showsOutline: Bool, anchor: CGRect?) -> CGRect {
        let width = min(tab == .speed ? 176.0 : 360.0, max(0, size.width - 16))
        let tabs = tab == .speed ? 0 : Self.tabHeight
        let desired = anchor.map { $0.midX + width / 2 } ?? (payload.right * size.width)
        let right = min(size.width - 8, max(width + 8, desired))
        let bottom = anchor == nil ? min(size.height - 8, max(120, payload.bottom * size.height))
            : max(0, NuvioPlayerMetrics(size).seekTarget.minY - 8)
        let chrome = Self.pad * 2 + tabs + footerHeight(for: tab, showsOutline: showsOutline)
        let rows = min(6.5, CGFloat(max(1, rowCount))) * Self.rowHeight
        let height = max(0, min(chrome + rows, bottom - 16))
        return CGRect(x: right - width, y: bottom - height, width: width, height: height)
    }

    /// The button's hover pill: the script draws it 7/52 of the row in from
    /// the top and bottom.
    private func buttonRect(_ payload: PlayerMenuPayload, in size: CGSize) -> CGRect {
        guard payload.origin.count == 4 else {
            return CGRect(x: payload.right * size.width - 44, y: payload.bottom * size.height + 20,
                          width: 44, height: 30)
        }
        let rect = CGRect(x: payload.origin[0] * size.width, y: payload.origin[1] * size.height,
                          width: payload.origin[2] * size.width, height: payload.origin[3] * size.height)
        return rect.insetBy(dx: 0, dy: rect.height * 7 / 52)
    }

    // MARK: Content

    private func content(_ payload: PlayerMenuPayload, panel: CGRect, rows: [PlayerMenuModel.Row]) -> some View {
        let tracks = model.tab != .speed
        let height = max(0, panel.height - Self.pad * 2 - (tracks ? Self.tabHeight : 0))
        // Pin timing controls in normal windows. At the minimum height the
        // entire list scrolls so no button gets clipped below the timeline.
        let pinFooter = height >= footerHeight + Self.rowHeight * 2
        return VStack(spacing: 0) {
            if tracks { tabs }
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(rows.indices, id: \.self) { index in
                            row(rows[index]).id(index)
                        }
                        if tracks && !pinFooter { footer(payload) }
                    }
                }
                .scrollIndicators(.automatic)
                .task(id: "\(payload.session)-\(model.tab.rawValue)-\(model.showsAllTracks)") {
                    guard !rows.isEmpty else { return }
                    if let index = rows.firstIndex(where: \.selected) {
                        proxy.scrollTo(index, anchor: .center)
                    } else {
                        proxy.scrollTo(0, anchor: .top)
                    }
                }
            }
            .frame(height: max(0, height - (pinFooter ? footerHeight : 0)))
            if tracks && pinFooter { footer(payload) }
        }
        .padding(Self.pad)
    }

    @ViewBuilder private func row(_ row: PlayerMenuModel.Row) -> some View {
        switch row {
        case .entry(let entry, let lastUsed):
            PlayerMenuRow(entry: entry, lastUsed: lastUsed) { model.select(entry) }
        case .more(let count):
            PlayerMenuLink(name: "More tracks", detail: String(count)) { model.showAllTracks(true) }
        case .second(let name):
            PlayerMenuLink(name: "Second subtitles", detail: name) { model.switchTab(.secondary) }
        case .back(let title):
            PlayerMenuLink(name: title, back: true) { model.switchTab(model.tab == .audio ? .audio : .sub) }
        }
    }

    private var tabs: some View {
        HStack(spacing: 2) {
            tab("Subtitles", .sub)
            tab("Audio", .audio)
        }
        .padding(4)
        .frame(height: 40)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 12))
        .padding(.bottom, Self.tabHeight - 40)
    }

    private func tab(_ title: String, _ value: PlayerMenuTab) -> some View {
        let on = model.tab == value || (value == .sub && model.tab == .secondary)
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Button { model.switchTab(value) } label: {
            Text(NuvioText.string(title))
                .font(.jbs(14, .semibold)).lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle(on && Theme.isNuvio ? Color.black : on ? Theme.ink : Theme.ink2)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(on ? Color.white.opacity(Theme.isNuvio ? 1 : 0.12)
                            : hoveredTab == value ? Theme.fill2 : .clear, in: shape)
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hoveredTab = value } else if hoveredTab == value { hoveredTab = nil }
        }
        .focused($focusedTab, equals: value).focusEffectDisabled()
        .fFocusRing(shape, isFocused: focusedTab == value)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var footerHeight: CGFloat {
        Self.footerHeight(for: model.tab, showsOutline: showsOutline)
    }

    static func footerHeight(for tab: PlayerMenuTab, showsOutline: Bool) -> CGFloat {
        switch tab {
        case .sub: return 10 + (showsOutline ? 5 : 3) * Self.footerRowHeight
        case .secondary, .audio: return 10 + 2 * Self.footerRowHeight
        case .speed: return 0
        }
    }

    private var showsOutline: Bool { Theme.isNuvio && model.supportsOutline }

    private func footer(_ payload: PlayerMenuPayload) -> some View {
        let sizes: [Double] = [0.8, 1.0, 1.25]
        let sizeIndex = sizes.firstIndex { abs(payload.scale - $0) < 0.05 }
        let audio = model.tab == .audio
        let delay = audio ? payload.audioDelay ?? 0 : model.tab == .secondary ? payload.secondaryDelay ?? 0 : payload.delay
        let step = audio ? 0.05 : 0.1
        let formatted = audio ? String(format: "%.0f ms", delay * 1000) : String(format: "%.1f s", delay)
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
            } else if model.tab == .sub {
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
                if showsOutline {
                    footerRow("Outline") {
                        Toggle(NuvioText.string("Outline"), isOn: Binding(
                            get: { model.outlineEnabled }, set: { model.setOutlineEnabled($0) }
                        ))
                        .toggleStyle(.switch).controlSize(.small).labelsHidden().tint(Theme.accent)
                    }
                    outlineWidthRow
                        .disabled(!model.outlineEnabled)
                        .opacity(model.outlineEnabled ? 1 : 0.5)
                }
            }
            footerRow(audio ? "Audio sync" : "Timing") {
                PlayerMenuChip(title: "−", on: false, accessibilityTitle: audio
                               ? "Play audio 50 milliseconds earlier" : "Show subtitles 0.1 seconds earlier") {
                    model.nudgeDelay(-step)
                }
                Text(formatted)
                    .font(FFont.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(Theme.ink)
                    .frame(minWidth: 56)
                    .accessibilityLabel(audio ? "Audio delay" : "Subtitle delay")
                    .accessibilityValue(formatted)
                PlayerMenuChip(title: "+", on: false, accessibilityTitle: audio
                               ? "Play audio 50 milliseconds later" : "Show subtitles 0.1 seconds later") {
                    model.nudgeDelay(step)
                }
            }
            if audio {
                footerRow("Stereo downmix") {
                    Toggle("Stereo downmix", isOn: Binding(get: { payload.stereoDownmix },
                                                          set: { model.setStereoDownmix($0) }))
                        .toggleStyle(.switch).controlSize(.small).labelsHidden()
                        .tint(Theme.isNuvio ? Theme.accent : .accentColor)
                }
            }
        }
        .disabled(model.tab == .secondary && payload.secondaryID == "no")
        .padding(.top, 10)
        .overlay(alignment: .top) { Rectangle().fill(Theme.fill2).frame(height: 1).padding(.horizontal, 8) }
    }

    private var outlineWidthRow: some View {
        let range = PlayerSubtitleOutline.range
        let step = PlayerSubtitleOutline.step
        let value = model.outlineWidth
        let formatted = String(format: "%.1f", value)
        return HStack(spacing: 5) {
            Text(NuvioText.string("Outline width"))
                .font(NuvioDesktop.font(13)).foregroundStyle(Theme.ink2)
                .lineLimit(2).minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, alignment: .leading)
            PlayerMenuChip(title: "−", on: false, accessibilityTitle: "Decrease outline width") {
                model.nudgeOutlineWidth(-step)
            }
            .buttonRepeatBehavior(.enabled).disabled(value <= range.lowerBound)
            Slider(value: Binding(get: { model.outlineWidth }, set: { model.setOutlineWidth($0) }),
                   in: range, step: step) {
                Text(NuvioText.string("Outline width"))
            }
            .controlSize(.small).labelsHidden().tint(Theme.accent)
            .frame(minWidth: 48, idealWidth: 80, maxWidth: 86)
            .accessibilityValue(formatted)
            PlayerMenuChip(title: "+", on: false, accessibilityTitle: "Increase outline width") {
                model.nudgeOutlineWidth(step)
            }
            .buttonRepeatBehavior(.enabled).disabled(value >= range.upperBound)
            Text(formatted).font(NuvioDesktop.font(14, .semibold)).monospacedDigit()
                .foregroundStyle(Theme.ink).frame(width: 30, alignment: .trailing)
                .accessibilityHidden(true)
        }
        .padding(.leading, 32).padding(.trailing, 10)
        .frame(height: Self.footerRowHeight)
    }

    private func footerRow<Controls: View>(
        _ label: String, @ViewBuilder controls: () -> Controls
    ) -> some View {
        HStack(spacing: 4) {
            Text(NuvioText.string(label)).font(FFont.body).foregroundStyle(Theme.ink)
                .lineLimit(2).minimumScaleFactor(0.85)
            Spacer(minLength: 8)
            controls()
        }
        .padding(.leading, Theme.isNuvio ? 16 : 36).padding(.trailing, 10)
        .frame(height: Self.footerRowHeight)
    }
}

private struct PlayerMenuLink: View {
    let name: String
    var detail: String? = nil
    var back = false
    let action: () -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "chevron.left").opacity(back ? 1 : 0).frame(width: 14)
                Text(NuvioText.string(name)).font(FFont.body).foregroundStyle(Theme.ink).lineLimit(1).layoutPriority(1)
                Spacer(minLength: 0)
                if let detail { Text(detail).lineLimit(1) }
                if !back { Image(systemName: "chevron.right") }
            }
            .font(FFont.caption)
            .foregroundStyle(Theme.ink2)
            .padding(.horizontal, 12)
            .frame(height: PlayerMenuView.rowHeight)
            .background(hovering ? Theme.fill : Color.clear, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focused($focused).focusEffectDisabled()
        .fFocusRing(shape, isFocused: focused)
        .onHover { hovering = $0 }
        .fMotion(Motion.tap, value: hovering)
        .accessibilityLabel(back ? "Back from \(name)" : [name, detail].compactMap { $0 }.joined(separator: ", "))
    }
}

/// Track names keep a full accessible label even when their visual copy truncates.
private struct PlayerMenuRow: View {
    let entry: PlayerMenuPayload.Entry
    let lastUsed: Bool
    let action: () -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let labels = [entry.name, entry.meta, lastUsed ? "Last used" : nil].compactMap { $0 }.filter { !$0.isEmpty }
        let selected = Theme.isNuvio && entry.selected
        let detail = selected ? Color.black.opacity(0.7) : Theme.ink2
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark")
                    .font(FFont.caption.weight(.bold))
                    .opacity(entry.selected ? 1 : 0)
                    .frame(width: 14)
                let layout = Theme.isNuvio ? AnyLayout(VStackLayout(alignment: .leading, spacing: 1))
                                           : AnyLayout(HStackLayout(spacing: 6))
                layout {
                    Text(entry.name).font(.jbs(14)).lineLimit(1).layoutPriority(1)
                    if let meta = entry.meta, !meta.isEmpty {
                        Text(meta).font(FFont.caption).lineLimit(1).foregroundStyle(detail)
                    }
                }
                Spacer(minLength: 0)
                if lastUsed { Text("Last used").font(FFont.caption).lineLimit(1).foregroundStyle(detail) }
            }
            .foregroundStyle(selected ? Color.black : entry.id == nil ? Theme.ink2 : Theme.ink)
            .padding(.horizontal, 12)
            .frame(height: PlayerMenuView.rowHeight)
            .background(selected ? Color.white : entry.selected ? Theme.fill2 : hovering ? Theme.fill : .clear, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(entry.id == nil)
        .focused($focused).focusEffectDisabled()
        .fFocusRing(shape, isFocused: focused)
        .onHover { hovering = $0 }
        .fMotion(Motion.tap, value: hovering)
        .accessibilityLabel(labels.joined(separator: ", "))
        .accessibilityAddTraits(entry.selected ? .isSelected : [])
        .help(labels.joined(separator: " · "))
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
            Text(NuvioText.string(title))
                .font(.jbs(Theme.isNuvio ? 13 : 12, .semibold)).lineLimit(1).minimumScaleFactor(0.85)
                .foregroundStyle(on ? (Theme.isNuvio ? Color.black : Theme.canvas) : Theme.ink2)
                .padding(.horizontal, Theme.isNuvio ? 9 : 12)
                .frame(minWidth: 32, minHeight: 32)
                .background(on ? (Theme.isNuvio ? Color.white : Theme.ink) : hovering ? Theme.fill2 : Theme.fill, in: Capsule())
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
