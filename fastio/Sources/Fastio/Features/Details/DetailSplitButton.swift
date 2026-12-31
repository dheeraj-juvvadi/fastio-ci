import AppKit
import SwiftUI

extension StreamSelectionSettings {
    /// An invalid match rule leaves the picker waiting for manual selection.
    var preheatAutoplayMode: StreamAutoplayMode {
        autoplayMode == .regexMatch && !regexIsValid ? .manual : autoplayMode
    }
}

extension ControlPreheat {
    static func splitButton(_ item: MediaItem?, resumes: Bool, enabled: Bool, shuffle: Bool,
                            autoplay: StreamAutoplayMode, bar: Bool, scope: PlaybackSourceAttempt.Scope) -> Self? {
        // Primary Play resumes directly. Otherwise it opens the source list,
        // which only starts playback automatically outside manual mode.
        guard let item, enabled, !shuffle, resumes || autoplay != .manual else { return nil }
        let control = (bar ? "details-bar/" : "details-split/") + HomeHeroEntry.id(for: item)
        return title(item, resumes: resumes, on: control, scope: scope)
    }
}

struct DetailSplitButton: View, Equatable {
    let title: String
    let timestamp: String?
    let source: DetailSplitSource
    let hasTarget: Bool
    let isStarting: Bool
    let sourcesOpen: Bool
    let acceptsReturn: Bool
    let onPlay: () -> Void
    let onSources: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.title == rhs.title
            && lhs.timestamp == rhs.timestamp
            && lhs.source == rhs.source
            && lhs.hasTarget == rhs.hasTarget
            && lhs.isStarting == rhs.isStarting
            && lhs.sourcesOpen == rhs.sourcesOpen
            && lhs.acceptsReturn == rhs.acceptsReturn
    }

    private enum Segment: Hashable { case play, sources }

    @Environment(\.detailFocus) private var pageFocus
    @Environment(\.detailBar) private var bar
    @Environment(\.detailRestoring) private var restoring
    @Environment(\.nuvioDesktopScale) private var desktopScale
    @ObservedObject private var warmer = PlaybackWarmer.shared
    @FocusState private var localFocus: DetailFocus?
    private var focus: FocusState<DetailFocus?>.Binding { pageFocus ?? $localFocus }
    private var playControl: DetailFocus { bar ? .barPlay : .play }
    private var sourceControl: DetailFocus { bar ? .barSources : .sources }
    private var focused: Segment? {
        if focus.wrappedValue == playControl { return .play }
        if focus.wrappedValue == sourceControl { return .sources }
        return nil
    }
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.flatControls) private var flatControls

    private static let dolbyVisionImage = FontRegistrar.bundledResourceURL("dolby-vision", ext: "png")
        .flatMap { NSImage(contentsOf: $0) }
    private let height: CGFloat = 52
    private var increasedContrast: Bool { contrast == .increased }
    private var isDark: Bool { colorScheme == .dark }
    private var usesFlatSurface: Bool { flatControls || reduceTransparency }
    private var ink: Color { isDark ? DetailPalette.ink : Color(hex: "111111") }
    private var supportingInk: Color { ink.opacity(increasedContrast ? 1 : (isDark ? 0.78 : 0.74)) }
    private var disabledInk: Color { ink.opacity(increasedContrast ? 0.62 : 0.44) }
    private var enabled: Bool { source.canPlay(hasTarget: hasTarget, isStarting: isStarting) }
    private var showsFormatRow: Bool { source.isChecking || !source.marks.isEmpty }

    private var playPreheat: ControlPreheat? {
        guard let item = warmer.activeDetailsItem else { return nil }
        let shuffle = desktopScale != nil && Settings.shared.metaScreen.shuffle(for: item.id, type: item.type).enabled
        return ControlPreheat.splitButton(item, resumes: timestamp != nil, enabled: enabled && !restoring,
            shuffle: shuffle, autoplay: Settings.shared.streamSelection.preheatAutoplayMode, bar: bar, scope: .current)
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onPlay) { primaryLabel }
                .buttonStyle(segmentStyle(.play))
                .focused(focus, equals: playControl)
                .focusEffectDisabled()
                .keyboardShortcut(acceptsReturn && focused != .sources ? KeyboardShortcut(.return, modifiers: []) : nil)
                .accessibilityLabel(title)
                .accessibilityValue(playbackDetails)
                .preheatTarget(playPreheat)
                .disabled(!enabled)

            Button(action: onSources) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(supportingInk)
                    .frame(width: 46, height: height)
                    .contentShape(DetailSplitSegmentShape(isLeading: false, innerRadius: 0))
            }
            .buttonStyle(segmentStyle(.sources, isSelected: sourcesOpen))
            .focused(focus, equals: sourceControl)
            .onKeyPress(keys: [.return], phases: .down) { _ in
                guard focused == .sources else { return .ignored }
                onSources()
                return .handled
            }
            .focusEffectDisabled()
            .accessibilityLabel(sourcesOpen ? "Close sources" : "Choose source")
            .accessibilityAddTraits(sourcesOpen ? .isSelected : [])
            .help(sourcesOpen ? "Close sources" : "Choose source")
        }
        .fixedSize()
        .clipShape(Capsule())
        .background { surfaceBackground }
        .overlay { surfaceBorder }
        .fGlass(Capsule(), interactive: !reduceMotion)
        .environment(\.darkGlass, isDark)
    }

    @ViewBuilder
    private var surfaceBackground: some View {
        if isDark {
            Capsule().fill(.black.opacity(increasedContrast ? 0.80 : 0.28))
        } else if usesFlatSurface {
            Capsule().fill(Color(hex: increasedContrast ? "F7F7F7" : "ECECEB").opacity(increasedContrast ? 0.98 : 0.92))
        } else {
            Capsule()
                .fill(.regularMaterial)
                .overlay {
                    Capsule().fill(.white.opacity(increasedContrast ? 0.78 : 0.56))
                }
        }
    }

    @ViewBuilder
    private var surfaceBorder: some View {
        if increasedContrast {
            Capsule()
                .strokeBorder(ink.opacity(0.65), lineWidth: 1.5)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } else if !isDark {
            Capsule()
                .strokeBorder(Color.black.opacity(0.14), lineWidth: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private var primaryLabel: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: isStarting ? "hourglass" : "play.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 13)
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                if let timestamp {
                    Text(timestamp)
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(enabled ? supportingInk : disabledInk)
                }
            }
            .foregroundStyle(enabled ? ink : disabledInk)

            if !source.marks.isEmpty {
                HStack(spacing: 7) {
                    ForEach(source.marks, id: \.self) { mark in
                        formatMark(mark)
                    }
                }
                .foregroundStyle(supportingInk)
                .frame(height: 15)
            } else if source.isChecking {
                Text("Checking sources…")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(supportingInk)
                    .frame(height: 15)
            }
        }
        .lineLimit(1)
        .padding(.leading, 17)
        .padding(.trailing, 10)
        // During discovery, reserve the same footprint used by the format row.
        .frame(minWidth: showsFormatRow ? 210 : nil, alignment: .leading)
        .frame(height: height)
        .contentShape(DetailSplitSegmentShape(isLeading: true, innerRadius: 0))
    }

    @ViewBuilder
    private func formatMark(_ mark: DetailFormatMark) -> some View {
        if mark == .dolbyVision, let image = Self.dolbyVisionImage {
            // Dolby Laboratories' Dolby Vision logo, from its brand guidelines.
            supportingInk
                .frame(width: 38, height: 15)
                .mask { Image(nsImage: image).resizable().scaledToFit() }
        } else {
            Text(mark.label)
                .font(.system(size: 10, weight: .semibold))
        }
    }

    private var playbackDetails: String {
        let details = [timestamp].compactMap { $0 } + source.marks.map(\.label)
        let status = if isStarting { "Starting playback" }
            else if source.isChecking { "Checking sources" }
            else if !source.hasPlayableSource { "No playable sources" }
            else { "" }
        return (details + [status]).filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private func segmentStyle(_ segment: Segment, isSelected: Bool = false) -> DetailSplitButtonStyle {
        DetailSplitButtonStyle(
            isLeading: segment == .play, isFocused: focused == segment, isSelected: isSelected, ink: ink,
            highlight: isDark ? .white : .black, increasedContrast: increasedContrast
        )
    }
}

