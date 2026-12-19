import Combine
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CryptoKit
import Foundation

/// Only these fixed controls cross the phone boundary. The player adapter
/// remains responsible for checking session identity and readiness at dispatch.
enum PhoneRemoteAction: String {
    case play, pause, back, forward, disconnect

    func command(for sample: PlaybackControlSample) -> PlaybackControlCommand? {
        guard sample.ready else { return nil }
        switch self {
        case .play: return .init(paused: false)
        case .pause: return .init(paused: true)
        case .back, .forward:
            guard sample.position.isFinite, sample.position >= 0,
                  sample.duration.isFinite, sample.duration > 0 else { return nil }
            let target = sample.position + (self == .forward ? 10 : -10)
            return .init(position: min(max(0, target), sample.duration))
        case .disconnect: return nil
        }
    }
}

/// A positive allowlist. Never serialize a session, a media identifier,
/// a player error, a provider address, or the underlying player sample.
struct PhoneRemoteUpdate: Encodable, Equatable {
    let kind: String
    var code: String?
    var elapsed: Int?
    var duration: Int?
    var paused: Bool?
    var buffering: Bool?
    var ready: Bool?

    static func playback(_ sample: PlaybackControlSample) -> Self {
        func seconds(_ value: Double) -> Int? {
            guard value.isFinite, value >= 0, value < Double(Int.max) else { return nil }
            return Int(value)
        }
        return Self(kind: "state", elapsed: seconds(sample.position), duration: seconds(sample.duration),
                    paused: sample.paused, buffering: sample.buffering, ready: sample.ready)
    }
}

enum PhoneRemoteEvent {
    case listening(String)
    case message(UUID, String)
    case closed(UUID)
    case unavailable
}

@MainActor protocol PhoneRemoteTransport: AnyObject {
    func start(_ report: @escaping @MainActor (PhoneRemoteEvent) -> Void)
    func keepOnly(_ peer: UUID)
    func reject(_ peer: UUID)
    func send(_ update: PhoneRemoteUpdate, to peer: UUID)
    func stop()
}

enum PhoneRemoteRandom {
    static func token() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

@MainActor final class PhoneRemoteController: ObservableObject {
    enum Phase: Equatable {
        case off, starting, scanning, verifying(String), connected
        case ended(String)
    }

    @Published private(set) var phase = Phase.off
    @Published private(set) var qrCode: CGImage?
    @Published private(set) var secondsLeft = 0

    private struct Target {
        let profile: UUID
        let session: UUID
        let media: String
    }

    private let player: any PlaybackControlling
    private let profile: () -> UUID?
    private let allowed: () -> Bool
    private let makeTransport: () -> any PhoneRemoteTransport
    private let now: () -> ContinuousClock.Instant
    private let makeToken: () -> String
    private var target: Target?
    private var server: (any PhoneRemoteTransport)?
    private var timer: Task<Void, Never>?
    private var generation = UUID()
    private var deadline: ContinuousClock.Instant?
    private var proof: SHA256.Digest?
    private var peer: UUID?
    private var lastUpdate: PhoneRemoteUpdate?
    private var lastAction: ContinuousClock.Instant?
    private var messageWindow: ContinuousClock.Instant?
    private var messageCount = 0

    convenience init() {
        self.init(player: PlayerBridge.shared, profile: { Settings.shared.activeProfileID },
                  allowed: { PartySession.shared.store.room == nil },
                  makeTransport: { PhoneRemoteServer() })
    }

    init(player: any PlaybackControlling, profile: @escaping () -> UUID?,
         allowed: @escaping () -> Bool, makeTransport: @escaping () -> any PhoneRemoteTransport,
         now: @escaping () -> ContinuousClock.Instant = { .now },
         makeToken: @escaping () -> String = PhoneRemoteRandom.token) {
        self.player = player
        self.profile = profile
        self.allowed = allowed
        self.makeTransport = makeTransport
        self.now = now
        self.makeToken = makeToken
    }

