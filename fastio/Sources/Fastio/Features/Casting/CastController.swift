import Foundation
import Combine

@MainActor final class CastController: ObservableObject {
    static let shared = CastController(bridge: StremioCastBridge(), profile: { Settings.shared.activeProfileID },
                                       account: { AuthStore.shared.state.userId })

    @Published private(set) var receivers: [CastReceiver] = []
    @Published private(set) var active: CastReceiver?
    @Published private(set) var remote = CastRemoteStatus()
    @Published private(set) var pending: CastMedia?
    @Published private(set) var title: String?
    @Published private(set) var busy = false
    @Published private(set) var waitingForPlayback = false
    @Published private(set) var message: String?

    private let bridge: StremioCastBridge
    private let profile: () -> UUID?
    private let account: () -> String?
    private var ownerAccount: String?
    private var owner: UUID?
    private var sessionSource: String?
    private var operation = UUID()
    private var onPlaying: (() -> Void)?
    private var pendingOnPlaying: (() -> Void)?
    private var polling: Task<Void, Never>?
    private var loadPosition = 0.0
    private var confirmBy = Date.distantPast

    init(bridge: StremioCastBridge, profile: @escaping () -> UUID?, account: @escaping () -> String? = { nil }) {
        self.bridge = bridge
        self.profile = profile
        self.account = account
    }

    func prepare(_ media: CastMedia, onPlaying: @escaping () -> Void = {}) {
        profileChanged()
        guard let current = profile() else { return }
        owner = current
        pending = media
        pendingOnPlaying = onPlaying
        if active == nil { message = nil }
    }

    /// Forget the old profile's receiver locally. A new profile cannot send it
    /// commands, and switching profiles must never stop somebody else's TV.
    func profileChanged() {
        guard owner != profile() || ownerAccount != account() else { return }
        operation = UUID()
        polling?.cancel()
        polling = nil
        active = nil
        remote = CastRemoteStatus()
        pending = nil
        title = nil
        receivers = []
        busy = false
        message = nil
        sessionSource = nil
        waitingForPlayback = false
        pendingOnPlaying = nil
        onPlaying = nil
        owner = profile()
        ownerAccount = account()
    }

    func refreshDevices() async {
        profileChanged()
        guard pending != nil, active == nil, !busy else { return }
        let id = begin()
        defer { if valid(id) { busy = false } }
        do {
            let available = try await bridge.discover()
            guard valid(id) else { return }
            receivers = available
            message = available.isEmpty ? "No Chromecasts found. Check that this Mac and your TV are on the same network." : nil
        } catch {
            guard valid(id) else { return }
            receivers = []
            message = "Start Stremio or Stremio Service on this Mac, then refresh devices."
        }
    }

    func start(_ device: CastReceiver) async {
        profileChanged()
        guard let media = pending, active == nil, !busy, receivers.contains(device) else { return }
        let stopLocal = pendingOnPlaying
        let id = begin()
        defer { if valid(id) { busy = false } }
        do {
            let status = try await bridge.command(.load(media), device: device)
            guard valid(id) else { return }
            guard status.state != 7 else { throw CastFailure.service }
            active = device
            title = media.title
            sessionSource = media.url.absoluteString
            onPlaying = stopLocal
            waitingForPlayback = true
            loadPosition = status.time == nil ? media.start : status.seconds
            confirmBy = Date().addingTimeInterval(20)
            // The service can acknowledge LOAD four seconds before the TV starts.
            remote = status
            if active != nil { poll() }
        } catch {
            guard valid(id) else { return }
            message = "Could not start this source on the selected Chromecast. Check the receiver and retry."
        }
    }

    func control(_ command: StremioCastBridge.Command) async {
        profileChanged()
        guard let device = active, !busy else { return }
        let id = begin()
        defer { if valid(id) { busy = false } }
        do {
            let latest = try await bridge.command(.status, device: device)
            guard valid(id) else { return }
            guard latest.source == sessionSource, sessionSource != nil, (!latest.stopped || waitingForPlayback) else {
                detach("This cast session ended or the receiver changed sources.")
                return
            }
            if case .seek = command, !latest.playing {
                remote = latest
                message = "Resume playback before seeking on this receiver."
                return
            }
            _ = try await bridge.command(command, device: device)
            guard valid(id) else { return }
            if case .stop = command { detach(nil) }
            else {
                // PLAY/PAUSE can return a raw Cast MEDIA_STATUS envelope.
                let confirmed = try await bridge.command(.status, device: device)
                if valid(id) { accept(confirmed) }
            }
        } catch {
            guard valid(id) else { return }
            message = "The receiver did not confirm the command. Refresh its status and retry."
        }
    }

    func refreshStatus() async {
        profileChanged()
        guard let device = active, !busy else { return }
        let id = operation
        do {
            let state = try await bridge.command(.status, device: device)
            guard valid(id), active == device, !busy else { return }
            accept(state)
        } catch {
            guard valid(id), active == device, !busy else { return }
            message = "Connection lost. Check Stremio Service and the receiver, then refresh."
            polling?.cancel()
            polling = nil
        }
    }

    func reconnect() async {
        if waitingForPlayback { confirmBy = Date().addingTimeInterval(20) }
        await refreshStatus()
        if active != nil && message == nil { poll() }
    }

    func detach(_ reason: String? = nil) {
        operation = UUID()
        polling?.cancel()
        polling = nil
        active = nil
        sessionSource = nil
        waitingForPlayback = false
        remote = CastRemoteStatus()
        title = nil
        onPlaying = nil
        busy = false
        message = reason
    }

    private func begin() -> UUID {
        operation = UUID()
        busy = true
        message = nil
        return operation
    }

    private func valid(_ id: UUID) -> Bool { operation == id && owner == profile() && ownerAccount == account() }

    private func accept(_ status: CastRemoteStatus) {
        if status.source != nil && status.source != sessionSource {
            detach("This cast session has ended.")
            return
        }
        if status.state == 7 {
            detach("The Chromecast could not play this source.")
            return
        }
        remote = status
        message = nil
        if waitingForPlayback {
            if status.playing && status.source == sessionSource {
                if status.seconds > loadPosition + 0.25 {
                    waitingForPlayback = false
                    onPlaying?()
                    onPlaying = nil
                    return
                }
                // Older services may restart at zero. Require the next sample
                // to advance from there before interrupting local playback.
                loadPosition = min(loadPosition, status.seconds)
            }
            if Date() >= confirmBy {
                polling?.cancel()
                polling = nil
                message = "The TV has not confirmed playback. Refresh its status or stop casting."
            }
        } else if status.stopped { detach("This cast session has ended.") }
    }

    private func poll() {
        polling?.cancel()
        polling = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, active != nil else { return }
                await refreshStatus()
            }
        }
    }
}
