// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// See fastio/Notices/NuvioDesktop. DesktopDetailHero.kt and DetailActionButtons.kt.
import AppKit
import SwiftUI

extension EnvironmentValues {
    /// The title Play belongs to, for the action row inside its hero.
    @Entry var detailPlayItem: MediaItem? = nil
}

struct NuvioDetailHero<Actions: View>: View {
    let item: MediaItem
    let scale: CGFloat
    let availableWidth: CGFloat
    let seasons: Int
    let certification: String?
    let settings: MetaScreenSettings
    let loading: Bool
    @ViewBuilder var actions: () -> Actions
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var width: CGFloat { max(1, min(availableWidth, 700 * scale)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NuvioDetailMark(title: item.name, logo: item.logo,
                            size: CGSize(width: min(560 * scale, width), height: 120 * scale),
                            titleSize: 48 * scale, centered: false)
            meta.frame(height: 24 * scale).padding(.top, 20 * scale)
            Text((item.genres ?? []).prefix(4).joined(separator: " • "))
                .font(NuvioDesktop.font(14 * scale, .semibold)).foregroundStyle(Theme.ink2)
                .lineLimit(1).frame(height: 18 * scale).padding(.top, 12 * scale)
            if settings.isEnabled(.overview) {
                Group {
                    if let description = item.description, !description.isEmpty {
                        Button {
                            withAnimation(NuvioDesktop.tween(220, reduced: reduced)) { expanded.toggle() }
                        } label: {
                            Text(description).font(NuvioDesktop.font(16 * scale)).lineSpacing(2 * scale)
                                .multilineTextAlignment(.leading).lineLimit(expanded ? nil : 4)
                                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).padding(.top, 16 * scale)
                        .accessibilityHint(expanded ? "Collapse description" : "Expand description")
                        .contextMenu {
                            Button("Copy description") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(description, forType: .string)
                            }
                        }
                    } else if loading {
                        DetailLoadingShape().frame(maxWidth: 420 * scale).frame(height: 14 * scale).padding(.top, 16 * scale)
                    } else {
                        Color.clear.frame(height: 0)
                    }
                }
                .frame(minHeight: 112 * scale, maxHeight: expanded ? nil : 112 * scale, alignment: .topLeading)
            }
            if settings.isEnabled(.actions) {
                actions().environment(\.detailPlayItem, item)
                    .frame(maxWidth: 520 * scale).padding(.top, 28 * scale)
            }
        }
        .foregroundStyle(Theme.ink)
        .frame(width: width, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 40 * scale)
    }

    private var meta: some View {
        HStack(spacing: 16 * scale) {
            if let release = DetailFormatting.releaseLine(item), !release.isEmpty { Text(String(release.prefix(4))) }
            if seasons > 0 { Text(seasons == 1 ? "1 Season" : "\(seasons) Seasons") }
            if let runtime = DetailFormatting.runtimeLabel(item.runtime), !runtime.isEmpty { Text(runtime) }
            if let certification, !certification.isEmpty {
                Text(certification).font(NuvioDesktop.font(12 * scale, .semibold))
                    .foregroundStyle(Theme.ink2).padding(.horizontal, 8 * scale).padding(.vertical, 2 * scale)
                    .overlay { RoundedRectangle(cornerRadius: 6 * scale).strokeBorder(Theme.ink.opacity(0.35)) }
            }
            if settings.showOverallRatings, let rating = item.rating, rating.isFinite, rating > 0 {
                HStack(spacing: 4 * scale) {
                    NuvioIMDbBadge(scale: scale)
                    Text(String(format: "%.1f", rating)).font(NuvioDesktop.font(14 * scale, .bold))
                        .foregroundStyle(Color(hex: "F5C518"))
                }
            }
        }
        .font(NuvioDesktop.font(16 * scale, .bold))
        .lineLimit(1).minimumScaleFactor(0.8).accessibilityElement(children: .combine)
    }
}

