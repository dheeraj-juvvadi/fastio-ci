import SwiftUI

// One button component for Home (docs/design/home-v2.md §3, direction A ·
// "Ticket"). Call sites pass a title and an action; every colour, size, hover,
// pressed, focus and loading state is drawn here.

enum FButtonVariant: Equatable { case play, quiet, list }

private struct FButtonHoveredKey: EnvironmentKey {
    static let defaultValue = false
}
private struct FButtonFocusedKey: EnvironmentKey {
    static let defaultValue = false
}
private struct FButtonForceHoverKey: EnvironmentKey {
    static let defaultValue = false
}
private struct FButtonForcePressedKey: EnvironmentKey {
    static let defaultValue = false
}
private struct FButtonForceFocusKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var fButtonHovered: Bool {
        get { self[FButtonHoveredKey.self] }
        set { self[FButtonHoveredKey.self] = newValue }
    }
    var fButtonFocused: Bool {
        get { self[FButtonFocusedKey.self] }
        set { self[FButtonFocusedKey.self] = newValue }
    }
    var fButtonForceHover: Bool {
        get { self[FButtonForceHoverKey.self] }
        set { self[FButtonForceHoverKey.self] = newValue }
    }
    var fButtonForcePressed: Bool {
        get { self[FButtonForcePressedKey.self] }
        set { self[FButtonForcePressedKey.self] = newValue }
    }
    var fButtonForceFocus: Bool {
        get { self[FButtonForceFocusKey.self] }
        set { self[FButtonForceFocusKey.self] = newValue }
    }
}

struct FButtonStyle: ButtonStyle {
    var variant: FButtonVariant = .quiet
    var isOn = false
    var isLoading = false
    var glassStyle: FGlassStyle? = nil

    func makeBody(configuration: Configuration) -> some View {
        FButtonFace(configuration: configuration, variant: variant,
                    isOn: isOn, isLoading: isLoading, glassStyle: glassStyle)
    }
}

private struct FButtonFace: View {
    let configuration: ButtonStyleConfiguration
    let variant: FButtonVariant
    let isOn: Bool
    let isLoading: Bool
    let glassStyle: FGlassStyle?

    @Environment(\.isEnabled) private var enabled
    @Environment(\.fButtonFocused) private var focused
    @Environment(\.fButtonForceHover) private var forceHover
    @Environment(\.fButtonForcePressed) private var forcePressed
    @Environment(\.fButtonForceFocus) private var forceFocus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.fPillTrack) private var track
    @State private var hovering = false

    private var hover: Bool { enabled && (hovering || forceHover) }
    private var pressed: Bool { enabled && (configuration.isPressed || forcePressed) }
    private var showsRing: Bool { enabled && (focused || forceFocus) }

    private var shape: Capsule { Capsule() }

    var body: some View {
        configuration.label
            .contentShape(shape)
            .pillTrackFill(shape, isOn: isOn && variant != .play, track: track)
            .fGlass(shape, style: variant == .play || (isOn && track == nil) ? .bright : (glassStyle ?? .clear),
                    interactive: enabled && !isLoading)
            .overlay(shape.fill(Theme.ink.opacity(hover && variant != .play && !isOn ? 0.04 : 0)))
            // The bright play capsule lifts a touch on hover instead of the ink wash.
            .brightness(hover && (variant == .play || isOn) ? 0.06 : 0)
            .fFocusRing(shape, isFocused: showsRing)
            .scaleEffect(pressed && !reduceMotion ? 0.97 : 1)
            .opacity(enabled ? (pressed && reduceMotion ? 0.8 : 1) : 0.4)
            .environment(\.fButtonHovered, hover)
            .onHover { hovering = $0 }
            .fMotion(Motion.snap, value: hover)
            .fMotion(Motion.tap, value: pressed)
    }
}

// MARK: - Play (the ticket)

struct FPlayButton: View {
    let title: String
    var subtitle: String?
    var progress: Double?
    var isLoading = false
    var accessibilityTitle: String?
    let action: () -> Void

    @FocusState private var focused: Bool

