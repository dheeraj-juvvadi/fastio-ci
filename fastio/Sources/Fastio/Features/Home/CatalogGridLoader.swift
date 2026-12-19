import Foundation
import Combine

/// Addons choose their own page length; `limit` is a request, not an EOF signal.
@MainActor
final class CatalogGridLoader: ObservableObject {
    typealias FetchPage = (HomeCatalogSection, Int) async throws -> [MediaItem]

    @Published private(set) var items: [MediaItem] = []
    @Published private(set) var loading = false
    @Published private(set) var failed = false
    @Published private(set) var reachedEnd = false

    private var loadedID: HomeCatalogRequestIdentity?
    var scrollOffset: CGFloat = 0
    private var nextSkip = 0
    private var duplicatePages = 0
    private var generation = UUID()
    private let fetchPage: FetchPage

    init(fetchPage: @escaping FetchPage = { section, skip in
        guard let client = section.addon.makeClient() else {
            throw URLError(.badURL)
        }
        return try await client.catalog(type: section.catalog.type, id: section.requestCatalogID,
                                        skip: skip == 0 ? nil : skip, limit: nil).metas
    }) {
        self.fetchPage = fetchPage
    }

    func clear() {
        generation = UUID()
        loadedID = nil
        scrollOffset = 0
        items = []
        loading = false
        failed = false
        reachedEnd = true
    }

    func loadFirst(section: HomeCatalogSection) async {
        guard loadedID != section.requestIdentity else { return }
        generation = UUID()
        loadedID = section.requestIdentity
        scrollOffset = 0
        items = []
        nextSkip = 0
        duplicatePages = 0
        reachedEnd = false
        failed = false
        await fetch(section: section, skip: 0)
    }

    func retry(section: HomeCatalogSection) async {
        loadedID = nil
        await loadFirst(section: section)
    }

    func loadMore(section: HomeCatalogSection) async {
        guard loadedID == section.requestIdentity, !loading, !reachedEnd else { return }
        await fetch(section: section, skip: nextSkip)
    }

    private func fetch(section: HomeCatalogSection, skip: Int) async {
        let run = generation
        loading = true
        failed = false
        defer { if generation == run { loading = false } }
        do {
            guard section.catalog.canDiscover else { throw URLError(.badURL) }
            let metas = try await fetchPage(section, skip)
            guard generation == run else { return }
            try Task.checkCancellation()
            var seen = Set(items.map(\.id))
            let fresh = metas.filter { seen.insert($0.id).inserted }
            items.append(contentsOf: fresh)
            // Advance by raw count, including duplicates, to preserve the server offset.
            nextSkip = skip + metas.count
            // Allow overlapping pages, but bound addons that ignore skip entirely.
            duplicatePages = fresh.isEmpty ? duplicatePages + 1 : 0
            let canContinue = section.supportsSkip || metas.count >= 100
            reachedEnd = !canContinue || metas.isEmpty || duplicatePages >= 3
        } catch {
            guard generation == run else { return }
            failed = true
            // Keep the offset and existing items so a retry repeats the failed page.
            // Allow a cancelled first load to restart when its view appears again.
            if Task.isCancelled && skip == 0 { loadedID = nil }
        }
    }
}

/// Keep recently visited grids with the Home navigation stack. A saved offset
/// is useful only while the corresponding loaded pages are still available.
@MainActor
final class CatalogGridHistory: ObservableObject {
    private struct Entry {
        let identity: HomeCatalogRequestIdentity
        let loader: CatalogGridLoader
    }
    private var entries: [Entry] = []
    private var owner: UUID?
    private let makeLoader: @MainActor () -> CatalogGridLoader

    init(makeLoader: @escaping @MainActor () -> CatalogGridLoader = { CatalogGridLoader() }) {
        self.makeLoader = makeLoader
    }

    func loader(for section: HomeCatalogSection, profile: UUID?) -> CatalogGridLoader {
        if owner != profile { entries.removeAll(); owner = profile }
        if let index = entries.firstIndex(where: { $0.identity == section.requestIdentity }) {
            let entry = entries.remove(at: index)
            entries.append(entry)
            return entry.loader
        }
        let loader = makeLoader()
        entries.append(Entry(identity: section.requestIdentity, loader: loader))
        if entries.count > 4 { entries.removeFirst() }
        return loader
    }
}