struct NuvioDetailActions: View {
    let actions: DetailActionRow
    let scale: CGFloat
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.detailFocus) private var pageFocus
    @Environment(\.detailPlayItem) private var item
    @FocusState private var localFocus: DetailFocus?
    private var binding: FocusState<DetailFocus?>.Binding { pageFocus ?? $localFocus }
    private var focus: DetailFocus? { binding.wrappedValue }

    private var duration: Animation? { NuvioDesktop.tween(240, reduced: reduced) }
    private var side: CGFloat { 56 * scale }
    private var enabled: Bool { actions.hasPlaybackTarget && !actions.isStarting }

    /// The saved time is shown only when Play resumes the title's newest row.
    /// Shuffle chooses its own episode, so there is no source to warm for it.
    private var playPreheat: ControlPreheat? {
        guard let item, !actions.shuffleEnabled else { return nil }
        return ControlPreheat.title(item, resumes: actions.playSubtitle != nil,
                                    on: "title-page/" + HomeHeroEntry.id(for: item), scope: .current)
    }

    var body: some View {
        HStack(spacing: 0) {
            play
                .padding(.trailing, 12 * scale)
            if let shuffle = actions.onShuffle {
                action(.shuffle, "shuffle", actions.shuffleEnabled ? "Stop shuffle" : "Shuffle",
                       selected: actions.shuffleEnabled, pinned: actions.shuffleEnabled, perform: shuffle)
            }
            action(.watched, actions.isWatched ? "checkmark.circle.fill" : "checkmark.circle",
                   actions.isWatched ? "Mark unwatched" : "Mark watched", selected: actions.isWatched,
                   perform: actions.onWatched)
                .disabled(!actions.watchedEnabled)
            action(.save, actions.isSaved ? "checkmark" : "plus",
                   actions.isSaved ? "Remove from library" : "Add to library", selected: actions.isSaved,
                   perform: actions.onSave)
                .contextMenu { actions.overflowItems }
            Button {
                withAnimation(duration) { expanded.toggle() }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 21 * scale, weight: .bold))
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .foregroundStyle(expanded ? Theme.canvas : Theme.ink)
                    .frame(width: side, height: side).contentShape(Circle())
                    .background(expanded ? Theme.ink : Theme.raised.opacity(0.82), in: Circle())
            }
            .buttonStyle(.plain).focusEffectDisabled().focused(binding, equals: .more)
            .fFocusRing(Circle(), isFocused: focus == .more)
            .accessibilityLabel(NuvioText.string("More actions")).help("More actions")
            .contextMenu { actions.overflowItems }
        }
        .frame(maxWidth: 520 * scale).frame(height: side)
        .onKeyPress(.escape) {
            guard expanded else { return .ignored }
            withAnimation(duration) { expanded = false }
            binding.wrappedValue = .more
            return .handled
        }
    }

    private var play: some View {
        HStack(spacing: 0) {
            Button(action: actions.onPlay) {
                HStack(spacing: 8 * scale) {
                    if actions.isStarting { FLoader(tint: Theme.canvas) }
                    else { Image(systemName: "play.fill").font(.system(size: 17 * scale)) }
                    Text(actions.hasPlaybackTarget ? actions.playLabel : "Playback unavailable")
                        .font(NuvioDesktop.font(16 * scale, .semibold)).lineLimit(1).minimumScaleFactor(0.8)
                    if let time = actions.playSubtitle {
                        Text(time).font(NuvioDesktop.font(14 * scale)).monospacedDigit().lineLimit(1)
                    }
                }
                .padding(.leading, 14 * scale).padding(.trailing, 8 * scale)
                .frame(maxWidth: .infinity).frame(height: side)
                .foregroundStyle(actions.hasPlaybackTarget ? Theme.canvas : Theme.ink.opacity(0.38))
                .contentShape(DetailSplitSegmentShape(isLeading: true, innerRadius: 0))
            }
            .buttonStyle(.plain).focusEffectDisabled().focused(binding, equals: .play)
            .fFocusRing(DetailSplitSegmentShape(isLeading: true), isFocused: focus == .play)
            .preheatTarget(playPreheat)
            .disabled(!enabled)
            .accessibilityIdentifier("details-play")
            .accessibilityValue(actions.playSubtitle ?? "")
            .keyboardShortcut(actions.acceptsReturn && enabled && (focus == nil || focus == .play)
                              ? KeyboardShortcut(.return, modifiers: []) : nil)

            Rectangle().fill(Theme.canvas.opacity(0.24)).frame(width: 1, height: side * 0.55)

            Button(action: actions.onSources) {
                Image(systemName: "chevron.down").font(.system(size: 14 * scale, weight: .semibold))
                    .foregroundStyle(actions.hasPlaybackTarget ? Theme.canvas : Theme.ink)
                    .frame(width: side, height: side)
                    .contentShape(DetailSplitSegmentShape(isLeading: false, innerRadius: 0))
            }
            .buttonStyle(.plain).focusEffectDisabled().focused(binding, equals: .sources)
            .fFocusRing(DetailSplitSegmentShape(isLeading: false), isFocused: focus == .sources)
            .accessibilityIdentifier("details-sources")
            .accessibilityLabel(NuvioText.string(actions.sourcesOpen ? "Close sources" : "Choose source"))
            .help(actions.sourcesOpen ? "Close sources" : "Choose source")
            .onKeyPress(keys: [.return], phases: .down) { _ in
                guard focus == .sources else { return .ignored }
                actions.onSources()
                return .handled
            }
        }
        .background(actions.hasPlaybackTarget ? Theme.ink : Theme.raised, in: Capsule())
        .contextMenu {
            Button(actions.sourcesOpen ? "Close sources" : "Choose source", action: actions.onSources)
            Divider()
            actions.overflowItems
        }
    }

    private func action(_ key: DetailFocus, _ icon: String, _ title: String, selected: Bool = false,
                        pinned: Bool = false, perform: @escaping () -> Void) -> some View {
        let visible = expanded || pinned
        return Button(action: perform) {
            Image(systemName: icon).font(.system(size: 20 * scale, weight: .medium))
                .foregroundStyle(selected ? Theme.canvas : Theme.ink)
                .frame(width: side, height: side)
                .background(selected ? Theme.ink : Theme.raised.opacity(0.82), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain).focusEffectDisabled().focused(binding, equals: key)
        .fFocusRing(Circle(), isFocused: focus == key)
        .accessibilityLabel(NuvioText.string(title)).accessibilityHidden(!visible).help(NuvioText.string(title))
        .disabled(!visible).allowsHitTesting(visible)
        .opacity(visible ? 1 : 0).scaleEffect(visible || reduced ? 1 : 0.82)
        .frame(width: visible ? side : 0, height: side)
        .padding(.trailing, visible ? 12 * scale : 0)
    }
}

