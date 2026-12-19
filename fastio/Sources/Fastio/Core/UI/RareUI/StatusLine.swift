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

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startedAt = Date()

    private var swap: Animation? { reduceMotion ? nil : .spring(duration: 0.5, bounce: 0.15) }
    private var turn: Animation? { reduceMotion ? nil : .spring(duration: 0.55, bounce: 0.35) }

    var body: some View {
        HStack(spacing: 7) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: size, weight: .semibold))
                    .foregroundStyle(ink)
                    .id(icon)
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.5).combined(with: .opacity).combined(with: BlurTurn.from(-30)),
                        removal: .scale(scale: 0.5).combined(with: .opacity).combined(with: BlurTurn.from(30))
                    ))
            }
            words
                .id(label)
                .transition(.asymmetric(
                    insertion: .offset(y: 8).combined(with: .opacity).combined(with: BlurTurn.from(0)),
                    removal: .offset(y: -8).combined(with: .opacity).combined(with: BlurTurn.from(0))
                ))
            if timer {
                TimelineView(.periodic(from: startedAt, by: 1)) { context in
                    Text("· " + Self.elapsed(from: startedAt, to: context.date))
                        .jbs(size, .regular)
                        .monospacedDigit()
                        .foregroundStyle(ink.opacity(0.75))
                        .contentTransition(.numericText())
                }
                .opacity(active ? 1 : 0.8)
            }
        }
        .animation(swap, value: label)
        .animation(turn, value: icon)
        .onChange(of: active) { _, now in if now { startedAt = Date() } }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var words: some View {
        let text = Text(label).jbs(size, weight)
        if active && !reduceMotion {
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
            text.foregroundStyle(active ? ink : shine)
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

/// A staged entrance: each piece lifts 18 points out of a slight blur on a
/// soft spring, 90 ms after the one before. For infrequent entrances only,
/// such as a page opening, never on every hover or scroll.
private struct RiseModifier: ViewModifier {
    let index: Int
    let shown: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let settled = shown || reduceMotion
        content
            .offset(y: settled ? 0 : 18)
            .blur(radius: settled ? 0 : 4)
            .opacity(shown ? 1 : 0)
            .animation(reduceMotion ? .easeOut(duration: 0.12)
                       : .interpolatingSpring(stiffness: 300, damping: 22).delay(Double(index) * 0.09),
                       value: shown)
    }
}

extension View {
    /// Rise into place once `shown` turns true; `index` sets the stagger.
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
