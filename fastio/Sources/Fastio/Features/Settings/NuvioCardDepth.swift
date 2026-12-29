// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// PosterCustomizationSettingsPage.kt. See fastio/Notices/NuvioDesktop.
import SwiftUI

struct NuvioDepthPad: Equatable {
    var edge: Double
    var sheen: Double
    var coverage: Double

    init(_ value: CardDepthStyle) {
        edge = min(70, max(0, value.edge))
        sheen = min(25, max(0, value.sheen))
        coverage = min(100, max(0, value.coverage))
    }

    mutating func move(_ point: CGPoint, in size: CGSize) {
        guard size.width > 0, size.height > 0, point.x.isFinite, point.y.isFinite else { return }
        edge = 70 * min(1, max(0, point.x / size.width))
        sheen = 25 * min(1, max(0, 1 - point.y / size.height))
    }

    func point(in size: CGSize) -> CGPoint {
        CGPoint(x: size.width * edge / 70, y: size.height * (1 - sheen / 25))
    }

    func applying(to original: CardDepthStyle, rounded: Bool) -> CardDepthStyle {
        var result = original
        result.edge = rounded ? edge.rounded() : edge
        result.sheen = rounded ? sheen.rounded() : sheen
        result.coverage = rounded ? coverage.rounded() : coverage
        return result
    }
}

struct NuvioCardDepthControls: View {
    @ObservedObject private var settings = Settings.shared
    @State private var adjusting = false
    private var depth: CardDepthStyle { settings.posters.depth }

    private func edit(_ change: (inout CardDepthStyle) -> Void) {
        var next = depth
        change(&next)
        if next != depth { settings.posters.cardDepth = next }
    }

    var body: some View {
        NuvioResetSection(title: "CARD DEPTH EFFECT", reset: {
            guard settings.posters.cardDepth != nil else { return }
            settings.posters.cardDepth = nil
        }) {
            SettingsControlGroup {
                Text(NuvioText.string("Adds a lit top edge and a soft sheen to image cards for a subtle sense of depth."))
                    .font(NuvioDesktop.font(14)).foregroundStyle(Theme.ink3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                SettingsSwitchRow(title: "Enable depth effect", isOn: Binding(get: { depth.enabled }, set: { value in
                    edit { $0.enabled = value }
                }))
                if depth.enabled {
                    preset("Edge glow", \.edge, [("Subtle", 28), ("Balanced", 42), ("Bold", 56)])
                    preset("Top sheen", \.sheen, [("Off", 0), ("Soft", 10), ("Bright", 16)])
                    preset("Edge coverage", \.coverage, [("Top only", 0), ("Half", 50), ("Full outline", 100)])
                    SettingsNavigationRow(title: "Fine-tune", systemImage: "slider.horizontal.3") { adjusting = true }
                    Text(NuvioText.string("Apply to")).font(NuvioDesktop.font(14, .semibold))
                        .foregroundStyle(Theme.ink2).frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(CardDepthSurface.allCases, id: \.self) { surface in
                        SettingsSwitchRow(title: surface == .episodes ? "Episode cards" : surface.rawValue,
                            isOn: Binding(get: { depth.surfaces.contains(surface) }, set: { enabled in
                                edit {
                                    if enabled { $0.surfaces.insert(surface) } else { $0.surfaces.remove(surface) }
                                }
                            }))
                    }
                }
            }
        }
        .sheet(isPresented: $adjusting) {
            NuvioDepthEditor(initial: depth, owner: .current)
        }
    }

    private func preset(_ label: String, _ key: WritableKeyPath<CardDepthStyle, Double>,
                        _ choices: [(String, Double)]) -> some View {
        NuvioPosterOptionRow(title: label, options: choices,
                             value: Binding(get: { depth[keyPath: key] }, set: { amount in
                                 edit { $0[keyPath: key] = amount }
                             }))
    }
}

struct NuvioDepthEditor: View {
    let owner: ContinueWatchingMetadata.Owner
    @State private var draft: NuvioDepthPad
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @Environment(\.settingsContentWidth) private var contentWidth

    init(initial: CardDepthStyle, owner: ContinueWatchingMetadata.Owner) {
        self.owner = owner
        _draft = State(initialValue: NuvioDepthPad(initial))
    }

