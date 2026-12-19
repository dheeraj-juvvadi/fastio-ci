import Foundation
import Combine

enum HomeCatalogFailure: Equatable {
    case offline
    case http(Int)
    case addonUnavailable
    case other
}

@MainActor
final class HomeCatalogLoader: ObservableObject {
    @Published private(set) var items: [MediaItem]?
    @Published private(set) var failure: HomeCatalogFailure?

    private var loadedID: HomeCatalogRequestIdentity?
    private var generation = UUID()

    func load(_ section: HomeCatalogSection) async {
        guard loadedID != section.requestIdentity else { return }
        generation = UUID()
        let run = generation
        loadedID = section.requestIdentity
        failure = nil
        items = nil
        guard section.catalog.canDiscover, let client = section.addon.makeClient() else {
            failure = .addonUnavailable
            return
        }
        do {
            let response = try await client.catalog(
                type: section.catalog.type,
                id: section.requestCatalogID,
                limit: nil
            )
            guard generation == run else { return }
            try Task.checkCancellation()
            var seen = Set<String>()
            items = response.metas.filter { seen.insert("\($0.type.rawValue):\($0.id)").inserted }
        } catch let error as AddonError {
            guard generation == run else { return }
            if Task.isCancelled { loadedID = nil; return }
            switch error {
            case .offline:
                failure = .offline
            case .http(let status, _):
                failure = .http(status)
            default:
                failure = .other
            }
        } catch {
            guard generation == run else { return }
            if Task.isCancelled { loadedID = nil; return }
            failure = .other
        }
    }

    func retry(_ section: HomeCatalogSection) async {
        loadedID = nil
        await load(section)
    }
}

