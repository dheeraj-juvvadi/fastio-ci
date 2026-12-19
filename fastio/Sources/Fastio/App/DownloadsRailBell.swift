import SwiftUI

/// The Downloads icon in the rail, alive to what the downloads are doing.
/// A small badge counts files still on their way and pops in on a spring,
/// arriving on a short diagonal. When a file finishes, the icon swings like a
/// struck bell, damped over about 0.8 s. Inspired by the notification bell in
/// Rare UI and the badge study on transitions.dev; drawn for Fastio.
struct DownloadsRailBell: View {
    var size: CGFloat = 17
    var isActive = false

    @ObservedObject private var manager = DownloadManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rings = 0

    private var pending: Int {
        manager.items.filter { $0.state == .queued || $0.state == .downloading }.count
    }
    private var finished: Int {
        manager.items.filter { $0.state == .completed }.count
    }

    var body: some View {
        Image(systemName: AppTab.downloads.symbol)
            .font(.system(size: size, weight: .regular))
            .keyframeAnimator(initialValue: 0.0, trigger: rings) { icon, angle in
                icon.rotationEffect(.degrees(angle), anchor: .top)
            } keyframes: { _ in
                KeyframeTrack {
                    CubicKeyframe(16, duration: 0.12)
                    CubicKeyframe(-12, duration: 0.16)
                    CubicKeyframe(8, duration: 0.15)
                    CubicKeyframe(-4, duration: 0.14)
                    CubicKeyframe(0, duration: 0.2)
                }
            }
            .overlay(alignment: .topTrailing) { badge }
            .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(duration: 0.4, bounce: 0.35),
                       value: pending > 0)
            .onChange(of: finished) { old, now in
                if now > old && !reduceMotion { rings += 1 }
            }
    }

    @ViewBuilder private var badge: some View {
        let count = pending
        if count > 0 {
            RollingNumber(text: "\(count)", size: 9, weight: .bold, duration: 0.35)
                .foregroundStyle(Theme.canvas)
                .padding(.horizontal, 4)
                .frame(minWidth: 14, minHeight: 14)
                .background(Capsule().fill(isActive ? Theme.ink2 : Theme.lamp))
                .overlay(Capsule().stroke(Theme.canvas, lineWidth: 1.5))
                .offset(x: 8, y: -6)
                .transition(reduceMotion ? .opacity
                            : .scale(scale: 0.3, anchor: .bottomLeading)
                                .combined(with: .offset(x: -5, y: 5))
                                .combined(with: .opacity))
                .accessibilityLabel("\(count) downloading")
        }
    }
}
