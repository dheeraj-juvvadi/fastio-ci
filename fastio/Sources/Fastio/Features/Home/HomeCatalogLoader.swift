import Foundation
import Combine

/// One Home request scope. The hero and a nearby row can overlap, or one
/// can arrive just after the other has finished decoding the provider page.
/// A new profile or addon snapshot gets a new scope, including its flights.
actor HomeCatalogPages: Equatable {
    nonisolated static func == (lhs: HomeCatalogPages, rhs: HomeCatalogPages) -> Bool { lhs === rhs }

    nonisolated let profile: UUID?
    private let flights = SingleFlight()
    private struct Page {
        let items: [MediaItem]
        let expires: ContinuousClock.Instant
    }
    private var pages: [HomeCatalogRequestIdentity: Page] = [:]

    init(profile: UUID?) { self.profile = profile }

    fileprivate func firstPage(for key: HomeCatalogRequestIdentity,
                               read: @escaping @Sendable () async throws -> [MediaItem]) async throws -> [MediaItem] {
        try Task.checkCancellation()
        if let page = pages[key], page.expires > .now { return page.items }
        return try await flights.value(for: key) { [self] in
            // Recheck after admission. The previous flight may have retired
            // between the first lookup and this caller reaching SingleFlight.
            try await fetch(key, read: read)
        }
    }

    private func fetch(_ key: HomeCatalogRequestIdentity,
                       read: @Sendable () async throws -> [MediaItem]) async throws -> [MediaItem] {
        if let page = pages[key], page.expires > .now { return page.items }
        let items = try await read()
        try Task.checkCancellation()
        // Store only successfully decoded, complete pages. Bound the handoff
        // even on long scrolling visits and let the normal cache revalidate.
        let now = ContinuousClock.now
        pages = pages.filter { $0.value.expires > now }
        if pages.count >= 12, let oldest = pages.min(by: { $0.value.expires < $1.value.expires }) {
            pages.removeValue(forKey: oldest.key)
        }
        pages[key] = Page(items: items, expires: now + .seconds(30))
        return items
    }

    func waiterCount(for section: HomeCatalogSection) async -> Int {
        await flights.waiterCount(for: section.requestIdentity, as: [MediaItem].self)
    }
}

extension HomeCatalogClient {
    /// Fetch with the configured extras verbatim. Some addons reject limit,
    /// and both shuffle and the raw skip cursor need the untrimmed page.
    func homePageOne(_ section: HomeCatalogSection, sharing pages: HomeCatalogPages?) async throws -> [MediaItem] {
        let read: @Sendable () async throws -> [MediaItem] = {
            try await self.catalog(type: section.catalog.type, id: section.requestCatalogID, skip: nil, limit: nil).metas
        }
        guard let pages else { return try await read() }
        return try await pages.firstPage(for: section.requestIdentity, read: read)
    }
}

enum HomeCatalogFailure: Equatable, Sendable {
    case offline
    case http(Int)
    case addonUnavailable
    case other
}

/// Only the Home shelf opts into filling a short first page. Keep unrelated
/// preference and history changes out of the SwiftUI task identity.
struct HomeCatalogShelfRequest: Equatable, Sendable {
    let visible: Bool
    let source: HomeCatalogRequestIdentity
    let profile: UUID?
    let limit: Int
    let hideUnreleased: Bool
    let retryID: Int
    let pages: HomeCatalogPages?

    init(visible: Bool, section: HomeCatalogSection, profile: UUID?, isTop10: Bool,
         hideUnreleased: Bool, retryID: Int = 0, previewLimit: Int = 18, pages: HomeCatalogPages? = nil) {
        self.visible = visible
        source = section.requestIdentity
        self.profile = profile
        limit = isTop10 ? 10 : max(18, previewLimit)
        self.hideUnreleased = hideUnreleased
        self.retryID = retryID
        self.pages = pages?.profile == profile ? pages : nil
    }
}

@MainActor
final class HomeCatalogLoader: ObservableObject {
    @Published private(set) var items: [MediaItem]?
    @Published private(set) var failure: HomeCatalogFailure?
    /// The first page is already available, but its permitted preview may
    /// still be empty while a later page is in flight.
    @Published private(set) var isFilling = false
    /// A valid continuation remains after the bounded preview. Merely
    /// advertising skip is insufficient if the provider already ran out.
    @Published private(set) var hasMore = false

    private struct Identity: Equatable {
        let source: HomeCatalogRequestIdentity
        let profile: UUID?
        let retryID: Int?
        let pages: HomeCatalogPages?
    }

    private struct Cursor {
        let catalogID: String
        var skip: Int
        var pagesLeft = 3

