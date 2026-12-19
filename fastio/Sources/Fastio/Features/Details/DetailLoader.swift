import Foundation
import Combine

// MARK: - Addon capability checks
//
// Port of the upstream lookup the details/streams screens use
// (`findReadyMetaManifests` / `supportsStream`): an addon serves a request when
// it is enabled, its manifest advertises the resource for the type, and the
// media id matches the declared idPrefixes. Addons whose manifest has not been
// cached yet are treated as candidates and left to fail at fetch time.

enum DetailAddonCapability {
    static func candidates(
        settings: Settings,
        resource: String,
        type: String,
        id: String
    ) -> [InstalledAddon] {
        settings.addons.filter { addon in
            guard addon.enabled else { return false }
            guard let manifest = addon.manifest else { return true }
            return manifest.supports(resource: resource, type: type, id: id)
        }
    }
}

// MARK: - Full meta loader
//
// Follows MetaDetailsRepository: pick addons that provide the `meta` resource,
// fetch the full MetaDetails one at a time, and merge the richer result over the
// catalog-provided stub. On total failure the catalog item still renders.

@MainActor
final class MetaDetailLoader: ObservableObject {
    @Published private(set) var item: MediaItem {
        didSet { if item.videos != oldValue.videos { episodeRevision &+= 1 } }
    }
    private(set) var episodeRevision = 0
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    typealias Request = @MainActor () async throws -> MediaItem?

    private let initialItem: MediaItem
    private var loadedKey: String?
    private var requestID = UUID()

    init(item: MediaItem) {
        self.item = item
        initialItem = item
    }

    /// A provider can ignore cancellation. Invalidate its generation now so
    /// an immediate return may start the same lookup before that call unwinds.
    func cancelPending() {
        guard isLoading else { return }
        requestID = UUID()
        loadedKey = nil
        isLoading = false
    }

    func load(settings: Settings) async {
        await load(settings: settings, force: false)
    }

    func retry(settings: Settings) async {
        await load(settings: settings, force: true)
    }

    private func load(settings: Settings, force: Bool) async {
        let seed = initialItem
        var requests: [Request] = []
        var failureMessage = "Couldn't load metadata."
        if let (connection, remoteID) = MediaServerStore.shared.matches(seed).first {
            requests.append {
                guard let token = SourceCredentialVault.read(connection.id.uuidString) else {
                    throw SourceServiceError.authentication
                }
                return try await MediaServerClient.metadata(seed, connection: connection, remoteID: remoteID, token: token)
            }
            if seed.id.hasPrefix("srv1:") {
                failureMessage = "Could not load this server's episodes. Check its connection and retry."
            }
        }
        if requests.isEmpty || !seed.id.hasPrefix("srv1:") {
            let candidates = DetailAddonCapability.candidates(
                settings: settings, resource: "meta", type: seed.type.rawValue, id: seed.id
            )
            for addon in candidates {
                guard let client = addon.makeClient() else { continue }
                requests.append { try await client.meta(type: seed.type.rawValue, id: seed.id).meta }
            }
        }
        await load(profileID: settings.activeProfileID, currentProfileID: { settings.activeProfileID },
                   requests: requests, failureMessage: failureMessage, force: force)
    }

    /// Network seam also exercises cancellation and profile changes without touching
    /// the user's settings, credentials, servers or history in regression tests.
    func load(profileID: UUID?, currentProfileID: () -> UUID?, requests: [Request],
              failureMessage: String = "Couldn't load metadata.", force: Bool = false) async {
        let key = "\(profileID?.uuidString ?? "default")/\(initialItem.type.rawValue)/\(initialItem.id)"
        guard force || loadedKey != key else { return }
        if loadedKey != key, item != initialItem { item = initialItem }
        loadedKey = key
        let request = UUID()
        requestID = request
        if !isLoading { isLoading = true }
        if errorMessage != nil { errorMessage = nil }
        defer {
            if requestID == request {
                isLoading = false
                // A disappearing screen may return with the same StateObject.
                // Cancellation must not permanently cache an unfinished load.
                if Task.isCancelled || profileID != currentProfileID() { loadedKey = nil }
            }
        }
        func isCurrent() -> Bool {
            requestID == request && !Task.isCancelled && profileID == currentProfileID()
        }
        guard isCurrent() else { return }
        guard !requests.isEmpty else {
            errorMessage = "No installed addon provides metadata for this title."
            return
        }
        for fetch in requests {
            guard isCurrent() else { return }
            do {
                let meta = try await fetch()
                guard isCurrent() else { return }
                if let meta {
                    let merged = Self.merged(meta, fallback: item)
                    if merged != item { item = merged }
                    return
                }
            } catch {
                guard isCurrent() else { return }
            }
        }
        guard isCurrent() else { return }
        errorMessage = failureMessage
    }

    /// Fetched meta wins field-by-field; the catalog stub fills any gap.
    static func merged(_ meta: MediaItem, fallback: MediaItem) -> MediaItem {
        var out = meta
        if out.poster == nil { out.poster = fallback.poster }
        if out.background == nil { out.background = fallback.background }
        if out.logo == nil { out.logo = fallback.logo }
        if out.description == nil { out.description = fallback.description }
        if out.year == nil { out.year = fallback.year }
        if out.rating == nil { out.rating = fallback.rating }
        if out.genres == nil { out.genres = fallback.genres }
        if out.releaseInfo == nil { out.releaseInfo = fallback.releaseInfo }
        if out.runtime == nil { out.runtime = fallback.runtime }
        if out.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || out.name == out.id {
            out.name = fallback.name
        }
        if (out.videos ?? []).isEmpty { out.videos = fallback.videos }
        if out.trailers?.isEmpty != false { out.trailers = fallback.trailers }
        if out.trailerStreams?.isEmpty != false { out.trailerStreams = fallback.trailerStreams }
        return out
    }
}
