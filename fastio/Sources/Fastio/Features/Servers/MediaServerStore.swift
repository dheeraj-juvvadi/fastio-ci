import Foundation
import Combine

@MainActor final class MediaServerStore: ObservableObject {
    static let shared = MediaServerStore()
    @Published private(set) var connections: [MediaServerConnection] = []
    @Published private(set) var busy: Set<UUID> = []
    @Published private(set) var errors: [UUID: String] = [:]
    @Published private(set) var revision = UUID()
    private var profileID: UUID?
    private var subscription: AnyCancellable?
    private var caches: [UUID: MediaServerCache] = [:]
    private var file: URL { ProfileLibraryStorage.file("media-servers", profileID: profileID) }

    private init() {
        loadProfile(Settings.shared.activeProfileID)
        subscription = Settings.shared.$activeProfileID.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] id in
            self?.loadProfile(id)
        }
    }

    /// A corrupt connections file must not become an empty list that the next
    /// save then writes back over the only copy.
    static func loadConnections(from file: URL) -> [MediaServerConnection] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        guard let decoded = try? JSONDecoder().decode([MediaServerConnection].self, from: data) else {
            UnreadableFile.preserve(file)
            return []
        }
        return decoded
    }

    private func loadProfile(_ id: UUID?) {
        profileID = id
        connections = []; caches = [:]; errors = [:]; busy = []
        connections = Self.loadConnections(from: file)
        for connection in connections {
            if let data = try? Data(contentsOf: cacheFile(connection.id)) {
                caches[connection.id] = try? JSONDecoder().decode(MediaServerCache.self, from: data)
            }
        }
        revision = UUID()
    }

    func connect(provider: MediaServerProvider, address: String, username: String, secret: String) async throws {
        let profile = profileID
        let (connection, token) = try await MediaServerClient.connect(provider: provider, address: address, username: username, secret: secret)
        try saveConnection(connection, token: token, expectedProfile: profile)
    }

    func saveConnection(_ connection: MediaServerConnection, token: String, expectedProfile profile: UUID?) throws {
        guard profile == profileID, !Task.isCancelled else { throw CancellationError() }
        if connections.contains(where: { $0.provider == connection.provider && $0.address == connection.address && $0.userID == connection.userID }) {
            throw SourceServiceError.unsupported("This server account is already connected. Remove it before reconnecting.")
        }
        try SourceCredentialVault.save(token, id: connection.id.uuidString)
        connections.append(connection)
        do { try save() } catch {
            connections.removeAll { $0.id == connection.id }
            SourceCredentialVault.remove(connection.id.uuidString)
            throw error
        }
        revision = UUID()
    }

    func setSelected(_ value: Bool, libraryID: String, connectionID: UUID) {
        guard let i = connections.firstIndex(where: { $0.id == connectionID }),
              let j = connections[i].libraries.firstIndex(where: { $0.id == libraryID }) else { return }
        let previous = connections[i].libraries[j].selected
        connections[i].libraries[j].selected = value
        do { try save(); revision = UUID() } catch {
            connections[i].libraries[j].selected = previous
            errors[connectionID] = "Could not save library selection."
        }
    }

    func remove(_ id: UUID) {
        let previous = connections
        connections.removeAll { $0.id == id }
        do { try save() } catch { connections = previous; errors[id] = "Could not remove the server."; return }
        if let removed = previous.first(where: { $0.id == id && $0.provider == .silo }),
           let token = SourceCredentialVault.read(id.uuidString),
           let silo = try? SiloClient(connection: removed, token: token) {
            Task { await SiloClient.logout(base: removed.address, access: silo.credential.access) }
        }
        SourceCredentialVault.remove(id.uuidString)
        caches[id] = nil; errors[id] = nil
        try? FileManager.default.removeItem(at: cacheFile(id))
        revision = UUID()
    }

    func sync(_ id: UUID, testOnly: Bool = false) async {
        guard let connection = connections.first(where: { $0.id == id }), !busy.contains(id) else { return }
        let profile = profileID
        busy.insert(id); errors[id] = nil
        defer { if profile == profileID { busy.remove(id) } }
        do {
            guard let token = SourceCredentialVault.read(id.uuidString) else { throw SourceServiceError.authentication }
            if testOnly {
                let libraries = try await MediaServerClient.libraries(connection, token: token)
                guard profile == profileID, !Task.isCancelled,
                      let index = connections.firstIndex(where: { $0.id == id }) else { return }
                connections[index].libraries = libraries.map { library in
                    var updated = library
                    updated.selected = connection.libraries.first { $0.id == library.id }?.selected ?? true
                    return updated
                }
            } else {
                let cache = try await MediaServerClient.sync(connection, token: token)
                guard profile == profileID, !Task.isCancelled,
                      let index = connections.firstIndex(where: { $0.id == id }) else { return }
                try JSONEncoder().encode(cache).write(to: cacheFile(id), options: .atomic)
                caches[id] = cache
                connections[index].lastSync = cache.snapshot.fetchedAt
            }
            try save()
            revision = UUID()
        } catch {
            guard profile == profileID, !Task.isCancelled else { return }
            errors[id] = LogRedaction.redact((error as? SourceServiceError)?.errorDescription ?? "Could not sync the server. Check the connection and retry.")
            revision = UUID()
        }
    }

    func isConnected(_ source: LibrarySource) -> Bool { connections.contains { $0.enabled && $0.provider.librarySource == source } }

    func snapshot(_ source: LibrarySource) -> RemoteLibrarySnapshot {
        var result = RemoteLibrarySnapshot()
        var dates: [Date] = []
        var itemIndices: [String: Int] = [:]
        for connection in connections where connection.enabled && connection.provider.librarySource == source {
            guard let cache = caches[connection.id] else { continue }
            dates.append(cache.snapshot.fetchedAt)
            let selected = Set(connection.libraries.filter(\.selected).map { "server:\(connection.id):\($0.id)" })
            result.lists += cache.snapshot.lists.filter { selected.contains($0.id) }
            for item in cache.snapshot.items where !item.listKeys.isDisjoint(with: selected) {
                if let index = itemIndices[item.displayKey] {
                    result.items[index].listKeys.formUnion(item.listKeys.intersection(selected))
                } else {
                    var filtered = item
                    filtered.listKeys.formIntersection(selected)
                    itemIndices[item.displayKey] = result.items.count
                    result.items.append(filtered)
                }
            }
            result.watchedKeys.formUnion(cache.snapshot.watchedKeys)
        }
        result.fetchedAt = dates.min() ?? .distantPast
        return result
    }

    private func cacheFile(_ id: UUID) -> URL { ProfileLibraryStorage.file("server-\(id)", profileID: profileID) }
    func matches(_ item: MediaItem) -> [(MediaServerConnection, String)] {
        let key = "\(item.type.rawValue):\(item.id)"
        return connections.filter(\.enabled).compactMap { connection in
            guard let cache = caches[connection.id],
                  let record = cache.snapshot.items.first(where: { $0.displayKey == key }) else { return nil }
            let selected = Set(connection.libraries.filter(\.selected).map { "server:\(connection.id):\($0.id)" })
            guard let reference = cache.playableReference(for: record, selected: selected) else { return nil }
            return (connection, reference.itemID)
        }
    }

    private func save() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(connections).write(to: file, options: .atomic)
    }
}