/// The picture is shared with Sources. Only the optional trailer belongs to
/// the scrolling hero and is removed when the page loses playback ownership.
struct NuvioDetailTrailer: View {
    let layout: NuvioHeroLayout
    let trailer: String?
    let muted: Bool
    @Binding var ready: Bool
    @Binding var finished: Bool
    @Environment(\.railWidth) private var rail
    @Environment(\.scenePhase) private var scenePhase
    @VisibleArtworkRevision private var revision

    var body: some View {
        let active = scenePhase == .active && revision != nil ? trailer : nil
        ZStack(alignment: .topLeading) {
            if let active {
                HomeTrailerPlayer(videoID: active, muted: muted, onPlaying: {
                    if active == trailer && !ready { ready = true }
                }, onFinish: {
                    if !finished { finished = true }
                    if ready { ready = false }
                })
                .id(active)
                .frame(width: layout.width + rail, height: layout.backdropHeight)
                .overlay { NuvioHeroGradients(color: Theme.canvas, scale: layout.scale).opacity(0.3) }
                .offset(x: -rail).opacity(ready ? 1 : 0)
                .animation(NuvioDesktop.tween(300), value: ready)
                .accessibilityHidden(true).allowsHitTesting(false)
            }
        }
        .frame(width: layout.width, height: layout.backdropHeight, alignment: .topLeading)
        .onChange(of: active) { _, _ in if ready { ready = false } }
    }
}

/// Keep the source file's transparent margin. Reusing the image pipeline
/// avoids the second crop, bitmap copy and optical resize of classic titles.
struct NuvioDetailMark: View {
    let title: String
    let logo: String?
    let size: CGSize
    let titleSize: CGFloat
    let centered: Bool
    @ObservedObject private var appearance = AppearanceStore.shared

    var body: some View {
        let url = DetailArtworkChoice.url(appearance.settings.titleDisplay.artwork(logo))
        CachedImage(url: url, contentMode: .fit, targetSize: size, focus: centered ? .center : .leading) {
            fallback
        } failure: {
            fallback
        }
        .frame(width: size.width, height: size.height, alignment: centered ? .center : .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isHeader)
    }

    private var fallback: some View {
        Text(title).font(NuvioDesktop.font(titleSize, .bold))
            .foregroundStyle(Theme.ink).lineLimit(3).minimumScaleFactor(0.55)
            .multilineTextAlignment(centered ? .center : .leading)
            .shadow(color: .black.opacity(0.6), radius: 4, y: 2)
    }
}

struct NuvioDetailBackButton: View {
    let scale: CGFloat
    let padding: CGFloat
    let back: () -> Void

    var body: some View {
        NuvioDetailTool(icon: "arrow.backward", label: "Back", scale: scale, action: back)
            .padding(.leading, padding).padding(.top, 32 * scale)
    }
}

/// The trailing tools travel with the hero. Back is pinned by the owning page.
struct NuvioDetailHeroTools: View {
    let scale: CGFloat
    @Binding var muted: Bool
    let showMute: Bool

    var body: some View {
        HStack(spacing: 12 * scale) {
            if showMute {
                NuvioDetailTool(icon: muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                label: muted ? "Unmute" : "Mute", scale: scale) { muted.toggle() }
            }
            NuvioDetailTool(icon: "viewfinder", label: "Toggle full screen", scale: scale) {
                NSApp.keyWindow?.toggleFullScreen(nil)
            }
        }
        .padding(.top, 32 * scale)
    }
}

private struct NuvioDetailTool: View {
    let icon: String
    let label: String
    let scale: CGFloat
    let action: () -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        let isBack = icon == "arrow.backward"
        Button(action: action) {
            Image(systemName: icon).font(.system(size: (isBack ? 20 : 22) * scale, weight: .medium))
                .frame(width: 48 * scale, height: 48 * scale)
                .foregroundStyle(Theme.ink)
                .background(isBack ? Color.black.opacity(0.34) : Theme.surface.opacity(0.82), in: Circle())
                .background(.white.opacity(hovering ? 0.22 : 0), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain).focused($focused).focusEffectDisabled()
        .fFocusRing(Circle(), isFocused: focused)
        .onHomeHover { if hovering != $0 { hovering = $0 } }
        .accessibilityLabel(NuvioText.string(label)).help(NuvioText.string(label))
    }
}
