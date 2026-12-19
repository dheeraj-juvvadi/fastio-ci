import AppKit
import Combine
import CoreGraphics
import Foundation

enum WalkAwaySignal: Sendable, Equatable {
    case lock, unlock, sleep, wake

    // WindowServer's distributed names are hints, not public SDK constants.
    // An arbitrary notification payload cannot attest to a locked session.
    static let lockName = Notification.Name("com.apple.screenIsLocked")
    static let unlockName = Notification.Name("com.apple.screenIsUnlocked")

    @MainActor static func resolve(_ name: Notification.Name, lockState: () -> Any?) -> Self? {
        switch name {
        case NSWorkspace.screensDidSleepNotification: return .sleep
        case NSWorkspace.screensDidWakeNotification: return .wake
        case lockName:
            guard let state = lockState() as? NSNumber, state.compare(NSNumber(value: 1)) == .orderedSame else { return nil }
            return .lock
        case unlockName: return .unlock
        default: return nil
        }
    }
}

/// One registration for one enabled local playback session. Disabling a
/// preference invalidates the registration, including any queued delivery.
@MainActor
final class WalkAwaySignals: NSObject {
    typealias Receive = @MainActor (WalkAwaySignal) -> Void
    typealias Listen = @MainActor (@escaping Receive) -> AnyCancellable
    private let receive: Receive

    private init(receive: @escaping Receive) { self.receive = receive }

    static func listen(_ receive: @escaping Receive) -> AnyCancellable {
        let observer = WalkAwaySignals(receive: receive)
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        let selector = #selector(WalkAwaySignals.changed(_:))
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification] {
            workspace.addObserver(observer, selector: selector, name: name, object: nil)
        }
        for name in [WalkAwaySignal.lockName, WalkAwaySignal.unlockName] {
            distributed.addObserver(observer, selector: selector, name: name, object: nil, suspensionBehavior: .drop)
        }
        return AnyCancellable {
            workspace.removeObserver(observer)
            distributed.removeObserver(observer)
        }
    }

    @objc nonisolated private func changed(_ notification: Notification) {
        let name = notification.name
        if Thread.isMainThread {
            MainActor.assumeIsolated { deliver(name) }
        } else {
            DispatchQueue.main.async { [weak self] in self?.deliver(name) }
        }
    }

    private func deliver(_ name: Notification.Name) {
        let signal = WalkAwaySignal.resolve(name) {
            // Quartz does not guarantee this dictionary key. Never substitute
            // user switching, a screen saver, app deactivation or system sleep.
            let current = CGSessionCopyCurrentDictionary() as? [String: Any]
            return current?["CGSSessionScreenIsLocked"]
        }
        if let signal { receive(signal) }
    }
}
