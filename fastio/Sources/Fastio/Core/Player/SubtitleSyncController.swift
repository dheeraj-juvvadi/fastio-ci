import Foundation
import Combine

struct SubtitleSyncTrack: Equatable, Sendable {
    let id: Int
    let filename: String

    static func selected(in value: Any?) -> Self? {
        guard let tracks = value as? [[String: Any]],
              let track = tracks.first(where: {
                  $0["type"] as? String == "sub" && $0["selected"] as? Bool == true && $0["external"] as? Bool == true
              }), let id = track["id"] as? Int, let filename = track["external-filename"] as? String else { return nil }
        return Self(id: id, filename: filename)
    }

    var url: URL {
        if let parsed = URL(string: filename), parsed.scheme != nil { return parsed }
        return URL(fileURLWithPath: filename)
    }
}

@MainActor
final class SubtitleSyncController: ObservableObject {
    static let shared = SubtitleSyncController()
    @Published var delay: Double = 0
    @Published var busy = false
    @Published var connected = false
    @Published var track: SubtitleSyncTrack?
    @Published var message = "Select an external subtitle in the player, or open an SRT file."
    var ipc: MpvIPC?
    private(set) var mediaURL: URL?
    private(set) var requestHeaders: [String: String] = [:]
    private var embeddedOwner: UUID?
    let readSpot: SubtitleMkvIndex.SpotReader?
    var session: UInt64?
    var generation = UUID()
    var revision = 0
    var speed: Double = 1
    var pendingDelays: [Double] = []
    var syncTask: Task<Void, Never>?
    var indexTask: Task<[[Double]], Error>?

    init(readSpot: SubtitleMkvIndex.SpotReader? = nil) {
        self.readSpot = readSpot
    }

    func setMedia(_ url: URL, requestHeaders: [String: String]) {
        guard mediaURL != url || self.requestHeaders != requestHeaders else { return }
        cancelSync()
        indexTask?.cancel()
        indexTask = nil
        mediaURL = url
        self.requestHeaders = requestHeaders
    }

    func attach(mediaURL: URL, session: UInt64, socketPath: String = NvpDaemonClient.mpvSocketPath,
                requestHeaders: [String: String] = [:], owner: UUID? = nil) {
        guard self.session != session || self.mediaURL != mediaURL || self.requestHeaders != requestHeaders
                || embeddedOwner != owner else { return }
        detach()
        self.session = session
        embeddedOwner = owner
        setMedia(mediaURL, requestHeaders: requestHeaders)
        delay = Settings.shared.playback.subtitleStyle.delaySeconds
        let generation = self.generation
        let connection = MpvIPC(path: socketPath)
        connection.onReady = { [weak self, weak connection] in
            Task { @MainActor in
                guard let self, self.generation == generation, let connection else { return }
                self.connected = true
                for (index, property) in ["track-list", "sub-delay", "sub-speed"].enumerated() {
                    connection.command(["observe_property", 8_000 + index, property])
                }
            }
        }
        connection.onEvent = { [weak self] name, value in
            let track = name == "track-list" ? SubtitleSyncTrack.selected(in: value) : nil
            let number = (value as? NSNumber)?.doubleValue
            Task { @MainActor in
                guard let self, self.generation == generation else { return }
                self.receive(name, track: track, number: number)
            }
        }
        connection.onClose = { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == generation else { return }
                self.detach()
                self.message = "Subtitle controls disconnected. Reopen playback to reconnect."
            }
        }
        ipc = connection
        connection.start(deadline: Date().addingTimeInterval(5))
    }

    func detach(owner: UUID? = nil) {
        if let owner, owner != embeddedOwner { return }
        generation = UUID()
        cancelSync()
        indexTask?.cancel()
        indexTask = nil
        ipc?.close()
        ipc = nil
        mediaURL = nil
        requestHeaders = [:]
        embeddedOwner = nil
        session = nil
        connected = false
        track = nil
        pendingDelays = []
        speed = 1
        message = "Select an external subtitle in the player, or open an SRT file."
    }

    func cancelSync() {
        revision += 1
        syncTask?.cancel()
        syncTask = nil
        busy = false
    }

    func receive(_ name: String, track selected: SubtitleSyncTrack?, number: Double?) {
        switch name {
        case "track-list":
            guard track != selected else { return }
            cancelSync()
            let replacing = track != nil
            track = selected
            // A correction belongs to its subtitle; never carry it into another file.
            if replacing { setDelay(Settings.shared.playback.subtitleStyle.delaySeconds) }
            message = selected == nil ? "Select an external subtitle, or open an SRT file." : "Ready to synchronize."
        case "sub-delay":
            guard let number, number.isFinite else { return }
            if let index = pendingDelays.firstIndex(where: { abs(number - $0) < 0.001 }) {
                pendingDelays.removeFirst(index + 1)
                if !pendingDelays.isEmpty { return }
            } else if abs(number - delay) > 0.001 {
                pendingDelays.removeAll()
                cancelSync()
                message = "Manual subtitle delay applied."
            }
            delay = number
        case "sub-speed":
            guard let number, number.isFinite else { return }
            if abs(speed - number) > 0.0001 { cancelSync() }
            speed = number
        default: break
        }
    }
}
