import SwiftUI

// SwiftUI port of Rare UI's ai-status (https://rareui.com).
// Copyright (c) 2026 Swami Malode. Licence notice: RareUINotice.swift.

/// A one-line status for work in progress: "Finding a source · 3s".
/// While active, a highlight sweeps across the words every 1.6 s. A new
/// label rises in from below through a slight blur as the old one lifts
/// away; a new icon turns in from small. When the work ends, the sweep
/// stops and the timer holds its final time.
struct StatusLine: View {
    let label: String
    var icon: String? = nil
    var active = true
    /// Appends the seconds since this status became active.
    var timer = false
    var size: CGFloat = 13
    var weight: JBSWeight = .semibold
    var ink: Color = Theme.ink2
    var shine: Color = Theme.ink

    @Environment(\.motionPolicy) private var motion
    @State private var startedAt = Date()
    @State private var stoppedAt: Date?

    var body: some View {
        HStack(spacing: 7) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: size, weight: .semibold))
                    .foregroundStyle(ink)
                    .id(icon)
                    .transition(motion.allowsMotion ? .asymmetric(
                        insertion: .scale(scale: 0.5).combined(with: .opacity).combined(with: BlurTurn.from(-30)),
                        removal: .scale(scale: 0.5).combined(with: .opacity).combined(with: BlurTurn.from(30))
                    ) : .identity)
            }
            words
                .id(label)
                .transition(motion.allowsMotion ? .asymmetric(
                    insertion: .offset(y: 8).combined(with: .opacity).combined(with: BlurTurn.from(0)),
                    removal: .offset(y: -8).combined(with: .opacity).combined(with: BlurTurn.from(0))
                ) : .identity)
            if timer {
                if active && motion.active {
                    TimelineView(.periodic(from: startedAt, by: 1)) { context in
                        elapsedLabel(at: context.date)
                    }
                } else {
                    elapsedLabel(at: stoppedAt ?? Date())
                }
            }
        }
        .animation(motion.movement(Motion.snap), value: label)
        .animation(motion.movement(Motion.snap), value: icon)
        .onChange(of: active) { _, now in
            if now { startedAt = Date(); stoppedAt = nil }
            else { stoppedAt = Date() }
        }
        .accessibilityElement(children: .combine)
    }

    private func elapsedLabel(at date: Date) -> some View {
        Text("· " + Self.elapsed(from: startedAt, to: date))
            .jbs(size, .regular)
            .monospacedDigit()
            .foregroundStyle(ink.opacity(motion.increaseContrast ? 1 : 0.75))
            .contentTransition(motion.allowsMotion ? .numericText() : .identity)
    }

    @ViewBuilder private var words: some View {
        let text = Text(label).jbs(size, weight)
        if active && motion.allowsMotion && !motion.opaqueSurfaces {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                // The highlight sits mid-gradient on a 2.5× wide band, so
                // each sweep starts and ends off the words.
                let phase = context.date.timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: 1.6) / 1.6
                text.foregroundStyle(.clear)
                    .overlay {
                        GeometryReader { proxy in
                            let width = proxy.size.width * 2.5
                            LinearGradient(stops: [
                                .init(color: ink, location: 0.4),
                                .init(color: shine, location: 0.5),
                                .init(color: ink, location: 0.6),
                            ], startPoint: .leading, endPoint: .trailing)
                            .frame(width: width)
                            .offset(x: -(width - proxy.size.width) * (1 - phase))  // left to right
                        }
                        .mask(text)
                    }
            }
        } else {
            text.foregroundStyle(active && !motion.increaseContrast ? ink : shine)
        }
    }

    static func elapsed(from start: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        return seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m \(String(format: "%02d", seconds % 60))s"
    }
}

/// Blur 4 → 0 with an optional turn, for the swaps above.
private struct BlurTurn: ViewModifier {
    let amount: Double
    let degrees: Double

    func body(content: Content) -> some View {
        content.blur(radius: 4 * amount).rotationEffect(.degrees(degrees * amount))
    }

    static func from(_ degrees: Double) -> AnyTransition {
        .modifier(active: BlurTurn(amount: 1, degrees: degrees), identity: BlurTurn(amount: 0, degrees: degrees))
    }
}

// SwiftUI port of Rare UI's Rise (https://rareui.com).
// Copyright (c) 2026 Swami Malode. Licence notice: RareUINotice.swift.

/// All pieces start together. A small variation in duration preserves the
/// reading order without queuing a delayed entrance behind newer input.
private struct RiseModifier: ViewModifier {
    let index: Int
    let shown: Bool
    @Environment(\.motionPolicy) private var motion

    func body(content: Content) -> some View {
        let settled = shown || !motion.allowsMotion
        let duration = 0.14 + Double(min(3, max(0, index))) * 0.02
        content
            .offset(y: settled ? 0 : 8)
            .blur(radius: settled || motion.opaqueSurfaces ? 0 : 2)
            .opacity(shown ? 1 : 0)
            .animation(motion.fade(duration), value: shown)
    }
}

extension View {
    /// Rise into place once `shown` turns true; `index` sets the settling time.
    func rise(_ index: Int, shown: Bool) -> some View {
        modifier(RiseModifier(index: index, shown: shown))
    }
}

/// `rise` for views that are created fresh each time (for example under a
/// changing `.id`): each instance starts hidden and rises once it appears.
private struct RiseOnAppearModifier: ViewModifier {
    let index: Int
    @State private var shown = false

    func body(content: Content) -> some View {
        content.rise(index, shown: shown).onAppear { shown = true }
    }
}

extension View {
    func riseOnAppear(_ index: Int) -> some View {
        modifier(RiseOnAppearModifier(index: index))
    }
}
