import Foundation

/// A closed vocabulary keeps URL components, arbitrary host labels and file
/// identities out of both the history file and the Settings accessibility tree.
struct PlaybackSpeedServer: Hashable, Codable, Sendable {
    enum Region: String, Codable, Sendable {
        case apac, eu, na, sa, us, au, me, af, asia
    }

    let torBox: Bool
    let region: Region?
    let nexus: UInt16?

    init(host: String?) {
        guard let host, host.utf8.count <= 254, let name = CDNRegion.normalized(host),
              name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }),
              CDNRegion.isTorBoxMediaHost(name) else {
            torBox = false
            region = nil
            nexus = nil
            return
        }
        torBox = true
        region = CDNRegion.of(host: name).flatMap(Region.init(rawValue:))
        let labels = name.dropLast(CDNRegion.suffix.count).split(separator: ".", omittingEmptySubsequences: false)
        if region != nil, labels.count == 2, labels[0].hasPrefix("nexus-"),
           let number = UInt16(labels[0].dropFirst(6)), number > 0 {
            nexus = number
        } else {
            nexus = nil
        }
    }

    var label: String {
        guard torBox else { return "Other streams" }
        guard let region else { return "TorBox" }
        let area = "TorBox · \(region.rawValue.uppercased())"
        return nexus.map { "\(area) \($0)" } ?? area
    }
}

struct PlaybackSpeedRate: Codable, Equatable, Sendable {
    let server: PlaybackSpeedServer
    let mbps: Double
}

/// Persist one summary per play. No source key, playback title, account, free
/// text or endpoint is part of this schema. Missing counters stay missing.
struct PlaybackSpeedPlay: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let startedAt: Date
    let startupSeconds: Double
    var stalls = 0
    var medianMbps: Double?
    var samples = 0
    var servers: [PlaybackSpeedRate] = []
    var lastServer: PlaybackSpeedServer?
    var bitrateMbps: Double?
    var minimumAhead: Double?
    var targetAhead: Double?
    var peakConnections: Int64?
    var throttleRemaining: Double?
    var budgetRemaining: Double?
    var originDown = false

    var valid: Bool {
        guard startedAt.timeIntervalSince1970.isFinite, startupSeconds.isFinite, startupSeconds >= 0,
              stalls >= 0, stalls <= 1_000_000, (0...PlaybackSpeedAccumulator.limit).contains(samples),
              (medianMbps != nil) == (samples > 0), (peakConnections ?? 0) >= 0,
              (samples == 0) == servers.isEmpty, servers.count <= min(samples, PlaybackSpeedAccumulator.serverLimit),
              servers.allSatisfy({ $0.mbps.isFinite && $0.mbps >= 0 }),
              Set(servers.map(\.server)).count == servers.count else { return false }
        return [medianMbps, bitrateMbps, minimumAhead, targetAhead, throttleRemaining, budgetRemaining]
            .compactMap { $0 }.allSatisfy { $0.isFinite && $0 >= 0 }
    }
}

/// Only whitelisted numbers cross the async boundary. nvp's waits count
/// *down*. Summing consecutive observations would count the same wait twice.
struct PlaybackSpeedObservation: Sendable {
    let server: PlaybackSpeedServer
    let mbps: Double?
    let bitrateMbps: Double?
    let ahead: Double?
    let target: Double?
    let connections: Int64?
    let throttle: Double?
    let budget: Double?
    let down: Bool

    init(_ health: NvpOriginHealth, mbps: Double?, server: PlaybackSpeedServer) {
        self.server = server
        self.mbps = mbps.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        // cache.rs seeds 26 Mbps without a duration and clamps the control
        // loop to 1 Mbps. stats does not flag either case. Omit both values
        // rather than drawing a guessed bitrate as a reference line.
        bitrateMbps = health.bitrateBps.flatMap { bits in
            guard bits != 26_000_000, bits != 1_000_000 else { return nil }
            return bits / 1_000_000
        }
        // With no active cache nvp falls back to process counters and a
        // placeholder zero for ahead_s. That does not establish an empty buffer.
        let hasCache = health.connections != nil || health.targetAheadSeconds != nil || health.bitrateBps != nil
        ahead = hasCache || health.aheadSeconds != 0 ? health.aheadSeconds : nil
        target = health.targetAheadSeconds.flatMap { $0 > 0 ? $0 : nil }
        connections = health.connections.flatMap { $0 >= 0 ? $0 : nil }
        throttle = health.throttleSeconds
        budget = health.budgetWaitSeconds
        down = health.down
    }
}

struct PlaybackSpeedUpdate: Sendable {
    let startupSeconds: Double
    let stalls: Int
    let playing: Bool
    var observation: PlaybackSpeedObservation?
}

struct PlaybackSpeedAccumulator: Sendable {
    /// At the player's five-second cadence this covers over five hours.
    /// A longer play keeps its most recent windows in a fixed-size ring.
    static let limit = 4096
    static let serverLimit = 16
    private var rates: [PlaybackSpeedRate] = []
    private var cursor = 0
    private var play: PlaybackSpeedPlay
    private(set) var playing = false

    init(id: UUID, startedAt: Date, startupSeconds: Double) {
        play = PlaybackSpeedPlay(id: id, startedAt: startedAt, startupSeconds: startupSeconds)
    }

    mutating func append(_ update: PlaybackSpeedUpdate) {
        playing = update.playing
        play.stalls = update.stalls
        guard let sample = update.observation else { return }
        play.lastServer = sample.server
        play.bitrateMbps = sample.bitrateMbps
        if let ahead = sample.ahead, ahead < (play.minimumAhead ?? .infinity) {
            play.minimumAhead = ahead
            play.targetAhead = sample.target
        }
        if let count = sample.connections { play.peakConnections = max(play.peakConnections ?? 0, count) }
        if let wait = sample.throttle { play.throttleRemaining = max(play.throttleRemaining ?? 0, wait) }
        if let wait = sample.budget { play.budgetRemaining = max(play.budgetRemaining ?? 0, wait) }
        play.originDown = play.originDown || sample.down
        guard let mbps = sample.mbps else { return }
        let rate = PlaybackSpeedRate(server: sample.server, mbps: mbps)
        if rates.count < Self.limit {
            rates.append(rate)
        } else {
            rates[cursor] = rate
            cursor = (cursor + 1) % Self.limit
        }
    }

    /// Called on the history actor on completion or when the chapter is visible.
    func summary() -> PlaybackSpeedPlay {
        var result = play
        result.medianMbps = Self.median(rates.map(\.mbps))
        result.samples = rates.count
        let byServer = Dictionary(grouping: rates, by: \.server)
        let medians: [PlaybackSpeedRate] = byServer.compactMap { server, values in
            guard let mbps = Self.median(values.map(\.mbps)) else { return nil }
            return PlaybackSpeedRate(server: server, mbps: mbps)
        }
        result.servers = Array(medians.sorted { $0.server.label < $1.server.label }.prefix(Self.serverLimit))
        return result
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? sorted[mid - 1] / 2 + sorted[mid] / 2 : sorted[mid]
    }
}