    /// Called only by the explicit Show QR Code action in the Mac sheet.
    func start() {
        guard server == nil else { return }
        guard allowed() else { finish("Phone remote is unavailable during a Watch Party."); return }
        guard let profile = profile(), let sample = player.playbackControlSample, sample.ready else {
            finish("Start a film or episode in Fastio, then try again.")
            return
        }
        target = Target(profile: profile, session: sample.sessionID, media: sample.mediaKey)
        phase = .starting
        deadline = now() + .seconds(20)
        let run = UUID()
        generation = run
        let service = makeTransport()
        server = service
        timer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.generation == run else { return }
                self.refresh()
            }
        }
        service.start { [weak self] event in
            guard let self, self.generation == run else { return }
            self.receive(event)
        }
    }

    func approve() {
        guard case .verifying = phase, let peer, let sample = currentSample() else { return }
        deadline = now() + .seconds(4 * 3600)
        phase = .connected
        push(sample, to: peer)
    }

    func stop() { finish(nil) }

    func refresh() {
        guard let sample = currentSample(), let deadline else { return }
        if phase == .scanning {
            let components = now().duration(to: deadline).components
            secondsLeft = max(0, Int(components.seconds) + (components.attoseconds > 0 ? 1 : 0))
        }
        if phase == .connected, let peer { push(sample, to: peer) }
    }

    private func currentSample() -> PlaybackControlSample? {
        guard let target, let deadline else { return nil }
        guard now() < deadline else {
            switch phase {
            case .starting: finish("Couldn’t open a local connection. Check Local Network access in System Settings.")
            case .connected: finish("The remote session expired.")
            default: finish("The pairing code expired. Show a new code to try again.")
            }
            return nil
        }
        guard profile() == target.profile, allowed(), let sample = player.playbackControlSample,
              sample.sessionID == target.session, sample.mediaKey == target.media else {
            finish("Playback changed. Pair again to control the current title.")
            return nil
        }
        return sample
    }

    private func receive(_ event: PhoneRemoteEvent) {
        guard let sample = currentSample() else { return }
        switch event {
        case .listening(let origin):
            guard phase == .starting else { return }
            let ticket = makeToken()
            guard let image = Self.image(for: origin + "/#" + ticket) else {
                finish("Couldn’t create a pairing code.")
                return
            }
            proof = SHA256.hash(data: Data(ticket.utf8))
            qrCode = image
            secondsLeft = 90
            deadline = now() + .seconds(90)
            phase = .scanning
        case .message(let id, let text):
            if phase == .scanning {
                guard let proof, text.utf8.count == 43, SHA256.hash(data: Data(text.utf8)) == proof else {
                    server?.reject(id)
                    return
                }
                // Burn the ticket and close both listening ports before
                // asking for approval. Only this connection can proceed.
                self.proof = nil
                qrCode = nil
                peer = id
                server?.keepOnly(id)
                let digits = String(Int.random(in: 1000...9999))
                phase = .verifying(digits)
                server?.send(.init(kind: "verify", code: digits), to: id)
                return
            }
            guard id == peer else { server?.reject(id); return }
            let instant = now()
            if messageWindow.map({ instant - $0 >= .seconds(1) }) ?? true {
                messageWindow = instant
                messageCount = 0
            }
            messageCount += 1
            guard messageCount <= 16 else { finish("The phone sent too many commands."); return }
            guard let action = PhoneRemoteAction(rawValue: text) else {
                finish("The phone disconnected.")
                return
            }
            if action == .disconnect { finish("The phone disconnected."); return }
            guard phase == .connected else { return }
            if let lastAction, instant - lastAction < .milliseconds(120) { return }
            lastAction = instant
            guard let command = action.command(for: sample),
                  player.applyPlaybackControl(command, sessionID: sample.sessionID) else {
                lastUpdate = nil
                server?.send(.init(kind: "busy"), to: id)
                return
            }
            // Wait for the actual player reading instead of assuming a
            // command was applied by the underlying playback engine.
            lastUpdate = nil
        case .closed(let id):
            if peer == id { finish("The phone disconnected.") }
        case .unavailable:
            finish("Check that this Mac is on a private network and Fastio has Local Network access.")
        }
    }

    private func push(_ sample: PlaybackControlSample, to peer: UUID) {
        let update = PhoneRemoteUpdate.playback(sample)
        guard update != lastUpdate else { return }
        lastUpdate = update
        server?.send(update, to: peer)
    }

    private func finish(_ message: String?) {
        generation = UUID()
        timer?.cancel()
        timer = nil
        server?.stop()
        server = nil
        deadline = nil
        target = nil
        peer = nil
        proof = nil
        qrCode = nil
        secondsLeft = 0
        lastAction = nil
        lastUpdate = nil
        messageWindow = nil
        messageCount = 0
        phase = message.map(Phase.ended) ?? .off
    }

    private static func image(for link: String) -> CGImage? {
        let generator = CIFilter.qrCodeGenerator()
        generator.message = Data(link.utf8)
        generator.correctionLevel = "M"
        guard let image = generator.outputImage else { return nil }
        let pixels = image.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        return CIContext(options: [.useSoftwareRenderer: true]).createCGImage(pixels, from: pixels.extent)
    }

    deinit { timer?.cancel() }
}