        /// Page one uses the configured ID verbatim. For later pages the
        /// client appends skip itself, so move any starting offset out of the ID.
        init?(catalogID: String, rawCount: Int) {
            let (path, query) = AddonClient.splitExtra(catalogID)
            let offsets = query.filter { $0.0.lowercased() == "skip" }
            guard let value = offsets.first?.1 else {
                self.catalogID = catalogID
                skip = rawCount
                return
            }
            guard offsets.count == 1, value.utf8.allSatisfy({ (48...57).contains($0) }),
                  let base = Int(value), base <= Int.max - rawCount else { return nil }
            let rest = query.filter { $0.0.lowercased() != "skip" }.map {
                AddonClient.percentEncodeQueryComponent($0.0) + "=" + AddonClient.percentEncodeQueryComponent($0.1)
            }
            self.catalogID = rest.isEmpty ? path : path + "?" + rest.joined(separator: "&")
            skip = base + rawCount
        }
    }

    typealias ClientFactory = (InstalledAddon) -> (any HomeCatalogClient)?
    private let clientFactory: ClientFactory
    private var loadedID: Identity?
    private var shelf: HomeCatalogShelfRequest?
    private var firstPage: (count: Int, cursor: Cursor)?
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

    private func cancelPending() {
        pending?.cancel()
        pending = nil
        generation = UUID()
        if isFilling { isFilling = false }
    }

    private func start(_ section: HomeCatalogSection, request: HomeCatalogShelfRequest?, retry: Bool) async {
        guard !Task.isCancelled else { return }
        let source = section.requestIdentity
        if let request {
            guard request.source == source else { return }
            guard request.visible else { cancelPending(); return }
        }
        let identity = Identity(source: source, profile: request?.profile, retryID: request?.retryID, pages: request?.pages)
        let replace = retry || identity != loadedID
        if !replace, shelf == request {
            if let pending, !pending.isCancelled { return }
            if failure != nil || (items != nil && cursor == nil) { return }
        }
        cancelPending()
        let run = generation
        loadedID = identity
        if hasMore { hasMore = false }
        if replace {
            if failure != nil { failure = nil }
            if items != nil { items = nil }
            firstPage = nil
            cursor = nil
        } else if shelf != request, let firstPage, let items {
            // The ranked slot or release filter changed. Only the extras
            // were trimmed for the former settings. Reuse page one intact.
            if items.count > firstPage.count { self.items = Array(items.prefix(firstPage.count)) }
            cursor = firstPage.cursor
        }
        shelf = request
        guard failure == nil, items == nil || cursor != nil else { return }
        // A cancelled task can still be awaiting its addon's response when
        // the same row reappears. Its replacement owns a new generation.
        let work = Task { [weak self] in
            guard let self, !Task.isCancelled, self.generation == run else { return }
            await self.fetch(section, request: request, retry: retry, run: run)
        }
        pending = work
        await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        if generation == run {
            pending = nil
            if isFilling { isFilling = false }
        }
    }

    private func fetch(_ section: HomeCatalogSection, request: HomeCatalogShelfRequest?, retry: Bool, run: UUID) async {
        guard section.catalog.canDiscover, let client = clientFactory(section.addon) else {
            if items == nil { failure = .addonUnavailable }
            return
        }
        let type = section.catalog.type
        do {
            var seen = Set<String>()
            func unique(_ item: MediaItem) -> Bool {
                seen.insert("\(item.type.rawValue):\(item.id)").inserted
            }
            if items == nil {
                // A manual retry owns its read, even if a hero request for
                // the same source is still pending or recently succeeded.
                let pages = retry || (request?.retryID ?? 0) != 0 ? nil : request?.pages
                let page = try await client.homePageOne(section, sharing: pages)
                guard generation == run, !Task.isCancelled else { return }
                // Most providers already return unique titles. Keep the
                // shared array's storage in that case, even for long pages.
                var initial = page
                seen.reserveCapacity(page.count)
                if !page.allSatisfy(unique) {
                    seen.removeAll(keepingCapacity: true)
                    initial = page.filter(unique)
                }
                if request != nil, section.supportsSkip, !page.isEmpty,
                   let next = Cursor(catalogID: section.requestCatalogID, rawCount: page.count) {
                    firstPage = (initial.count, next)
                    cursor = next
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
            if needed > 0, next.pagesLeft > 0, !Task.isCancelled { isFilling = true }
            var canContinue = true
            while needed > 0, next.pagesLeft > 0 {
                guard generation == run, !Task.isCancelled else { return }
                let page = try await client.catalog(type: type, id: next.catalogID, skip: next.skip, limit: nil).metas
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
                guard seen.count > before else { canContinue = false; break }
                if !fresh.isEmpty { items?.append(contentsOf: fresh) }
                guard next.skip <= Int.max - page.count else { canContinue = false; break }
                next.skip += page.count
                next.pagesLeft -= 1
                cursor = next
            }
            if canContinue { hasMore = true }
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

