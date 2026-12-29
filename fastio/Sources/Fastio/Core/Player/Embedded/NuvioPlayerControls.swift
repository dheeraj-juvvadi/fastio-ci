// Native adaptation of PlayerControls, PlayerTimeline and PlayerControlActions.
// Nuvio Desktop 0.1.45-beta, GPL-3.0. Fastio, 2026-12-29.
// The original controller glyphs are attributed in Notices/NuvioDesktop.
import AppKit
import SwiftUI

@MainActor
enum NuvioPlayerGlyph {
    private static let names = ["play", "pause", "audio_filled", "subtitles", "episodes", "source", "aspect_ratio"]
    static let images: [String: NSImage] = Dictionary(uniqueKeysWithValues: names.compactMap { name -> (String, NSImage)? in
        let resource = "ic_player_" + name
        guard let url = Bundle.module.url(forResource: resource, withExtension: "svg", subdirectory: "Controller")
                ?? Bundle.module.url(forResource: resource, withExtension: "svg"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = true
        return (name, image)
    })
    static func image(_ asset: String?, fallback: String) -> Image {
        if let asset, let image = images[asset] { return Image(nsImage: image).renderingMode(.template) }
        return Image(systemName: fallback)
    }
}

/// Keep the hover wash, keyboard focus and selection local to the command.
private struct NuvioControlSurface: ViewModifier {
    let model: NuvioPlaybackModel
    var selected = false
    var top = false
    @State private var hovered = false
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced

