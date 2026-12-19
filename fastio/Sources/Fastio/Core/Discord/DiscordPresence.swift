import Combine
import Foundation

struct DiscordWatchActivity: Equatable, Sendable {
    let details: String
    let state: String

    init?(_ sample: PlaybackTelemetry?) {
        guard let sample else { return nil }
        let title = sample.title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !title.isEmpty, !title.contains("://"), !title.contains("/"), !title.contains("\\"),
              !title.hasPrefix("magnet:"), !title.contains("?"), !title.contains("token=") else { return nil }
        // Discord's text limit is measured in UTF-16. Keep whole characters.
        var label = ""
        for character in title {
            guard label.utf16.count + String(character).utf16.count <= 128 else { break }
            label.append(character)
        }
        guard !label.isEmpty else { return nil }
        details = label.utf16.count == 1 ? label + " " : label
        let playback = sample.paused ? "Paused" : sample.buffering ? "Buffering" : "Playing"
        if let season = sample.season, let episode = sample.episode { state = "S\(season) E\(episode) · \(playback)" }
        else { state = playback }
    }

    var json: [String: Any] { ["type": 3, "details": details, "state": state] }
}

enum PresenceStatus: Equatable, Sendable { case idle, waiting, shared, refused }

struct PresenceTarget: Equatable, Sendable {
    let clientID: String
    let activity: DiscordWatchActivity
}

/// Owns all sockets on one queue. Normal playback publishes only state changes;
/// rapid transitions are coalesced. Revocation clears the activity immediately.
final class DiscordPresenceWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "fastio.discord.presence", qos: .utility)
    private let paths: [String]
    private let interval: Double
    private let status: @Sendable (PresenceStatus) -> Void
    private var desired: PresenceTarget?
    private var sent: PresenceTarget?
    private var clientID: String?
    private var pipe: DiscordIPC?
    private var timer: DispatchSourceTimer?
    private var retryAt = Date.distantPast
    private var nextPublish = Date.distantPast

    init(paths: [String] = DiscordIPC.candidates, interval: Double = 15, status: @escaping @Sendable (PresenceStatus) -> Void) {
        self.paths = paths
        self.interval = interval
        self.status = status
    }

    func update(_ target: PresenceTarget?) {
        queue.async { [self] in
            desired = target
            if clientID != target?.clientID || target == nil {
                if pipe != nil { try? pipe?.publish(nil) }
                pipe = nil; sent = nil
                clientID = target?.clientID
                retryAt = .distantPast
                nextPublish = .distantPast
            }
            guard target != nil else {
                timer?.cancel(); timer = nil
                status(.idle)
                return
            }
            if timer == nil {
                let source = DispatchSource.makeTimerSource(queue: queue)
                source.schedule(deadline: .now() + interval, repeating: min(5, interval))
                source.setEventHandler { [weak self] in self?.reconcile() }
                timer = source
                source.resume()
            }
            reconcile()
        }
    }

    private func reconcile() {
        guard let desired, Date() >= retryAt else { return }
        do {
            if pipe == nil { pipe = try DiscordIPC.open(paths: paths, clientID: desired.clientID) }
            else { try pipe?.maintain() }
            guard sent != desired, Date() >= nextPublish else { return }
            try pipe?.publish(desired.activity)
            sent = desired
            nextPublish = Date().addingTimeInterval(min(5, interval))
            status(.shared)
        } catch DiscordIPC.Failure.rejected {
            // A bad application ID or a closed RPC permission cannot be fixed
            // by re-sending each heartbeat. Reconnect with bounded backoff.
            pipe = nil; sent = nil
            retryAt = Date().addingTimeInterval(max(interval, 60))
            status(.refused)
        } catch {
            pipe = nil; sent = nil
            retryAt = Date().addingTimeInterval(interval)
            status(.waiting)
        }
    }
}

@MainActor
final class DiscordPresence: ObservableObject {
    static let shared = DiscordPresence()
    @Published private(set) var enabled = false
    @Published private(set) var clientID = ""
    @Published private(set) var status = PresenceStatus.idle
    @Published private(set) var profileID: UUID?
    private var previousTarget: PresenceTarget?
    private var blockedSession: UUID?
    private var subscriptions: Set<AnyCancellable> = []
    private lazy var worker = DiscordPresenceWorker { [weak self] status in
        Task { @MainActor in self?.status = status }
    }

    static var publisherID: String {
        let id = Bundle.main.object(forInfoDictionaryKey: "FastioDiscordAppID") as? String ?? ""
        return validClientID(id) ? id : ""
    }

    static func validClientID(_ id: String) -> Bool {
        (17...20).contains(id.utf8.count) && id.first != "0" && id.utf8.allSatisfy { (48...57).contains($0) } && UInt64(id) != nil
    }

    func start() {
        guard subscriptions.isEmpty else { return }
        Settings.shared.$activeProfileID.removeDuplicates().sink { [weak self] id in self?.adopt(id) }.store(in: &subscriptions)
        PlayerBridge.shared.telemetryPublisher.sink { [weak self] sample in self?.sync(sample) }.store(in: &subscriptions)
    }

    private func adopt(_ id: UUID?) {
        if profileID != nil, profileID != id {
            blockedSession = PlayerBridge.shared.telemetry?.sessionID
            worker.update(nil)
            previousTarget = nil
        }
        profileID = id
        let key = id.map { "fastio.discord.\($0.uuidString)" }
        let saved = key.flatMap { UserDefaults.standard.dictionary(forKey: $0) }
        clientID = saved?["clientID"] as? String ?? Self.publisherID
        enabled = saved?["enabled"] as? Bool == true && Self.validClientID(clientID)
        sync(PlayerBridge.shared.telemetry)
    }

    func configure(enabled: Bool, clientID: String) {
        guard let profileID else { return }
        let value = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.isEmpty || Self.validClientID(value) else { return }
        self.clientID = value
        self.enabled = enabled && Self.validClientID(value)
        UserDefaults.standard.set(["clientID": value, "enabled": self.enabled], forKey: "fastio.discord.\(profileID.uuidString)")
        sync(PlayerBridge.shared.telemetry)
    }

    private func sync(_ sample: PlaybackTelemetry?) {
        let target: PresenceTarget?
        if enabled, let sample, sample.sessionID != blockedSession, let activity = DiscordWatchActivity(sample) {
            target = PresenceTarget(clientID: clientID, activity: activity)
        } else { target = nil }
        guard previousTarget != target else { return }
        previousTarget = target
        worker.update(target)
    }
}
