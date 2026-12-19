import SwiftUI

struct Droplet: View {
    let icon: String
    var size: CGFloat = 40
    var isOn = false
    var accessibilityTitle: String? = nil
    let action: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: diameter * 0.4, weight: .regular))
                .foregroundStyle(isOn ? Theme.canvas : Theme.ink2)
                .frame(width: diameter, height: diameter)
        }
        .buttonStyle(FButtonStyle(isOn: isOn))
        .focused($focused)
        .focusEffectDisabled()
        .environment(\.fButtonFocused, focused)
        .accessibilityLabel(accessibilityTitle ?? icon)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .help(accessibilityTitle ?? icon)
    }

    private var diameter: CGFloat { min(48, max(32, size)) }
}

struct PillButton: View {
    let title: String
    var icon: String? = nil
    var height: CGFloat = 40
    var isOn = false
    var accessibilityTitle: String? = nil
    let action: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if let icon {
                    Image(systemName: icon).font(.system(size: 14, weight: .medium))
                }
                Text(title).jbs(13, .semibold).lineLimit(1).truncationMode(.tail)
            }
            .foregroundStyle(isOn ? Theme.canvas : Theme.ink)
            .padding(.horizontal, 16)
            .frame(height: min(48, max(32, height)))
            .contentShape(Capsule())
        }
        .buttonStyle(FButtonStyle(isOn: isOn))
        .focused($focused)
        .focusEffectDisabled()
        .environment(\.fButtonFocused, focused)
        .accessibilityLabel(accessibilityTitle ?? title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

struct FilterPill: View {
    let title: String
    var icon: String? = nil
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        PillButton(title: title, icon: icon, height: 32, isOn: isOn, action: action)
    }
}

struct PlayCapsule: View {
    let title: String
    var sub: String? = nil
    var progress: Double? = nil
    var isLoading = false
    var accessibilityTitle: String? = nil
    let action: () -> Void

    var body: some View {
        FPlayButton(
            title: title, subtitle: sub, progress: progress, isLoading: isLoading,
            accessibilityTitle: accessibilityTitle, action: action
        )
    }
}

enum FTagStyle: Equatable {
    case standard, quality, source, success, warning
}

struct FTag: View {
    let title: String
    let style: FTagStyle

    init(_ title: String, style: FTagStyle = .standard) {
        self.title = title
        self.style = style
    }

    var body: some View {
        Text(title)
            .jbs(10.5, .bold)
            .tracking(0.4)
            .lineLimit(1)
            .foregroundStyle(foreground)
            .padding(.horizontal, 9)
            .frame(height: 22)
            .fGlass(Capsule(), style: style == .quality ? .bright : .clear)
    }

    private var foreground: Color {
        switch style {
        case .quality: return Theme.canvas
        case .success: return Theme.ok
        case .warning: return Theme.warn
        case .standard, .source: return Theme.ink
        }
    }
}

struct ProgressPill: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(Theme.ink.opacity(0.14))
                .overlay(alignment: .leading) {
                    Capsule().fill(Theme.accentFill)
                        .frame(width: geometry.size.width * CGFloat(clampedFraction))
                }
        }
        .frame(height: 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Progress")
        .accessibilityValue("\(Int(clampedFraction * 100)) percent")
    }

    private var clampedFraction: Double { fraction.isFinite ? min(1, max(0, fraction)) : 0 }
}

struct SectionTitle: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        // Page titles carry the full stop; sections inside a page do not.
        Text(title.asTitle)
            .font(FFont.section)
            .tracking(-0.2)
            .lineSpacing(5)
            .foregroundStyle(Theme.ink)
            .lineLimit(1)
            .truncationMode(.tail)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The header of every row of titles, on Home and on a title's page. When the
/// row has more to show, the title itself is the link.
struct RowHeader<Trailing: View>: View {
    let title: String
    var note: String? = nil
    var action: (() -> Void)? = nil
    @ViewBuilder var trailing: () -> Trailing
    @State private var hovering = false
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var plain: String { title.asTitle }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if let action {
                Button(action: action) {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        SectionTitle(title)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(hovering || focused ? Theme.ink : Theme.ink2)
                            .offset(x: hovering && !reduceMotion ? 3 : 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focused($focused)
                .focusEffectDisabled()
                .fFocusRing(RoundedRectangle(cornerRadius: 6), isFocused: focused)
                .onHover { hovering = $0 }
                .fMotion(Motion.snap, value: hovering)
                .accessibilityLabel("See all \(plain)")
                .help("See all \(plain)")
            } else {
                SectionTitle(title)
            }
            if let note {
                Text(note).font(FFont.body).foregroundStyle(Theme.ink2).monospacedDigit()
            }
            Spacer(minLength: 8)
            trailing()
        }
        .frame(minHeight: 32)
    }
}

extension RowHeader where Trailing == EmptyView {
    init(title: String, note: String? = nil, action: (() -> Void)? = nil) {
        self.init(title: title, note: note, action: action) { EmptyView() }
    }
}

/// Sections of a page: the system segmented control, which brings its own
/// keyboard handling, focus, accessibility and glass.
struct TextTabs<Value: Hashable>: View {
    let items: [(Value, String)]
    @Binding var selection: Value

    var body: some View {
        Picker("Section", selection: $selection) {
            ForEach(items, id: \.0) { value, title in Text(title).tag(value) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.extraLarge)
        .fixedSize()
    }
}

extension String {
    /// Titles are names, not sentences.
    var asTitle: String { hasSuffix(".") ? String(dropLast()) : self }
}