    func body(content: Content) -> some View {
        let surface = selected ? Color.white : top ? Color.black.opacity(0.35) : Color.clear
        content
            .foregroundStyle(selected ? Color.black : Color.white)
            .tint(selected ? Color.black : Color.white)
            .background(surface, in: Capsule())
            .background(hovered && !selected ? Color.white.opacity(0.16) : .clear, in: Capsule())
            .overlay {
                if hovered && selected {
                    Capsule().strokeBorder(.black.opacity(0.18), lineWidth: 2).allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .focused($focused).focusEffectDisabled()
            .fFocusRing(Capsule(), isFocused: focused)
            .onHover { inside in
                guard hovered != inside else { return }
                hovered = inside
                if inside { model.pointerActivity() }
            }
            .animation(NuvioDesktop.tween(100, reduced: reduced), value: hovered)
            .animation(NuvioDesktop.tween(120, reduced: reduced), value: selected)
    }
}

private struct NuvioCommand {
    let symbol: String
    let name: String
    let asset: String?
    let value: String

    @MainActor
    init(_ action: NuvioPlayerAction, model: NuvioPlaybackModel) {
        let label: String
        var source: String?
        switch action {
        case .close: symbol = "arrow.backward"; label = "Back"
        case .lock:
            symbol = model.locked ? "lock.open.fill" : "lock.fill"
            label = model.locked ? "Unlock controls" : "Lock controls"
        case .playPause:
            source = model.paused ? "play" : "pause"
            symbol = model.paused ? "play.fill" : "pause.fill"
            label = model.paused ? "Play" : "Pause"
        case .backward: symbol = "gobackward.10"; label = "Back 10 seconds"
        case .forward: symbol = "goforward.10"; label = "Forward 10 seconds"
        case .next: symbol = "forward.end.fill"; label = "Next episode"
        case .audio: symbol = "speaker.wave.2.fill"; label = "Audio"; source = "audio_filled"
        case .subtitles: symbol = "captions.bubble.fill"; label = "Subtitles"; source = "subtitles"
        case .episodes: symbol = "rectangle.stack.fill"; label = "Episodes"; source = "episodes"
        case .sources: symbol = "cloud"; label = "Sources"; source = "source"
        case .chapters: symbol = "list.bullet"; label = "Chapters"
        case .speed: symbol = "speedometer"; label = "Speed"
        case .sizing: symbol = "aspectratio"; label = "Video sizing"; source = "aspect_ratio"
        case .info: symbol = "info.circle"; label = "Stream info"
        case .cache: symbol = "internaldrive"; label = "Cache"
        case .pip: symbol = "pip.enter"; label = "Picture in Picture"
        case .fullscreen:
            symbol = model.fullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
            label = model.fullscreen ? "Exit full screen" : "Full screen"
        case .more: symbol = "ellipsis"; label = "More actions"
        case .timer: symbol = "moon.zzz"; label = "Sleep timer"
        case .mute:
            let silent = model.muted || model.volume == 0
            symbol = silent ? "speaker.slash.fill" : model.volume < 50 ? "speaker.wave.1.fill" : "speaker.wave.2.fill"
            label = model.muted ? "Unmute" : "Mute"
        case .volume: symbol = "speaker.wave.3"; label = "Volume"
        case .runtime: symbol = "clock"; label = model.remaining ? "Show elapsed time" : "Show remaining time"
        }
        asset = source
        name = NuvioText.string(label)
        switch action {
        case .speed:
            let rate = model.rail?.holding == true ? model.prefs.holdToSpeedValue : model.speed
            value = PlayerInterfacePreferences.speedLabel(rate)
        case .sizing: value = NuvioText.string(model.sizing.rawValue)
        case .backward: value = "−10 s"
        case .forward: value = "+10 s"
        default: value = ""
        }
    }
}

private struct NuvioPlaybackButton: View {
    let model: NuvioPlaybackModel
    let action: NuvioPlayerAction
    let size: CGSize
    let icon: CGFloat
    var labeled = false
    var top = false

    private var selected: Bool {
        if action == model.menuAction || action == model.feedback { return true }
        switch action {
        case .playPause: return model.paused
        case .mute: return model.muted
        case .lock: return model.locked
        case .speed: return model.rail?.holding == true || model.speed != 1
        case .sizing: return model.sizing != .fit
        case .chapters: return model.chaptersShowing
        default: return false
        }
    }

    var body: some View {
        let command = NuvioCommand(action, model: model)
        let value = command.value
        let showValue = (model.feedback == action && !labeled) || (action == .speed && selected)
        Button { model.press(action) } label: {
            VStack(spacing: 3) {
                if showValue {
                    Text(value)
                        .font(NuvioDesktop.font(13, .semibold)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.65)
                        .frame(width: size.width - 6, height: icon)
                } else {
                    NuvioPlayerGlyph.image(command.asset, fallback: command.symbol)
                        .resizable().scaledToFit()
                        .frame(width: icon, height: icon)
                }
                if labeled {
                    Text(action == .sizing ? value : command.name)
                        .font(NuvioDesktop.font(11, .semibold)).lineLimit(1).minimumScaleFactor(0.75)
                        .frame(width: size.width - 4)
                }
            }
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(NuvioControlSurface(model: model, selected: selected, top: top))
        .accessibilityLabel(command.name).accessibilityValue(value)
        .accessibilityAddTraits(selected && action != .playPause ? .isSelected : [])
        .help(value.isEmpty ? command.name : "\(command.name) · \(value)")
    }
}

/// The level is driven by observed mpv state, including shortcuts and mute.
/// A fixed midpoint marks 100%. Only the deliberate boost range is warm.
private struct NuvioVolumeControl: View {
    let model: NuvioPlaybackModel
    let size: CGSize
    @State private var hovering = false
    @GestureState private var dragLevel: Double?
    @FocusState private var focused: Bool

    var body: some View {
        // Keep the knob under the pointer while queued mpv observations arrive.
        let level = dragLevel ?? model.volume
        let number = "\(Int(level.rounded()))%"
        let labelWidth: CGFloat = size.width >= 96 ? 44 : 0
        let width = size.width - labelWidth
        let track = max(1, width - 12)
        let amount = track * CGFloat(level / 200)
        let active = hovering || dragLevel != nil || focused
        let boost = level > 150 ? Color.red : Color.orange
        let tint = level > 100 && !model.muted ? boost : Color.white
        HStack(spacing: 0) {
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.28))
                Capsule().fill(.white).frame(width: min(track / 2, amount))
                if amount > track / 2 {
                    Capsule().fill(tint).frame(width: amount - track / 2).offset(x: track / 2)
                }
                Rectangle().fill(.white.opacity(0.8)).frame(width: 1, height: 10).offset(x: track / 2)
                Circle().fill(tint).frame(width: 12, height: 12).offset(x: amount - 6)
            }
            .frame(width: track, height: active ? 6 : 4)
            .opacity(model.muted ? 0.45 : 1)
            .frame(width: width, height: size.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($dragLevel) { drag, value, _ in
                    value = NuvioTransportLayout.volume(at: drag.location.x, width: width).rounded()
                }
                .onChanged { model.editVolume(NuvioTransportLayout.volume(at: $0.location.x, width: width)) }
                .onEnded { model.editVolume(NuvioTransportLayout.volume(at: $0.location.x, width: width), ended: true) })
            if labelWidth > 0 {
                Text(number).font(NuvioDesktop.font(13, .semibold)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.8).foregroundStyle(tint)
                    .frame(width: labelWidth, alignment: .trailing)
            }
        }
        .frame(width: size.width, height: size.height)
        .onHover { if hovering != $0 { hovering = $0 } }
        .focusable().focused($focused).focusEffectDisabled()
        .fFocusRing(RoundedRectangle(cornerRadius: 8), isFocused: focused)
        .onKeyPress(.leftArrow) { model.editVolume(model.volume - 5, ended: true); return .handled }
        .onKeyPress(.rightArrow) { model.editVolume(model.volume + 5, ended: true); return .handled }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(NuvioText.string("Volume"))
        .accessibilityValue(model.muted ? NuvioText.string("Muted") : number)
        .accessibilityAdjustableAction { direction in
            model.editVolume(model.volume + (direction == .increment ? 5 : -5), ended: true)
        }
        .help("\(NuvioText.string("Volume")) · \(number)")
    }
}

struct NuvioPlayerControls: View {
    let model: NuvioPlaybackModel
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        GeometryReader { proxy in
            let metrics = NuvioPlayerMetrics(proxy.size)
            ZStack(alignment: .topLeading) {
                if model.pauseCard {
                    NuvioPauseDetails(model: model, metrics: metrics)
                        .transition(.opacity)
                } else if !model.sheetOpen && (model.rail?.panel != true || model.menuAction != nil) {
                    controls(metrics)
                        .allowsHitTesting(!model.chaptersShowing && model.menuAction == nil)
                        .accessibilityHidden(model.chaptersShowing || model.menuAction != nil)
                }
                if model.chaptersShowing {
                    chapterList(metrics)
                        .transition(reduced ? .opacity : .move(edge: .trailing).combined(with: .opacity))
                }
            }
            .foregroundStyle(.white)
            .frame(width: proxy.size.width, height: proxy.size.height)
            .animation(NuvioDesktop.tween(200, reduced: reduced), value: model.pauseCard)
            .animation(NuvioDesktop.tween(model.chaptersShowing ? 250 : 200, reduced: reduced), value: model.chaptersShowing)
        }
        .preferredColorScheme(.dark)
    }

