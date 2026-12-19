import Foundation
import CoreFoundation

enum NvpCacheSnapshot {
    static func json(from object: [String: Any]) -> String? {
        let names = ["ahead_s", "hot_bytes", "hot_cap", "cold_bytes", "cold_cap", "fill_rate_Bps", "target_ahead_s", "bytes_fetched"]
        var snapshot: [String: Any] = [:]
        for name in names {
            guard let number = object[name] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue >= 0 else { continue }
            snapshot[name] = number
        }
        guard snapshot["ahead_s"] != nil || snapshot["hot_bytes"] != nil else { return nil }
        if let ranges = object["ranges"] as? [[Any]] {
            snapshot["ranges"] = ranges.compactMap { range -> [Any]? in
                guard range.count == 3,
                      let start = range[0] as? NSNumber, let end = range[1] as? NSNumber,
                      start.doubleValue.isFinite, end.doubleValue.isFinite,
                      start.doubleValue >= 0, end.doubleValue > start.doubleValue,
                      let tier = range[2] as? String,
                      ["hot", "ram", "cold", "disk"].contains(tier.lowercased()) else { return nil }
                return [start, end, tier.lowercased()]
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: snapshot) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

actor NvpCachePoller {
    private let ipc: MpvIPC
    private let onHealth: (@Sendable (NvpOriginHealth) -> Void)?
    private var task: Task<Void, Never>?
    private var generation = 0

    init(ipc: MpvIPC, onHealth: (@Sendable (NvpOriginHealth) -> Void)? = nil) {
        self.ipc = ipc
        self.onHealth = onHealth
    }

    func setVisible(_ visible: Bool) {
        generation += 1
        task?.cancel()
        task = nil
        guard visible else { return }
        let current = generation
        task = Task { [weak self] in
            while !Task.isCancelled {
                let started = ContinuousClock.now
                let snapshot = await NvpDaemonClient.shared.playbackStats()
                guard !Task.isCancelled, let self else { return }
                guard await self.deliver(snapshot.cacheJSON, health: snapshot.health, generation: current) else { return }
                do { try await Task.sleep(until: started.advanced(by: .seconds(1)), clock: .continuous) } catch { return }
            }
        }
    }

    private func deliver(_ snapshot: String?, health: NvpOriginHealth?, generation current: Int) -> Bool {
        guard current == generation else { return false }
        ipc.scriptMessage("fastio-cache", snapshot ?? "{}")
        if let health { onHealth?(health) }
        return true
    }
}
