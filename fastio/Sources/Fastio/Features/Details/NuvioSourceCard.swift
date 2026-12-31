import SwiftUI

/// The two Nuvio lists use exactly the same content. Settings owns both the
/// placement decision and the optional provider logo, including live changes.
struct NuvioSourceCardContent: View {
    let scored: ScoredStream
    let scale: CGFloat

    var attribution: NuvioSourceAttribution { NuvioSourceAttribution(scored: scored) }
    var topBadges: NuvioStreamBadges { NuvioStreamBadges(scored: scored, placement: .top) }
    var bottomBadges: NuvioStreamBadges { NuvioStreamBadges(scored: scored, placement: .bottom) }

    private func clean(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    var descriptionText: String {
        let stream = scored.stream
        let title = clean(stream.title)
        let description = clean(stream.description)
        if let title, let description, title != description { return "\(title)\n\(description)" }
        return description ?? title ?? clean(stream.behaviorHints?.filename) ?? stream.availability.label
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6 * scale) {
            HStack(spacing: 10 * scale) {
                if let name = clean(scored.stream.name), name != scored.addonName {
                    Text(name).font(NuvioDesktop.font(15 * scale, .semibold)).foregroundStyle(Theme.ink)
                        .lineLimit(2)
                }
                attribution
            }
            topBadges
            Text(descriptionText)
                .font(NuvioDesktop.font(14 * scale)).foregroundStyle(Theme.ink2)
                .lineLimit(4).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            bottomBadges
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(descriptionText)
    }
}

struct NuvioSourceCard<Actions: View>: View {
    let scored: ScoredStream
    let scale: CGFloat
    let isStarting: Bool
    let onSelect: () -> Void
    let focus: FocusState<String?>.Binding
    let onMove: (MoveCommandDirection) -> Void
    let onInfo: () -> Void
    var preheat: StreamButtonPreheat? = nil
    var onWarm: ((Bool) -> Void)? = nil
    @ViewBuilder let actions: () -> Actions
    @State private var hovered = false

    private var focused: Bool { focus.wrappedValue == scored.id }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12 * scale, style: .continuous)
        HStack(spacing: 8 * scale) {
            Button(action: onSelect) {
                HStack(spacing: 8 * scale) {
                    NuvioSourceCardContent(scored: scored, scale: scale)
                    if isStarting { FLoader() }
                }
                .padding(.leading, 16 * scale)
                .padding(.vertical, 14 * scale)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .preheatStreamButton(preheat)
            .onHomeHover { onWarm?($0) }
            .focused(focus, equals: scored.id).focusEffectDisabled()
            .onMoveCommand(perform: onMove)
            .onKeyPress(keys: [.return], phases: .down) { _ in
                guard focused else { return .ignored }
                onSelect()
                return .handled
            }
            .accessibilityElement(children: .combine)
            .accessibilityHint("Return plays this source. Arrow keys move between sources.")
            .accessibilityAction(named: Text("Stream info"), onInfo)
            actions().padding(.trailing, 12 * scale)
        }
        .background(hovered || focused ? Theme.raised : Theme.backgroundCard, in: shape)
        .overlay {
            shape.strokeBorder(focused ? Theme.focusRing : .clear, lineWidth: 2 * scale)
                .allowsHitTesting(false)
        }
        .onHomeHover { if hovered != $0 { hovered = $0 } }
    }
}
