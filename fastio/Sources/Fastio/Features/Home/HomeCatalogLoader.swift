import Foundation
import Combine

enum HomeCatalogFailure: Equatable {
    case offline
    case http(Int)
    case addonUnavailable
    case other
}

/// Only the Home shelf opts into filling a short first page. Keep unrelated
/// preference and history changes out of the SwiftUI task identity.
struct HomeCatalogShelfRequest: Equatable {
    let visible: Bool
    let source: HomeCatalogRequestIdentity
    let profile: UUID?
    let limit: Int
    let hideUnreleased: Bool
    let retryID: Int

    init(visible: Bool, section: HomeCatalogSection, profile: UUID?, isTop10: Bool,
         hideUnreleased: Bool, retryID: Int = 0) {
        self.visible = visible
        source = section.requestIdentity
        self.profile = profile
        limit = isTop10 ? 10 : 18
        self.hideUnreleased = hideUnreleased
        self.retryID = retryID
    }
}

@MainActor
final class HomeCatalogLoader: ObservableObject {
    @Published private(set) var items: [MediaItem]?
    @Published private(set) var failure: HomeCatalogFailure?

    private struct Identity: Equatable {
        let source: HomeCatalogRequestIdentity
        let profile: UUID?
        let retryID: Int?
    }

    private struct Cursor {
        var skip: Int
        var pagesLeft = 3
    }

    typealias ClientFactory = (InstalledAddon) -> HomeCatalogClient?
    private let clientFactory: ClientFactory
    private var loadedID: Identity?
    private var shelf: HomeCatalogShelfRequest?
    private var firstPage: (count: Int, rawCount: Int)?
    private var cursor: Cursor?
    private var pending: Task<Void, Never>?
    private var generation = UUID()

    init(clientFactory: @escaping ClientFactory = { $0.makeClient() }) {
        self.clientFactory = clientFactory
    }

    func load(_ section: HomeCatalogSection, shelf: HomeCatalogShelfRequest? = nil) async {
        await start(section, request: shelf, retry: false)
    }

    func retry(_ section: HomeCatalogSection, shelf: HomeCatalogShelfRequest? = nil) async {
        await start(section, request: shelf, retry: true)
    }

    private func start(_ section: HomeCatalogSection, request: HomeCatalogShelfRequest?, retry: Bool) async {
        guard !Task.isCancelled else { return }
        let source = section.requestIdentity
        if let request {
            guard request.source == source else { return }
            guard request.visible else {
                pending?.cancel()
                pending = nil
                generation = UUID()
                return
            }
        }
        let identity = Identity(source: source, profile: request?.profile, retryID: request?.retryID)
        let replace = retry || identity != loadedID
        if !replace, shelf == request {
            if let pending, !pending.isCancelled { return }
            if failure != nil || (items != nil && cursor == nil) { return }
        }
        pending?.cancel()
        pending = nil
        generation = UUID()
        let run = generation
        loadedID = identity
        if replace {
            if failure != nil { failure = nil }
            if items != nil { items = nil }
            firstPage = nil
            cursor = nil
        } else if shelf != request, let firstPage, let items {
            // The ranked slot or release filter changed. Only the extras
            // were trimmed for the former settings. Reuse page one intact.
            if items.count > firstPage.count { self.items = Array(items.prefix(firstPage.count)) }
            cursor = Cursor(skip: firstPage.rawCount)
        }
        shelf = request
        guard failure == nil, items == nil || cursor != nil else { return }
        // A cancelled task can still be awaiting its addon's response when
        // the same row reappears. Its replacement owns a new generation.
        let work = Task { [weak self] in
            guard let self, !Task.isCancelled, self.generation == run else { return }
            await self.fetch(section, request: request, run: run)
        }
        pending = work
        await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        if generation == run { pending = nil }
    }

    private func fetch(_ section: HomeCatalogSection, request: HomeCatalogShelfRequest?, run: UUID) async {
        guard section.catalog.canDiscover, let client = clientFactory(section.addon) else {
            if items == nil { failure = .addonUnavailable }
            return
        }
        let id = section.requestCatalogID
        let type = section.catalog.type
        do {
            var seen = Set<String>()
            func unique(_ item: MediaItem) -> Bool {
                seen.insert("\(item.type.rawValue):\(item.id)").inserted
            }
            if items == nil {
                let page = try await client.catalog(type: type, id: id, skip: nil, limit: nil).metas
                guard generation == run, !Task.isCancelled else { return }
                // Shuffle needs the complete first page, including titles
                // beyond the visible shelf. Never ask an addon for a limit.
                let initial = page.filter(unique)
                if request != nil, section.supportsSkip, !page.isEmpty {
                    firstPage = (initial.count, page.count)
                    cursor = Cursor(skip: page.count)
                }
                items = initial
            } else if let items {
                for item in items { _ = unique(item) }
            }
            guard let request, var next = cursor else { return }
            let home = HomePreferences(hideUnreleased: request.hideUnreleased)
            let now = Date()
            var needed = request.limit
            for item in items ?? [] where home.permits(item, now: now) {
                needed -= 1
                if needed == 0 { break }
            }
            while needed > 0, next.pagesLeft > 0 {
                guard generation == run, !Task.isCancelled else { return }
                let page = try await client.catalog(type: type, id: id, skip: next.skip, limit: nil).metas
                guard generation == run, !Task.isCancelled else { return }
                let before = seen.count
                var fresh: [MediaItem] = []
                for item in page where unique(item) && home.permits(item, now: now) {
                    fresh.append(item)
                    needed -= 1
                    if needed == 0 { break }
                }
                // Empty or repeated pages mean the addon cannot advance.
                // A page of new but unreleased titles can still be followed.
                guard seen.count > before else { break }
                next.skip += page.count
                next.pagesLeft -= 1
                cursor = next
                if !fresh.isEmpty { items?.append(contentsOf: fresh) }
            }
            cursor = nil
        } catch {
            guard generation == run, !Task.isCancelled else { return }
            cursor = nil
            guard items == nil else { return }
            switch error {
            case AddonError.offline: failure = .offline
            case AddonError.http(let status, _): failure = .http(status)
            default: failure = .other
            }
        }
    }
}