    private func controls(_ m: NuvioPlayerMetrics) -> some View {
        let layout = model.transport(m)
        let toolbar = m.toolbar(locked: model.locked)
        let frames = model.locked ? toolbar : toolbar.merging(layout.frames) { first, _ in first }
        let order: [NuvioPlayerAction] = [.close, .pip, .fullscreen, .lock] + layout.direct + [.more, .runtime, .mute, .volume]
        return ZStack(alignment: .topLeading) {
            LinearGradient(colors: [.black.opacity(0.54), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: min(154 * m.scale, m.centerY))
                .allowsHitTesting(false)
            if !model.locked {
                LinearGradient(colors: [.clear, .black.opacity(0.84)], startPoint: .top, endPoint: .bottom)
                    .frame(height: min(285 * m.scale, m.centerY))
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .allowsHitTesting(false)
                if model.menuAction == nil {
                    details(m).allowsHitTesting(false)
                    if !model.warnings.isEmpty {
                        warnings(m)
                            .padding(.leading, m.inset).padding(.top, m.vertical + m.topEdge + 14)
                            .allowsHitTesting(false)
                    }
                }
                rail(m)
            }
            ForEach(order) { action in
                if let frame = frames[action] {
                    control(action, in: frame, metrics: m, layout: layout, top: toolbar[action] != nil)
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                }
            }
        }
        .frame(width: m.viewport.width, height: m.viewport.height, alignment: .topLeading)
        .environment(\.layoutDirection, .leftToRight)
        .onChange(of: frames, initial: true) { _, targets in
            if !model.stopped { model.hitAreas = targets }
        }
        .onDisappear { model.hitAreas.removeAll() }
    }

    @ViewBuilder private func details(_ m: NuvioPlayerMetrics) -> some View {
        let lift = m.previewLift(model.rail)
        let width = m.titleWidth(upNext: model.upNextVisible)
        let bottom = m.metadataBottom + lift
        let available = m.centerY - bottom
        if width >= 120, available >= m.title * 1.4 {
            VStack(alignment: .leading, spacing: 4 * m.scale) {
                if model.opening && model.prefs.showPlayerLoadingStatus && (model.rail?.seconds ?? 0) == 0 {
                    HStack(spacing: 8) {
                        Text(NuvioText.string(model.openingStatus))
                        if let progress = model.openingProgress {
                            Text("\(Int(progress * 100))%").monospacedDigit()
                        }
                    }
                    .font(NuvioDesktop.font(14, .semibold)).foregroundStyle(.white.opacity(0.84))
                }
                Text(model.title)
                    .font(NuvioDesktop.font(m.title, .bold)).lineLimit(1).layoutPriority(1)
                if available > 64, let code = model.episodeCode {
                    Text([code, model.episodeTitle].compactMap { $0 }.joined(separator: "  ·  "))
                        .font(NuvioDesktop.font(m.episode, .semibold)).lineLimit(1)
                        .foregroundStyle(.white.opacity(0.9))
                }
                if lift == 0 {
                    NuvioPlayerBadges(playback: model.technicalText, metadata: model.badgeMetadata)
                    if model.prefs.showsChapterTitle, let index = model.chapterIndex {
                        Text(chapterName(index)).font(NuvioDesktop.font(13))
                            .lineLimit(1).foregroundStyle(.white.opacity(0.8))
                    }
                }
            }
            .environment(\.layoutDirection, direction)
            .frame(width: width, alignment: .leading)
            .frame(maxHeight: available, alignment: .bottom)
            .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
            .padding(.leading, m.inset).padding(.bottom, bottom)
            .frame(maxHeight: .infinity, alignment: .bottom)
        }
    }

    private func rail(_ m: NuvioPlayerMetrics) -> some View {
        let duration = model.rail?.duration ?? 0
        let elapsed = model.rail?.seconds ?? 0
        let chapters = model.chapters
        let position = duration > 0 ? m.railWidth * min(1, elapsed / duration) : 0
        let buffer = duration > 0 ? m.railWidth * min(1, (model.position + model.buffered) / duration) : 0
        return ZStack(alignment: .leading) {
            Color.white.opacity(0.26)
            Color.white.opacity(0.34).frame(width: max(0, buffer))
            Theme.accentFill.frame(width: max(0, position))
            if duration > 0 && model.prefs.chaptersEnabled {
                Canvas { context, size in
                    var marks = Path()
                    for chapter in chapters.dropFirst() where chapter.time < duration {
                        let x = size.width * chapter.time / duration
                        marks.addRect(CGRect(x: x - m.scale, y: 0, width: 2 * m.scale, height: size.height))
                    }
                    context.fill(marks, with: .color(.black.opacity(0.6)))
                }
            }
        }
        .frame(width: m.railWidth, height: m.railHeight)
        .clipShape(Capsule())
        .overlay(alignment: .leading) {
            if duration > 0 {
                Circle().fill(.white).frame(width: 14, height: 14).offset(x: position - 7)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(NuvioText.string("Seek position"))
        .accessibilityValue(NuvioPlayerMetrics.clock(elapsed))
        .accessibilityAdjustableAction { step in model.press(step == .increment ? .forward : .backward) }
        .position(x: m.viewport.width / 2, y: m.railY)
    }

    @ViewBuilder private func control(_ action: NuvioPlayerAction, in frame: CGRect,
                                      metrics m: NuvioPlayerMetrics, layout: NuvioTransportLayout,
                                      top: Bool) -> some View {
        switch action {
        case .more:
            overflow(layout)
        case .runtime:
            let position = model.rail?.previewTime ?? model.rail?.seconds ?? 0
            let clock = NuvioPlayerMetrics.runtime(position: position, duration: model.rail?.duration ?? 0,
                                                   remaining: model.remaining)
            Button { model.press(.runtime) } label: {
                Text(clock).font(NuvioDesktop.font(m.time)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.65)
                    .frame(width: frame.width, height: frame.height).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .modifier(NuvioControlSurface(model: model))
            .accessibilityLabel(NuvioCommand(.runtime, model: model).name)
            .accessibilityValue(clock)
        case .volume:
            NuvioVolumeControl(model: model, size: frame.size)
        default:
            let labeled = layout.labelsVisible && layout.direct.contains(action)
            let icon = top ? m.topEdge * 0.47 : action == .playPause ? frame.width - 2 * m.playPadding : m.icon
            NuvioPlaybackButton(model: model, action: action, size: frame.size,
                                icon: labeled ? m.icon : icon, labeled: labeled, top: top)
        }
    }

    private func overflow(_ layout: NuvioTransportLayout) -> some View {
        let command = NuvioCommand(.more, model: model)
        let holding = model.rail?.holding == true && layout.overflow.contains(.speed)
        let selected = model.menuAction.map { layout.overflow.contains($0) } ?? false
        let feedback = model.feedback.flatMap { layout.overflow.contains($0) ? $0 : nil }
        let status = feedback ?? (holding ? NuvioPlayerAction.speed : nil)
        return Menu {
            ForEach(layout.overflow) { action in
                if action == .timer {
                    Divider()
                    PlayerSleepTimerMenu(timer: model.timer) { [weak model] in
                        guard let model, model.current else { return }
                        model.player?.setProperty("pause", "yes")
                    }
                } else {
                    let item = NuvioCommand(action, model: model)
                    Button { model.press(action) } label: {
                        Label(item.name, systemImage: item.symbol)
                    }
                }
            }
        } label: {
            Group {
                if let status {
                    Text(NuvioCommand(status, model: model).value)
                        .font(NuvioDesktop.font(13, .semibold)).lineLimit(1).minimumScaleFactor(0.7)
                } else {
                    Image(systemName: command.symbol).font(.system(size: 20, weight: .semibold))
                }
            }
            .frame(width: layout.edge, height: layout.edge).contentShape(Rectangle())
        }
        .menuIndicator(.hidden).menuStyle(.borderlessButton)
        .modifier(NuvioControlSurface(model: model, selected: selected || status != nil))
        .accessibilityLabel(command.name).help(command.name)
    }

    private func chapterName(_ index: Int) -> String {
        guard model.chapters.indices.contains(index) else { return "" }
        let label = model.chapters[index].title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return label.isEmpty ? "\(NuvioText.string("Chapter")) \(index + 1)" : label
    }

    private func chapterList(_ m: NuvioPlayerMetrics) -> some View {
        let s = m.scale
        return ZStack(alignment: .trailing) {
            Color.black.opacity(0.34).onTapGesture { model.setChapters(false) }
            VStack(spacing: 16 * s) {
                PlayerPanelHeader(text: "Chapters", scale: s, close: { model.setChapters(false) })
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 12 * s) {
                            ForEach(model.chapters.indices, id: \.self) { index in
                                let row = model.chapters[index]
                                let isActive = model.chapterIndex == index
                                Button { model.select(row) } label: {
                                    HStack(spacing: 12 * s) {
                                        Text(NuvioPlayerMetrics.clock(row.time))
                                            .font(NuvioDesktop.font(14 * s)).monospacedDigit()
                                            .foregroundStyle(Theme.ink2)
                                        Text(chapterName(index)).font(NuvioDesktop.font(16 * s))
                                            .foregroundStyle(Theme.ink).lineLimit(2)
                                        Spacer()
                                        if isActive { Image(systemName: "play.fill").foregroundStyle(Theme.lamp) }
                                    }
                                    .padding(16 * s).contentShape(Rectangle())
                                    .background(Theme.backgroundCard, in: RoundedRectangle(cornerRadius: 16 * s))
                                }.buttonStyle(.plain).id(index)
                            }
                        }
                    }
                    .onAppear { if let current = model.chapterIndex { reader.scrollTo(current, anchor: .top) } }
                }
            }
            .padding(24 * s).frame(width: min(480 * s, m.viewport.width * 0.5))
            .frame(maxHeight: .infinity)
            .background(Theme.backgroundElevated)
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 16 * s, bottomLeadingRadius: 16 * s))
        }
        .onExitCommand { model.setChapters(false) }
        .accessibilityAction(.escape) { model.setChapters(false) }
    }

    private func warnings(_ m: NuvioPlayerMetrics) -> some View {
        HStack(spacing: 14 * m.scale) {
            RoundedRectangle(cornerRadius: 2).fill(.white).frame(width: 4 * m.scale)
            VStack(alignment: .leading, spacing: 4 * m.scale) {
                ForEach(model.warnings) { warning in
                    Text("\(NuvioText.string(warning.label)) · \(NuvioText.string(warning.severity))")
                        .font(NuvioDesktop.font(14 * m.scale, .semibold)).shadow(radius: 3)
                }
            }
        }.fixedSize().transition(.opacity)
    }
}

