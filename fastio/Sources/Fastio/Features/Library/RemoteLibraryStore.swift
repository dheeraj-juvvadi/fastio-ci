import Foundation
import Combine
import CryptoKit

@MainActor final class RemoteLibraryStore: ObservableObject {
    @Published private(set) var snapshot: RemoteLibrarySnapshot?
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    @Published private(set) var identity = ""
    private var generation = UUID()

    static func identity(source: LibrarySource, profileID: UUID?, state: TrackerAuthState?) -> String {
        // The same account must keep its scroll state and disk snapshot
        // across independent renders and launches.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = (try? encoder.encode(state)) ?? Data()
        let digest = SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
        return "\(profileID?.uuidString ?? "guest"):\(source.rawValue):\(digest)"
    }

    func load(source: LibrarySource, profileID: UUID?, identity: String, connected: Bool) async {
        await load(source: source, profileID: profileID, identity: identity, connected: connected, reuseCached: false)
    }

    func release() {
        generation = UUID()
        snapshot = nil
        loading = false
        error = nil
        identity = ""
    }

    func load(source: LibrarySource, profileID: UUID?, identity: String, connected: Bool, reuseCached: Bool) async {
        guard !Task.isCancelled else { return }
        let generation = UUID()
        self.generation = generation
        self.identity = identity
        snapshot = nil
        error = nil
        loading = false
        guard connected else { return }
        if source.isMediaServer {
            snapshot = MediaServerStore.shared.snapshot(source)
            error = MediaServerStore.shared.connections.filter { $0.provider.librarySource == source }
                .compactMap { MediaServerStore.shared.errors[$0.id] }.first
            return
        }
        guard source.provider != nil else { return }
        let digest = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = ProfileLibraryStorage.file("remote-library-\(digest)", profileID: profileID)
        loading = true
        defer { if self.generation == generation { loading = false } }
        let saved = await Task.detached(priority: .utility) { () -> RemoteLibrarySnapshot? in
            guard let data = try? Data(contentsOf: file) else { return nil }
            return try? JSONDecoder().decode(RemoteLibrarySnapshot.self, from: data)
        }.value
        guard !Task.isCancelled, self.generation == generation,
              Settings.shared.activeProfileID == profileID else { return }
        snapshot = saved
        if reuseCached, saved != nil { return }
        do {
            var result = try await RemoteLibraryClient.fetch(source)
            guard !Task.isCancelled, self.generation == generation,
                  Settings.shared.activeProfileID == profileID else { return }
            guard result.items.count <= 20_000 else {
                throw TrackingError.invalidResponse("This source exceeds the current 20,000-title limit.")
            }
            result.fetchedAt = Date()
            snapshot = result
            try await Self.persist(result, to: file)
        } catch {
            guard !Task.isCancelled, self.generation == generation else { return }
            self.error = snapshot == nil
                ? "Could not load this source. Check its connection in Tracking; wait before retrying if throttled."
                : "Refresh failed. Showing the last saved snapshot; it may be out of date."
        }
    }

    /// Encoding and the atomic write both run off the main actor; the caller
    /// already published the snapshot, so a slow disk only delays the cache.
    nonisolated static func persist(_ snapshot: RemoteLibrarySnapshot, to file: URL) async throws {
        let data = try JSONEncoder().encode(snapshot)
        try await Task.detached(priority: .utility) {
            try Task.checkCancellation()
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: file, options: .atomic)
        }.value
    }
}
