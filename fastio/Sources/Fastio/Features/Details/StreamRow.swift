import SwiftUI

struct StreamRow: View {
    let scored: ScoredStream
    var isStarting = false
    var isBest = false
    var onSelect: () -> Void
    var onWarm: ((Bool) -> Void)? = nil
    var focus: FocusState<String?>.Binding
    var onMove: (MoveCommandDirection) -> Void
    var onInfo: () -> Void

    @State private var hovering = false
    @State private var infoHovering = false
    @FocusState private var infoFocused: Bool
    private var focused: Bool { focus.wrappedValue == scored.id }
    private var active: Bool { hovering || infoHovering || focused || infoFocused }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onSelect) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 7) {
                        SourcePickerTags(scored: scored)
                        SourcePickerFileName(stream: scored.stream)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .trailing, spacing: 7) {
                        Text(scored.stream.sizeLabel ?? "Size unknown")
                            .font(FFont.caption)
                            .fontWeight(.semibold)
                            .foregroundStyle(Theme.ink)
                        SourcePickerAvailability(stream: scored.stream)
                    }
                    if isStarting { FLoader() }
                }
                .frame(minHeight: 54)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused(focus, equals: scored.id)
            .focusEffectDisabled()
            .onMoveCommand(perform: onMove)
            .onKeyPress(.return) { onSelect(); return .handled }
            .accessibilityLabel(accessibilityTitle)
            .accessibilityHint("Return plays this source. Arrow keys move between sources.")
            .accessibilityAction(named: Text("Stream info"), onInfo)

            // Built for the row in use only; a hidden button per row is not free.
            if active {
                Droplet(icon: "info", size: 32, accessibilityTitle: "Stream info", action: onInfo)
                    .focused($infoFocused)
                    .onHover { infoHovering = $0 }
                    .help("Source details")
            } else {
                Color.clear.frame(width: 32, height: 32)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background {
            if active || isStarting {
                Capsule().fill(.white.opacity(0.05)).allowsHitTesting(false)
            }
        }
        .fFocusRing(Capsule(), isFocused: focused)
        .onHover { hovering = $0; onWarm?($0) }
        .onChange(of: focused) { _, value in onWarm?(value) }
    }

    private var accessibilityTitle: String {
        [isBest ? "Best match" : nil, scored.stream.quality, scored.addonName,
         scored.stream.sizeLabel, scored.stream.availability.label]
            .compactMap { $0 }.joined(separator: ", ")
    }
}

struct SourcePickerTags: View {
    let scored: ScoredStream
    var showsAddon = true

    var body: some View {
        HStack(spacing: 4) {
            FTag(scored.stream.quality == "2160p" ? "4K" : scored.stream.quality ?? "Source", style: .quality)
            // Two beside the addon name, four without it: what a row fits.
            // Measuring every variant laid out each row's tags three times.
            ForEach(badges.prefix(showsAddon ? 2 : 4), id: \.self) { FTag($0).fixedSize() }
            if showsAddon {
                Text(scored.addonName)
                    .jbs(10.5)
                    .foregroundStyle(Theme.ink3)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    private var badges: [String] {
        let format = ["remux", "web-dl", "bluray"].first {
            scored.stream.hintText.localizedCaseInsensitiveContains($0)
        }
        return [format?.uppercased()].compactMap { $0 } + scored.stream.technicalBadges
    }
}

struct SourcePickerFileName: View {
    let stream: Stream

    var body: some View {
        Text(stream.behaviorHints?.filename ?? stream.name ?? stream.title ?? "Unnamed source")
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(Theme.ink2)
            .lineLimit(1)
            .truncationMode(.middle)
    }
}

struct SourcePickerAvailability: View {
    let stream: Stream

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(stream.isCached ? Theme.ok : Theme.ink3).frame(width: 6, height: 6)
            Text(stream.availability.label)
                .jbs(11, .semibold)
                .foregroundStyle(stream.isCached ? Theme.ink2 : Theme.ink3)
                .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(stream.availability.label)
    }
}
