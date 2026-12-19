import SwiftUI

/// Owned by the active playback overlay. The countdown uses elapsed time, so a
/// paused film or a Mac that slept does not extend the selected interval.
@MainActor
final class PlayerSleepTimer: ObservableObject {
    @Published private(set) var minutesRemaining = 0
    private var countdown: Task<Void, Never>?

    func start(after duration: Duration, onExpiry: @escaping @MainActor () -> Void) {
        cancel()
        guard duration > .zero else { return }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: duration)
        minutesRemaining = Self.minutes(in: duration)
        countdown = Task { [weak self] in
            while !Task.isCancelled {
                let remaining = clock.now.duration(to: deadline)
                if remaining <= .zero {
                    self?.finish(onExpiry)
                    return
                }
                let minutes = Self.minutes(in: remaining)
                self?.minutesRemaining = minutes
                // Wake when the visible minute changes, or at expiry.
                let next = deadline.advanced(by: .seconds(-60 * (minutes - 1)))
                do { try await clock.sleep(until: next) } catch { return }
            }
        }
    }

    private static func minutes(in duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        return Int(seconds / 60) + (seconds % 60 > 0 || attoseconds > 0 ? 1 : 0)
    }

    private func finish(_ action: () -> Void) {
        countdown = nil
        minutesRemaining = 0
        action()
    }

    func cancel() {
        countdown?.cancel()
        countdown = nil
        minutesRemaining = 0
    }

    deinit { countdown?.cancel() }
}

struct PlayerSleepTimerMenu: View {
    @ObservedObject var timer: PlayerSleepTimer
    let pause: @MainActor () -> Void

    var body: some View {
        Menu {
            if timer.minutesRemaining > 0 {
                Text("Pauses in \(timer.minutesRemaining) min")
                Button("Turn timer off") { timer.cancel() }
                Divider()
            }
            ForEach([15, 30, 60], id: \.self) { minutes in
                Button("Pause in \(minutes) min") {
                    timer.start(after: .seconds(minutes * 60), onExpiry: pause)
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "moon.zzz.fill")
                if timer.minutesRemaining > 0 {
                    Text("\(timer.minutesRemaining)m").font(.caption.bold()).monospacedDigit()
                }
            }
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 12)
            .frame(minWidth: 40, minHeight: 40)
            .fGlass(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Sleep timer")
        .accessibilityValue(timer.minutesRemaining > 0 ? "\(timer.minutesRemaining) minutes remaining" : "Off")
        .help("Sleep timer")
    }
}
