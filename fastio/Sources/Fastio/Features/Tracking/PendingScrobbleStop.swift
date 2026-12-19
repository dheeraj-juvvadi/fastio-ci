import Foundation

/// A `stop` scrobble is the one tracker event that cannot be rebuilt from
/// progress: without it the provider keeps the title in its "watching" list.
/// It is therefore the only event that is retried, and the only one written to
/// disk before it is attempted, so a retry still owed at quit is sent on the
/// next launch.
struct PendingScrobbleStop: Codable, Equatable {
    var entry: WatchHistoryEntry
    var percent: Double
    /// 1 means "one retry still owed" — scheduled in this run, or owed by a run
    /// that quit before the retry fired.
    var attempts: Int = 1
}

enum PendingScrobbleStopStore {
    static var fileURL: URL {
        StoreLocation.directory.appendingPathComponent("pending-scrobble.json")
    }

    static func load(from file: URL = PendingScrobbleStopStore.fileURL) -> PendingScrobbleStop? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        do {
            return try JSONDecoder().decode(PendingScrobbleStop.self, from: data)
        } catch {
            UnreadableFile.preserve(file, error: error)
            return nil
        }
    }

    static func save(_ stop: PendingScrobbleStop, to file: URL = PendingScrobbleStopStore.fileURL) {
        guard let data = try? JSONEncoder().encode(stop) else { return }
        try? FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? data.write(to: file, options: .atomic)
    }

    static func clear(from file: URL = PendingScrobbleStopStore.fileURL) {
        try? FileManager.default.removeItem(at: file)
    }
}

/// Retry policy for scrobbles: exactly one retry, only for `stop`, and only
/// when the failure was throttling or transport. A 401/404 stop is not retried.
enum ScrobbleStopRetry {
    /// TorBox-style minimum: a throttle that says "retry in 2 s" still gets 30 s
    /// so the retry is spread away from the caller that just hammered the host.
    static let minimumDelay: TimeInterval = 30

    static func delay(action: TrackingScrobbleAction, attempts: Int, error: Error) -> TimeInterval? {
        guard action == .stop, attempts == 0 else { return nil }
        if let tracking = error as? TrackingError {
            switch tracking {
            case .rateLimited(let retryAfter):
                return max(retryAfter, minimumDelay)
            case .transport:
                return minimumDelay
            default:
                return nil
            }
        }
        if error is URLError { return minimumDelay }
        return nil
    }
}