private struct NuvioPauseDetails: View {
    let model: NuvioPlaybackModel
    let metrics: NuvioPlayerMetrics

    var body: some View {
        let s = metrics.scale
        ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: [.black.opacity(0.9), .black.opacity(0.52), .clear],
                           startPoint: .bottomLeading, endPoint: .topTrailing)
            VStack(alignment: .leading, spacing: 12 * s) {
                Text(NuvioText.string("You're watching")).font(NuvioDesktop.font(16 * s))
                    .foregroundStyle(.white.opacity(0.78))
                Text(model.title)
                    .font(NuvioDesktop.font(metrics.compact ? 32 : 46, .bold))
                    .lineLimit(2).minimumScaleFactor(0.7)
                if let code = model.episodeCode {
                    Text([code, model.episodeTitle].compactMap { $0 }.joined(separator: "  ·  "))
                        .font(NuvioDesktop.font(17 * s, .semibold)).lineLimit(2)
                }
                if let synopsis = model.overview, !synopsis.isEmpty {
                    Text(synopsis).font(NuvioDesktop.font(16 * s)).lineSpacing(4 * s)
                        .lineLimit(metrics.viewport.height < 550 ? 3 : 5).foregroundStyle(.white.opacity(0.87))
                }
                if let source = model.pausedSource {
                    Text(source).font(NuvioDesktop.font(13)).lineLimit(1)
                        .truncationMode(.middle).foregroundStyle(.white.opacity(0.72))
                }
            }
            .frame(width: min(640, metrics.viewport.width * 0.45), alignment: .leading)
            .padding(.leading, metrics.inset)
            .padding(.bottom, metrics.viewport.height * 0.09)
        }
        .allowsHitTesting(false)
    }
}
