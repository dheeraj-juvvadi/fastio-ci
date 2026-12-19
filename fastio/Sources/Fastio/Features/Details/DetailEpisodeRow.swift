import SwiftUI

struct DetailEpisodeRow: View {
    let video: Video
    let fallbackImage: String?
    let progress: Double
    let isWatched: Bool
    let blurred: Bool
    let selected: Bool
    let duration: Double?
    let remaining: Double?
    let onSelect: () -> Void
    let onPlay: () -> Void
    let onToggleWatched: () -> Void
    let previousAction: () -> PreviousEpisodeAction?

    @State private var hovered = false
    @FocusState private var rowFocused: Bool
    private enum ActionFocus: Hashable { case watched, play, more }
    @FocusState private var actionFocus: ActionFocus?

    private var active: Bool { hovered || rowFocused || actionFocus != nil }
    private var title: String { video.title ?? "Episode" }
    private var watchAction: String { isWatched ? "Mark unwatched" : "Mark watched" }

    private var episodeFacts: String {
        let date: String? = DetailFormatting.releaseDate(video.released)
        let minutes: Int? = duration.flatMap { Int(exactly: ($0 / 60).rounded()) }
        let runtime: String? = DetailFormatting.episodeRuntime(minutes)
        return [date, runtime].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(stillWidth: 176, statusWidth: 102, minimumCopy: 152)
            row(stillWidth: 120, statusWidth: 96, minimumCopy: 106)
            row(stillWidth: 72, statusWidth: 74, minimumCopy: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 10)
        .background {
            if selected || active {
                RoundedRectangle(cornerRadius: 16).fill(.white.opacity(selected ? 0.06 : 0.035))
            }
        }
        .overlay(alignment: .bottom) {
            if !selected && !active { Rectangle().fill(DetailPalette.line).frame(height: 1).padding(.leading, 128) }
        }
        .onHover { hovered = $0 }
    }

    private func row(stillWidth: CGFloat, statusWidth: CGFloat, minimumCopy: CGFloat) -> some View {
        HStack(spacing: 10) {
            selectButton(stillWidth: stillWidth, minimumCopy: minimumCopy)
            controls(statusWidth: statusWidth)
                .frame(width: statusWidth, alignment: .trailing)
        }
    }

    private var episodeLabel: String {
        let code = DetailFormatting.episodeCode(season: video.season, episode: video.episode)
        return [code, title].compactMap { $0 }.joined(separator: " ")
    }

    private var episodeSummary: some View {
        let facts = episodeFacts
        let synopsis = video.overview ?? ""
        return VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 15, weight: .semibold))
                .foregroundStyle(DetailPalette.ink).lineLimit(2)
            if !facts.isEmpty {
                Text(facts).font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(DetailPalette.secondary).lineLimit(1)
            }
            if !synopsis.isEmpty {
                Text(synopsis).font(.system(size: 13))
                    .foregroundStyle(DetailPalette.secondary).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func rowContent(stillWidth: CGFloat, minimumCopy: CGFloat) -> some View {
        let number = video.episode.map { String($0) } ?? "–"
        return HStack(spacing: stillWidth == 176 ? 18 : 10) {
            still(width: stillWidth)
            HStack(alignment: .top, spacing: 9) {
                Text(number)
                    .font(.system(size: 14, design: .monospaced))
                    .foregroundStyle(DetailPalette.muted)
                    .frame(minWidth: 16, alignment: .leading)
                episodeSummary
            }
            .frame(minWidth: minimumCopy, maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func selectButton(stillWidth: CGFloat, minimumCopy: CGFloat) -> some View {
        Button(action: onSelect) {
            rowContent(stillWidth: stillWidth, minimumCopy: minimumCopy)
        }
        .buttonStyle(.plain)
        .focused($rowFocused)
        .focusEffectDisabled()
        .fFocusRing(RoundedRectangle(cornerRadius: 12), isFocused: rowFocused)
        .accessibilityLabel(episodeLabel)
        .accessibilityHint("Choose a source for this episode")
        .accessibilityValue(isWatched ? "Watched" : (statusLabel ?? "Unwatched"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityAction(named: "Choose source", onSelect)
        .accessibilityAction(named: "Play", onPlay)
        .onKeyPress(.return) { onSelect(); return .handled }
        .accessibilityAction(named: Text(watchAction), onToggleWatched)
        .onKeyPress(.space) { onToggleWatched(); return .handled }
        .contextMenu { menuItems }
    }

    private func controls(statusWidth: CGFloat) -> some View {
        Group {
            if active {
                HStack(spacing: 0) {
                    iconButton("checkmark", label: watchAction, size: statusWidth / 3, action: onToggleWatched)
                        .focused($actionFocus, equals: .watched)
                    iconButton("play.fill", label: "Play", size: statusWidth / 3, action: onPlay)
                        .focused($actionFocus, equals: .play)
                    menu(size: statusWidth / 3)
                }
            } else {
                HStack(spacing: 5) {
                    if isWatched {
                        Image(systemName: "checkmark").font(.system(size: 11))
                    }
                    if let statusLabel { Text(statusLabel).font(.system(size: 12)).monospacedDigit() }
                    if selected {
                        Image(systemName: "sidebar.right").foregroundStyle(DetailPalette.ink)
                    }
                }
                .foregroundStyle(DetailPalette.secondary)
                .lineLimit(1)
                .accessibilityHidden(true)
            }
        }
    }

    private var statusLabel: String? {
        if isWatched { return "Watched" }
        guard progress > 0, let remaining,
              let time = DetailFormatting.episodeRuntime(Int(exactly: ceil(remaining / 60))) else { return nil }
        return "\(time) left"
    }

    private func still(width: CGFloat) -> some View {
        let height = width * 9 / 16
        return CachedImage(url: (video.thumbnail ?? fallbackImage).flatMap(URL.init(string:)),
                           contentMode: .fill, targetSize: CGSize(width: 176, height: 99),
                           placeholder: { DetailPalette.raised }, failure: { DetailPalette.raised })
            .frame(width: width, height: height)
            .blur(radius: blurred ? 14 : 0)
            .opacity(isWatched ? 0.5 : 1)
            .overlay(alignment: .bottom) {
                if progress > 0 {
                    GeometryReader { geometry in
                        Capsule().fill(.white.opacity(0.35))
                            .overlay(alignment: .leading) {
                                Capsule().fill(DetailPalette.progress)
                                    .frame(width: geometry.size.width * min(1, max(0, progress)))
                            }
                    }
                    .frame(height: 4)
                    .padding(9)
                }
            }
            .overlay {
                if active {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(.black.opacity(0.68), in: Circle())
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .accessibilityHidden(true)
    }

    private func iconButton(_ icon: String, label: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).frame(width: size, height: 34).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }

    private func menu(size: CGFloat) -> some View {
        Menu { menuItems } label: {
            Image(systemName: "ellipsis").frame(width: size, height: 34).contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .focused($actionFocus, equals: .more)
        .accessibilityLabel("Episode actions")
        .help("Episode actions")
    }

    @ViewBuilder private var menuItems: some View {
        let previous = previousAction()
        ForEach(EpisodeMenu.entries(isWatched: isWatched, previousAreWatched: previous?.areWatched)) { entry in
            Button(entry.title) {
                switch entry.action {
                case .toggleWatched: onToggleWatched()
                case .markPreviousWatched: previous?.perform()
                case .playManually: onSelect()
                case .play: onPlay()
                }
            }
        }
    }
}