    private var preview: PosterCustomization {
        var style = PosterCustomization()
        let original = CardDepthStyle(enabled: true)
        style.cardDepth = draft.applying(to: original, rounded: false)
        return style
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text(NuvioText.string("Fine-tune Depth")).font(NuvioDesktop.font(22, .semibold))
                    Spacer()
                    Button(NuvioText.string("Reset")) { draft = NuvioDepthPad(CardDepthStyle()); commit() }
                        .buttonStyle(.plain).foregroundStyle(Theme.accent)
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel(NuvioText.string("Close"))
                }
                Text(NuvioText.string("Drag the dot right for a brighter edge, up for more sheen. Use the slider to extend the glow around the full outline."))
                    .font(NuvioDesktop.font(14)).foregroundStyle(Theme.ink3)
                example
                HStack {
                    percentage("Edge glow", draft.edge)
                    Spacer()
                    percentage("Sheen", draft.sheen)
                }
                pad
                percentage("Edge coverage", draft.coverage)
                Slider(value: $draft.coverage, in: 0...100, onEditingChanged: { if !$0 { commit() } })
                    .tint(Theme.accent).accessibilityLabel(NuvioText.string("Edge coverage"))
            }
            .padding(20).padding(.bottom, 12)
        }
        .frame(width: min(452, max(300, contentWidth)), height: 560)
        .background(Theme.surface).foregroundStyle(Theme.ink)
        .preferredColorScheme(.dark)
        .onExitCommand { dismiss() }
        .onDisappear { commit() }
    }

    private func percentage(_ label: String, _ value: Double) -> some View {
        Text("\(NuvioText.string(label)) · \(value.formatted(.number.precision(.fractionLength(0...1))))%")
            .font(NuvioDesktop.font(14, .semibold))
    }

    private var example: some View {
        let shape = RoundedRectangle(cornerRadius: 14)
        let title = SettingsPreviewArt.defaults[0]
        return Color(hex: "232D42").aspectRatio(16 / 9, contentMode: .fit)
            .overlay { SettingsPreviewArt.cover(title, wide: true) }
            .clipShape(shape)
            .catalogArtwork(shape, surface: .episodes, highlighted: false)
            .environment(\.catalogCardStyle, preview)
            .overlay {
                LinearGradient(stops: [.init(color: .clear, location: 0.42),
                                       .init(color: .black.opacity(0.2), location: 0.56),
                                       .init(color: .black.opacity(0.45), location: 0.7),
                                       .init(color: .black.opacity(0.68), location: 0.84),
                                       .init(color: .black.opacity(0.92), location: 1)],
                               startPoint: .top, endPoint: .bottom)
            }
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title.releaseInfo ?? "").font(NuvioDesktop.font(12)).foregroundStyle(.white.opacity(0.78))
                    Text(title.name).font(NuvioDesktop.font(16, .semibold)).foregroundStyle(.white)
                }
                .padding(14)
            }
            .clipShape(shape).accessibilityHidden(true)
    }

    private var pad: some View {
        GeometryReader { proxy in
            let point = draft.point(in: proxy.size)
            ZStack(alignment: .topLeading) {
                grid
                Text(NuvioText.string("↑ Sheen")).padding(10)
                Text(NuvioText.string("Edge glow →")).padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                Rectangle().fill(Theme.accent.opacity(0.35)).frame(width: 1).offset(x: point.x)
                Rectangle().fill(Theme.accent.opacity(0.35)).frame(height: 1).offset(y: point.y)
                ZStack {
                    Circle().fill(Theme.accent.opacity(0.25)).frame(width: 32, height: 32)
                    Circle().fill(Theme.accent).frame(width: 18, height: 18)
                    Circle().fill(.white).frame(width: 8, height: 8)
                }.position(point)
            }
            .font(NuvioDesktop.font(12)).foregroundStyle(Theme.ink3)
            .background(Theme.raised.opacity(0.35))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.line.opacity(0.5)) }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                draft.move(value.location, in: proxy.size)
            }.onEnded { value in
                draft.move(value.location, in: proxy.size)
                commit()
            })
        }
        .frame(height: 200)
        .focusable().focused($focused).focusEffectDisabled()
        .fFocusRing(RoundedRectangle(cornerRadius: 16), isFocused: focused)
        .onMoveCommand { direction in
            switch direction {
            case .left: draft.edge = max(0, draft.edge - 1)
            case .right: draft.edge = min(70, draft.edge + 1)
            case .up: draft.sheen = min(25, draft.sheen + 1)
            case .down: draft.sheen = max(0, draft.sheen - 1)
            @unknown default: return
            }
            commit()
        }
        .accessibilityRepresentation {
            VStack {
                Slider(value: Binding(get: { draft.edge }, set: { draft.edge = $0; commit() }), in: 0...70, step: 1) {
                    Text(NuvioText.string("Edge glow"))
                }
                Slider(value: Binding(get: { draft.sheen }, set: { draft.sheen = $0; commit() }), in: 0...25, step: 1) {
                    Text(NuvioText.string("Top sheen"))
                }
            }
        }
    }

    private var grid: some View {
        Canvas { context, size in
            var lines = Path()
            for i in 1...3 {
                let x = CGFloat(i) * size.width / 4
                let y = CGFloat(i) * size.height / 4
                lines.move(to: CGPoint(x: x, y: 0))
                lines.addLine(to: CGPoint(x: x, y: size.height))
                lines.move(to: CGPoint(x: 0, y: y))
                lines.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(lines, with: .color(Theme.line.opacity(0.4)), lineWidth: 1)
        }
    }

    private func commit() {
        guard owner == .current, owner.profile != nil, !SnapshotHarness.isActive else { return }
        var settings = Settings.shared.posters
        let next = draft.applying(to: settings.depth, rounded: true)
        guard next != settings.depth else { return }
        settings.cardDepth = next
        Settings.shared.posters = settings
    }
}