    var body: some View {
        Button {
            focused = false
            action()
        } label: {
            HStack(spacing: 9) {
                glyph
                labelStack
            }
            .padding(.leading, 6)
            .padding(.trailing, 20)
            .frame(height: FButtonMetrics.height)
            .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(FButtonStyle(variant: .play, isLoading: isLoading))
        .focused($focused)
        .focusEffectDisabled()
        .disabled(isLoading)
        .environment(\.fButtonFocused, focused)
        .accessibilityLabel(accessibilityTitle ?? joined([title, subtitle]) ?? title)
        .accessibilityValue(progress.map { "\(Int(finiteFraction($0) * 100)) percent watched" } ?? "")
    }

    @ViewBuilder
    private var glyph: some View {
        ZStack {
            Circle().fill(Theme.canvas.opacity(0.08))
            if let progress, !isLoading {
                Circle().stroke(Theme.canvas.opacity(0.12), lineWidth: 2.5)
                    .padding(2)
                Circle().trim(from: 0, to: CGFloat(finiteFraction(progress)))
                    .stroke(Theme.canvas.opacity(0.8), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(2)
            }
            if isLoading {
                FLoader(tint: Theme.canvas)
            } else {
                Image(systemName: "play.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Theme.canvas)
                    .offset(x: 1)
            }
        }
        .frame(width: 36, height: 36)
        .layoutPriority(1)
        .accessibilityHidden(true)
    }

    private func finiteFraction(_ value: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : 0
    }

    /// One line: "Resume · 2h 5m left". Two stacked lines made the button
    /// a tall block next to the quiet actions.
    private var labelStack: some View {
        HStack(spacing: 7) {
            // The title rises out and a shimmering status rises in while
            // a source is found, and back again when it is.
            StatusLine(label: isLoading ? "Finding a source…" : title, active: isLoading,
                       size: 15, weight: .bold, ink: Theme.canvas.opacity(0.55), shine: Theme.canvas)
            if !isLoading, let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .jbs(13, .regular)
                    .monospacedDigit()
                    .foregroundStyle(Theme.canvas.opacity(0.72))
            }
        }
        .lineLimit(1)
    }
}

enum FButtonMetrics {
    static let height: CGFloat = 48
    static let radius: CGFloat = 24
}

// MARK: - Quiet action and list toggle

struct FQuietButton: View {
    let icon: String
    let title: String
    var accessibilityTitle: String?
    let action: () -> Void

    @FocusState private var focused: Bool

    var body: some View {
        Button {
            focused = false
            action()
        } label: {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .medium))
                FQuietText(title)
            }
            .padding(.leading, 16)
            .padding(.trailing, 18)
            .frame(height: FButtonMetrics.height)
            .fixedSize()
        }
        .buttonStyle(FButtonStyle(variant: .quiet))
        .focused($focused)
        .focusEffectDisabled()
        .environment(\.fButtonFocused, focused)
        .help(title)
        .accessibilityLabel(accessibilityTitle ?? title)
    }
}

struct FListToggle: View {
    let isOn: Bool
    let action: () -> Void

    @FocusState private var focused: Bool
    @Environment(\.fButtonHovered) private var hovered

    private var title: String { isOn ? "In my list" : "My list" }

    var body: some View {
        Button {
            focused = false
            action()
        } label: {
            // A round icon button: the plus/check reads on its own and keeps
            // the action row short. The title is the tooltip.
            icon.frame(width: FButtonMetrics.height, height: FButtonMetrics.height)
                .fixedSize()
        }
        .buttonStyle(FButtonStyle(variant: .list, isOn: isOn))
        .focused($focused)
        .focusEffectDisabled()
        .environment(\.fButtonFocused, focused)
        .help(title)
        .accessibilityLabel(isOn ? "Remove from My list" : "Add to My list")
    }

    private var icon: some View {
        Image(systemName: isOn ? "checkmark" : "plus")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(isOn ? Theme.canvas : (hovered ? Theme.ink : Theme.ink2))
    }
}

private struct FQuietText: View {
    let title: String
    @Environment(\.fButtonHovered) private var hovered

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .jbs(14, .semibold)
            .foregroundStyle(Theme.ink.opacity(hovered ? 1 : 0.88))
            .lineLimit(1)
            .fixedSize()
    }
}

// MARK: - Previews

#Preview("FButton · every state") {
    VStack(alignment: .leading, spacing: 28) {
        FPlayButton(title: "Resume", subtitle: "S4 · E3 · 23 min left",
                    progress: 0.42, action: {})

        HStack(spacing: 10) {
            FQuietButton(icon: "info.circle", title: "Details", action: {})
            FListToggle(isOn: false, action: {})
            FListToggle(isOn: true, action: {})
        }

        Divider().overlay(Theme.line)

        VStack(alignment: .leading, spacing: 18) {
            Text("hover").jbs(11, .semibold).foregroundStyle(Theme.ink3)
            HStack(spacing: 10) {
                FPlayButton(title: "Play", subtitle: "Movie · 2h 25m", action: {})
                    .environment(\.fButtonForceHover, true)
                FQuietButton(icon: "info.circle", title: "Details", action: {})
                    .environment(\.fButtonForceHover, true)
            }
            Text("pressed").jbs(11, .semibold).foregroundStyle(Theme.ink3)
            FPlayButton(title: "Play", subtitle: "Movie · 2h 25m", action: {})
                .environment(\.fButtonForcePressed, true)
            Text("keyboard focus").jbs(11, .semibold).foregroundStyle(Theme.ink3)
            HStack(spacing: 10) {
                FPlayButton(title: "Play", action: {})
                    .environment(\.fButtonForceFocus, true)
                FQuietButton(icon: "info.circle", title: "Details", action: {})
                    .environment(\.fButtonForceFocus, true)
            }
            Text("loading").jbs(11, .semibold).foregroundStyle(Theme.ink3)
            FPlayButton(title: "Play", subtitle: "S1 · E1", isLoading: true, action: {})
            Text("disabled").jbs(11, .semibold).foregroundStyle(Theme.ink3)
            FPlayButton(title: "Play", action: {}).disabled(true)
        }
    }
    .padding(40)
    .background(Theme.canvas)
}