/// Half-capsule segment whose outer end follows a true circular semicircle
/// matching the enclosing capsule, while the inner seam uses a subtle radius.
struct DetailSplitSegmentShape: InsettableShape {
    let isLeading: Bool
    var innerRadius: CGFloat = 4
    var insetAmount: CGFloat = 0

    func inset(by amount: CGFloat) -> Self {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        let box = rect.insetBy(dx: insetAmount, dy: insetAmount)
        guard box.width > 0, box.height > 0 else { return Path() }
        let outer = min(box.height / 2, box.width)
        let inner = min(max(0, innerRadius), box.height / 2, max(0, box.width - outer))
        let radii = isLeading
            ? RectangleCornerRadii(topLeading: outer, bottomLeading: outer, bottomTrailing: inner, topTrailing: inner)
            : RectangleCornerRadii(topLeading: inner, bottomLeading: inner, bottomTrailing: outer, topTrailing: outer)
        return UnevenRoundedRectangle(cornerRadii: radii, style: .circular).path(in: box)
    }
}

private struct DetailSplitButtonStyle: ButtonStyle {
    let isLeading: Bool
    let isFocused: Bool
    let isSelected: Bool
    let ink: Color
    let highlight: Color
    let increasedContrast: Bool

    func makeBody(configuration: Configuration) -> some View {
        Segment(configuration: configuration, style: self)
    }

    private struct Segment: View {
        let configuration: Configuration
        let style: DetailSplitButtonStyle
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovered = false

        private var hoverShape: DetailSplitSegmentShape {
            DetailSplitSegmentShape(isLeading: style.isLeading, innerRadius: 0)
        }

        private var focusShape: DetailSplitSegmentShape {
            DetailSplitSegmentShape(isLeading: style.isLeading, innerRadius: 4)
        }

        private var fill: Double {
            if configuration.isPressed { return style.increasedContrast ? 0.28 : 0.18 }
            if hovered || style.isSelected { return style.increasedContrast ? 0.18 : 0.11 }
            return 0
        }

        var body: some View {
            configuration.label
                .background {
                    if isEnabled, fill > 0 {
                        hoverShape.fill(style.highlight.opacity(fill))
                    }
                }
                .overlay {
                    if isEnabled, style.isFocused {
                        focusShape.strokeBorder(style.ink, lineWidth: style.increasedContrast ? 2.5 : 2)
                            .padding(2)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .onHover { if hovered != $0 { hovered = $0 } }
        }
    }
}
