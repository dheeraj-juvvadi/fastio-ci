import Foundation
import Combine
import CoreAudio
import CryptoKit

/// The local UID survives Bluetooth reconnects; only its digest is kept as a
/// preference key. Each profile owns its own offsets.
@MainActor final class OutputAudioRoute: ObservableObject {
    static let shared = OutputAudioRoute()
    @Published private(set) var key: String?
    private nonisolated static let deviceQueue = DispatchQueue(label: "com.fastio.audio-route", qos: .userInitiated)
    private init() {
        // First contact with the audio service can block for an entire
        // playback transition. Serialize registration, the initial read and
        // subsequent device changes off the main actor.
        Self.deviceQueue.async { [weak self] in
            var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address,
                                                Self.deviceQueue) { [weak self] _, _ in
                self?.readDevice()
            }
            self?.readDevice()
        }
    }

    private nonisolated func readDevice() {
        let next = Self.currentKey()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.key != next else { return }
            self.key = next
        }
    }

    private nonisolated static func currentKey() -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0)
        var bytes = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &bytes, &device) == noErr,
              device != 0 else { return nil }
        address.mSelector = kAudioDevicePropertyDeviceUID
        var uid: Unmanaged<CFString>?
        bytes = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &bytes, &uid) == noErr, let uid else { return nil }
        let text = uid.takeRetainedValue() as String
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

extension PlaybackTrackPreferences {
    func delay(for output: String?) -> Double {
        guard rememberDeviceDelay == true, let output, let value = deviceDelays?[output], value.isFinite else { return 0 }
        return min(5, max(-5, value))
    }

    mutating func remember(delay: Double, output: String?) {
        guard rememberDeviceDelay == true, let output, delay.isFinite else { return }
        var values = deviceDelays ?? [:]
        let bounded = (min(5, max(-5, delay)) * 20).rounded() / 20
        values[output] = abs(bounded) < 0.001 ? nil : bounded
        deviceDelays = values.isEmpty ? nil : values
    }

    @MainActor static func observeDelay(_ set: @escaping (Double) -> Void) -> AnyCancellable {
        PlaybackStore.shared.$settings.combineLatest(OutputAudioRoute.shared.$key)
            .map { settings, output in settings.trackPreferences.delay(for: output) }
            .removeDuplicates()
            .sink(receiveValue: set)
    }
}
