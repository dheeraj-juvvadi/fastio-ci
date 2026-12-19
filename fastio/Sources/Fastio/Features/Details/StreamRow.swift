import SwiftUI

struct StreamRow: View {
    static let height: CGFloat = 48
    let scored: ScoredStream
    var preparedFacts: DetailSourceFacts? = nil
    var isStarting = false
    var compact = false
    var onSelect: () -> Void
    var onWarm: ((Bool) -> Void)? = nil
    var focus: FocusState<String?>.Binding
    var onMove: (MoveCommandDirection) -> Void
    var onInfo: () -> Void

    @State private var hovering = false
    private var focused: Bool { focus.wrappedValue == scored.id }

    private var statusSymbol: String? {
        switch scored.stream.availability {
        case .cached: return "bolt.fill"
        case .pending: return "hourglass"
        case .unavailable: return "exclamationmark.circle"
        case .uncached: return "icloud.and.arrow.down"
        case .unknown: return nil
        }
    }

    var body: some View {
        let facts = preparedFacts ?? DetailSourceFacts(scored.stream)
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(facts.release ?? "—").fontWeight(.semibold)
                        .frame(width: compact ? 48 : 60, alignment: .leading)
                    Text(facts.range ?? "—")
                        .foregroundStyle(DetailPalette.secondary)
                        .frame(width: compact ? 57 : 73, alignment: .leading)
                    Text(facts.audio ?? "—")
                        .foregroundStyle(DetailPalette.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if isStarting { FLoader() }
                    Text(facts.size(precision: 2) ?? "—")
                        .font(.system(size: compact ? 10.5 : 12, design: .monospaced))
                        .fixedSize()
                }
                HStack(spacing: 8) {
                    Text(facts.shortFilename ?? "Unnamed source")
                        .font(.system(size: 11, design: .monospaced))
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let statusSymbol {
                        Image(systemName: statusSymbol).font(.system(size: 9))
                            .foregroundStyle(DetailPalette.ink)
                            .help(facts.availability.label)
                    }
                    Text(scored.addonName)
                        .font(.system(size: 11))
                        .lineLimit(1)
                        .frame(maxWidth: 84, alignment: .trailing)
                }
                .foregroundStyle(DetailPalette.muted)
            }
            .font(.system(size: compact ? 11.5 : 13))
            .foregroundStyle(DetailPalette.ink)
            .lineLimit(1)
            .frame(height: Self.height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused(focus, equals: scored.id)
        .focusEffectDisabled()
        .fFocusRing(RoundedRectangle(cornerRadius: 8), isFocused: focused)
        .onMoveCommand(perform: onMove)
        .onKeyPress(.return) { onSelect(); return .handled }
        .background {
            if hovering || focused || isStarting {
                RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.06))
            }
        }
        .onHover { hovering = $0; onWarm?($0 || focused) }
        .onChange(of: focused) { _, value in onWarm?(value || hovering) }
        .help(facts.filename ?? facts.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([facts.title, facts.range, facts.audio, facts.size(), scored.addonName,
                             scored.stream.availability.label].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint("Return plays this source. Arrow keys move between sources.")
        .accessibilityAction(named: Text("Stream info"), onInfo)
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
