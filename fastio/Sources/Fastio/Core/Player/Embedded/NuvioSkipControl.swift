// Nuvio Desktop 0.1.44-beta SkipIntroButton.kt, adapted to SwiftUI by
// Fastio, 2026-12-21. GPL-3.0. See Notices/NuvioDesktop.
import SwiftUI
import Observation

struct NuvioSkipInterval: Equatable {
    let payload: String
    let category: String

    init?(_ text: String) {
        guard text.utf8.count <= 128 else { return nil }
        let fields = text.split(separator: "|", omittingEmptySubsequences: false)
        guard fields.count == 3, let start = Double(fields[0]), let end = Double(fields[1]),
              start.isFinite, end.isFinite, start >= 0, end > start, !fields[2].isEmpty else { return nil }
        switch fields[2].lowercased() {
        case "intro", "op", "mixed-op": category = "Skip intro"
        case "outro", "ed", "mixed-ed", "credits": category = "Skip outro"
        case "recap": category = "Skip recap"
        case "movie-credits": category = "Skip credits"
        default: category = "Skip"
        }
        payload = text
    }
}

/// Time only advances while playback controls are out of the way. Updating an
/// interval of the same kind refreshes its target without restarting the clock.
struct NuvioSkipClock: Equatable {
    static let lifetime = 10.0
    private(set) var interval: NuvioSkipInterval?
    private(set) var elapsed: Double = 0
    private(set) var started: Double?
    private(set) var controls = true
    private(set) var dismissed = false

    var showing: Bool { interval != nil && !dismissed && (controls || elapsed < Self.lifetime) }

    mutating func update(interval: NuvioSkipInterval?, controls: Bool, now: Double) {
        if interval?.category != self.interval?.category {
            elapsed = 0
            dismissed = false
        } else if let started {
            elapsed = min(Self.lifetime, elapsed + max(0, now - started))
        }
        self.interval = interval
        self.controls = controls
        started = showing && !controls ? now : nil
    }

    mutating func take() -> String? {
        guard showing, let target = interval else { return nil }
        started = nil
        dismissed = true
        return target.payload
    }
}

@MainActor @Observable
final class NuvioSkipControl {
    private(set) var clock = NuvioSkipClock()
    @ObservationIgnored private var deadline: Task<Void, Never>?
    @ObservationIgnored var hitArea = CGRect.zero
    @ObservationIgnored var available = false
    @ObservationIgnored private var controls = true
    @ObservationIgnored private var floating = false

    func setControls(_ value: Bool) {
        controls = value
        update(clock.interval)
    }

    func setFloating(_ value: Bool) {
        if floating != value { hitArea = .zero }
        floating = value
        update(clock.interval)
    }

    func update(_ interval: NuvioSkipInterval?) {
        let visible = controls && !floating
        guard clock.interval != interval || clock.controls != visible else { return }
        advance(interval, controls: visible)
    }

    private func advance(_ interval: NuvioSkipInterval?, controls: Bool) {
        deadline?.cancel()
        deadline = nil
        var next = clock
        next.update(interval: interval, controls: controls, now: ProcessInfo.processInfo.systemUptime)
        if next != clock { clock = next }
        if next.started != nil {
            let delay = NuvioSkipClock.lifetime - next.elapsed
            deadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self, !Task.isCancelled, self.clock == next else { return }
                self.advance(next.interval, controls: next.controls)
            }
        }
    }

    func take() -> String? {
        guard clock.showing else { return nil }
        hitArea = .zero
        deadline?.cancel()
        deadline = nil
        return clock.take()
    }

    func reset() {
        deadline?.cancel()
        deadline = nil
        available = false
        hitArea = .zero
        if clock != NuvioSkipClock() { clock = NuvioSkipClock() }
    }
}

extension NuvioPlaybackModel {
    /// The OSC owns Up Next in the same trailing region. Suppress any
    /// lingering Skip prompt until the screen is available to it again.
    func showsSkip(floating: Bool) -> Bool {
        guard skip.clock.showing, !locked, !stopped else { return false }
        if floating { return true }
        return !pauseCard && !chaptersShowing && !sheetOpen && menuAction == nil && !upNextVisible
            && rail?.panel != true && rail?.hovering != true && rail?.dragging != true
    }
}

struct NuvioSkipButton: View {
    let model: NuvioPlaybackModel
    var floating = false
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var hovered = false
    @FocusState private var focused: Bool

    var body: some View {
        GeometryReader { geometry in
            let showing = model.showsSkip(floating: floating)
            let metrics = NuvioPlayerMetrics(geometry.size)
            let scale = floating ? 0.85 : metrics.scale
            let frame = metrics.skipFrame(floating: floating)
            let shape = RoundedRectangle(cornerRadius: 12 * scale)
            ZStack(alignment: .topLeading) {
                if showing, let interval = model.skip.clock.interval {
                    Button {
                        guard model.current, model.showsSkip(floating: floating), let target = model.skip.take() else { return }
                        if !floating { model.interacted() }
                        model.player?.scriptMessage("fastio-desktop-action", "skip|" + target)
                    } label: {
                        HStack(spacing: 8 * scale) {
                            Image(systemName: "forward.end.fill")
                                .font(.system(size: 15 * scale)).frame(width: 20 * scale, height: 20 * scale)
                            Text(NuvioText.string(interval.category))
                                .font(NuvioDesktop.font(14 * scale, .semibold)).lineLimit(1).minimumScaleFactor(0.75)
                        }
                        .padding(.horizontal, 10 * scale)
                        .frame(width: frame.width, height: frame.height)
                        .background(hovered ? Color.white : Color.black.opacity(0.65))
                        .overlay(alignment: .bottom) {
                            if model.skip.clock.started != nil {
                                SkipProgress(clock: model.skip.clock)
                                    .frame(height: 3 * scale)
                            }
                        }
                        .foregroundStyle(hovered ? Color.black : Color.white)
                        .clipShape(shape).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focused($focused).focusEffectDisabled().fFocusRing(shape, isFocused: focused)
                    .onHover { if hovered != $0 { hovered = $0 } }
                    .animation(NuvioDesktop.tween(100, reduced: reduced), value: hovered)
                    .position(x: frame.midX, y: frame.midY)
                    .transition(.opacity)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            .environment(\.layoutDirection, .leftToRight)
            .onChange(of: showing ? frame : .zero, initial: true) { _, target in
                model.skip.hitArea = target
                if target.isEmpty { hovered = false }
            }
            .onDisappear { if model.skip.hitArea == frame { model.skip.hitArea = .zero } }
            .animation(NuvioDesktop.tween(140, reduced: reduced), value: showing)
        }
    }

    /// SwiftUI interpolates one bounded animation. No repeating observer runs
    /// during ordinary playback or while this prompt is hidden.
    private struct SkipProgress: View {
        let clock: NuvioSkipClock
        @State private var done = false
        var body: some View {
            let fraction = clock.elapsed / NuvioSkipClock.lifetime
            Color.white.opacity(0.15)
                .overlay(alignment: .leading) {
                    Color(white: 30 / 255).opacity(0.85)
                        .scaleEffect(x: done ? 1 : fraction, y: 1, anchor: .leading)
                }
                .onAppear {
                    withAnimation(.linear(duration: NuvioSkipClock.lifetime - clock.elapsed)) { done = true }
                }
        }
    }
}
