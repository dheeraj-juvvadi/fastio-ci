import Foundation

/// New files represent a single stop for one profile, provider and login.
/// Optional bindings let us decode the old global file without guessing its owner.
struct PendingScrobbleStop: Codable, Equatable, Sendable {
    var entry: WatchHistoryEntry
    var percent: Double
    /// 0 before the first send, 1 after a retryable failure. Old versions
    /// wrote 1 when a retry was still owed at process exit.
    var attempts: Int = 1
    var profileID: UUID?
    var provider: TrackingProviderId?
    var deliveryID: UUID?
    var grant: String?
    var retryAt: Date?
}

/// The single-file operations also read the legacy format. Only loadAll's
/// validated, individual deliveries are candidates for replay.
enum PendingScrobbleStopStore {
    static var fileURL: URL {
        StoreLocation.directory.appendingPathComponent("pending-scrobble.json")
    }

    private static func folder(in directory: URL) -> URL {
        directory.appendingPathComponent("pending-scrobble", isDirectory: true)
    }

    private static func file(_ id: UUID, in directory: URL) -> URL {
        folder(in: directory).appendingPathComponent(id.uuidString + ".json")
    }

    private static func isDeliveryFolder(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return values?.isDirectory == true && values?.isSymbolicLink != true
    }

    static func loadAll(in directory: URL = StoreLocation.directory,
                        log: (String) -> Void = { print($0) }) -> [PendingScrobbleStop] {
        let legacy = directory.appendingPathComponent("pending-scrobble.json")
        let manager = FileManager.default
        if manager.fileExists(atPath: legacy.path), isRegularFile(legacy) {
            if var stop = load(from: legacy), stop.profileID != nil, stop.provider != nil {
                migrateLegacy(&stop, from: legacy, in: directory)
            } else if manager.fileExists(atPath: legacy.path), clear(from: legacy) {
                log("[fastio] Dropped a legacy pending scrobble without a profile and provider binding.")
            }
        }

        guard isDeliveryFolder(folder(in: directory)) else { return [] }
        let files = (try? manager.contentsOfDirectory(
            at: folder(in: directory), includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return files.compactMap { url -> PendingScrobbleStop? in
            guard url.pathExtension == "json", UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil,
                  isRegularFile(url), let row = load(from: url) else { return nil }
            guard let id = row.deliveryID, url.lastPathComponent == id.uuidString + ".json",
                  row.profileID != nil, row.provider != nil, row.percent.isFinite,
                  row.entry.isScrobbleMedia, (0...1).contains(row.attempts) else {
                // Never let a mismatched filename acknowledge another delivery.
                if clear(from: url) { log("[fastio] Discarded an invalid pending scrobble.") }
                return nil
            }
            return row
        }.sorted { $0.entry.updatedAt < $1.entry.updatedAt }
    }

    private static func migrateLegacy(_ stop: inout PendingScrobbleStop, from legacy: URL, in directory: URL) {
        let id = stop.deliveryID ?? UUID()
        if stop.deliveryID == nil {
            stop.deliveryID = id
            guard save(stop, to: legacy) else { return }
        }
        let destinationFolder = folder(in: directory)
        do {
            try FileManager.default.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
            guard isDeliveryFolder(destinationFolder) else { return }
            let destination = file(id, in: directory)
            if isRegularFile(destination) {
                // An older migration may already have copied this delivery.
                clear(from: legacy)
            } else {
                // A same-volume move transfers ownership of the pending stop in one step.
                try FileManager.default.moveItem(at: legacy, to: destination)
            }
        } catch {
            print("[fastio] Could not migrate a pending scrobble.")
        }
    }

    private static func isRegularFile(_ file: URL) -> Bool {
        let values = try? file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        return values?.isRegularFile == true && values?.isSymbolicLink != true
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

    @discardableResult
    static func save(_ stop: PendingScrobbleStop, to file: URL = PendingScrobbleStopStore.fileURL) -> Bool {
        do {
            let data = try JSONEncoder().encode(stop)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: file, options: .atomic)
            return true
        } catch {
            print("[fastio] Could not persist a pending scrobble.")
            return false
        }
    }

    @discardableResult
    static func clear(from file: URL = PendingScrobbleStopStore.fileURL) -> Bool {
        guard isRegularFile(file) else { return false }
        do {
            try FileManager.default.removeItem(at: file)
            return true
        } catch CocoaError.fileNoSuchFile {
            return false
        } catch {
            print("[fastio] Could not remove a pending scrobble.")
            return false
        }
    }

    @discardableResult
    static func saveDelivery(_ stop: PendingScrobbleStop, in directory: URL = StoreLocation.directory) -> Bool {
        guard let id = stop.deliveryID, stop.profileID != nil, stop.provider != nil else { return false }
        let destinationFolder = folder(in: directory)
        guard !FileManager.default.fileExists(atPath: destinationFolder.path) || isDeliveryFolder(destinationFolder) else {
            print("[fastio] Pending scrobble directory is unavailable.")
            return false
        }
        return save(stop, to: file(id, in: directory))
    }

    static func clearDelivery(_ id: UUID, in directory: URL = StoreLocation.directory) {
        guard isDeliveryFolder(folder(in: directory)) else { return }
        clear(from: file(id, in: directory))
    }
}

/// The serial queue orders launch recovery, writes, acknowledgements and
/// deletions. Only termination waits synchronously for outstanding file I/O.
final class ScrobbleOutbox: Sendable {
    private let directory: URL
    private let queue = DispatchQueue(label: "com.fastio.tracking.pending-stops", qos: .utility)

    init(directory: URL) { self.directory = directory }

    func load(_ finish: @escaping @MainActor ([PendingScrobbleStop]) -> Void) {
        queue.async { [directory] in
            let rows = PendingScrobbleStopStore.loadAll(in: directory)
            DispatchQueue.main.async { finish(rows) }
        }
    }

    func save(_ stop: PendingScrobbleStop) {
        queue.async { [directory] in _ = PendingScrobbleStopStore.saveDelivery(stop, in: directory) }
    }

    func remove(_ id: UUID) {
        queue.async { [directory] in PendingScrobbleStopStore.clearDelivery(id, in: directory) }
    }

    /// A deletion can race the first scan and an immediate quit. Serialize
    /// the deletion behind the scan even if its main-actor callback never runs.
    func discardDuringLoad(_ matches: @escaping @Sendable (PendingScrobbleStop) -> Bool) {
        queue.async { [directory] in
            for row in PendingScrobbleStopStore.loadAll(in: directory) where matches(row) {
                if let id = row.deliveryID { PendingScrobbleStopStore.clearDelivery(id, in: directory) }
            }
        }
    }

    func waitForWrites() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { continuation.resume() }
        }
    }

    func flush() { queue.sync {} }
}

/// One scheduled retry, only for a stop. A lost connection can leave the
/// stop parked for the next connectivity change or launch.
enum ScrobbleStopRetry {
    static let minimumDelay: TimeInterval = 30

    static func delay(action: TrackingScrobbleAction, attempts: Int, error: Error) -> TimeInterval? {
        guard action == .stop, attempts == 0 else { return nil }
        if case let TrackingError.rateLimited(retryAfter) = error {
            return retryAfter.isFinite ? max(retryAfter, minimumDelay) : minimumDelay
        }
        return isTransport(error) ? minimumDelay : nil
    }

    static func isTransport(_ error: Error) -> Bool {
        if case TrackingError.transport = error { return true }
        if let error = error as? URLError { return error.code != .cancelled }
        return false
    }
}
