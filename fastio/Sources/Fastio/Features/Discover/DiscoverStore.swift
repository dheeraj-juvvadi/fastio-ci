import Foundation
import Combine

// MARK: - Discover browse store
//
// Port of the discover half of `SearchRepository` (refreshDiscover,
// selectDiscoverType/Catalog/Genre, loadMoreDiscover, loadDiscoverFeed).
// Builds browse sources from the enabled addons' manifests, keeps a
// type/catalog/genre selection and pages the selected catalog with skip.

@MainActor
final class DiscoverStore: ObservableObject {
    @Published private(set) var typeOptions: [String] = []
    @Published private(set) var selectedType: String?
    @Published private(set) var catalogOptions: [DiscoverCatalogOption] = []
    @Published private(set) var selectedCatalogKey: String?
    @Published private(set) var selectedGenre: String?
    @Published private(set) var items: [MediaItem] = []
    @Published private(set) var isLoading = false
    @Published private(set) var canLoadMore = false
    @Published private(set) var emptyReason: DiscoverEmptyReason?
    @Published private(set) var errorMessage: String?

    static let pageSize = 100

    typealias FetchPage = (DiscoverCatalogOption, String?, Int) async throws -> [MediaItem]
    private let fetchPage: FetchPage
    private var duplicatePages = 0

    init(fetchPage: @escaping FetchPage = { catalog, genre, skip in
        guard let client = AddonClient(urlString: catalog.manifestURL) else {
            throw AddonError.invalidURL(catalog.manifestURL)
        }
        var id = catalog.catalogID
        if let genre, !genre.isEmpty {
            let encoded = AddonClient.percentEncodeQueryComponent(genre)
            id += "?genre=\(encoded)"
        }
        return try await client.catalog(type: catalog.type, id: id,
                                        skip: skip > 0 ? skip : nil, limit: nil).metas
    }) {
        self.fetchPage = fetchPage
    }

    private var sources: [DiscoverCatalogOption] = []
    private var nextSkip: Int?
    private var loadTask: Task<Void, Never>?

    var selectedCatalog: DiscoverCatalogOption? {
        catalogOptions.first { $0.key == selectedCatalogKey }
    }

    var genreOptions: [String] { selectedCatalog?.genreOptions ?? [] }

    // MARK: Refresh

    func refresh(addons: [InstalledAddon], force: Bool = false) {
        let enabled = addons.filter(\.enabled)
        let active = enabled.filter { $0.manifest != nil }
        if active.isEmpty {
            loadTask?.cancel()
            sources = []
            applyEmpty(.noActiveAddons, message: nil)
            return
        }

        let built = Self.buildSources(active)
        guard !built.isEmpty else {
            loadTask?.cancel()
            sources = []
            applyEmpty(.noDiscoverCatalogs, message: nil)
            return
        }
        sources = built

        let preferred = Self.loadPreferredCatalogKey()
        let current = selectedCatalogKey
        guard let selected = Self.resolveSource(built, preferred: preferred, current: current) else {
            applyEmpty(.noDiscoverCatalogs, message: nil)
            return
        }

        typeOptions = built.map(\.type).deduplicated()
        selectedType = selected.type
        catalogOptions = built.filter { $0.type == selected.type }
        selectedCatalogKey = selected.key
        selectedGenre = selected.resolveGenre(selectedGenre)
        items = []
        nextSkip = nil
        canLoadMore = false
        emptyReason = nil
        errorMessage = nil
        loadFeed(reset: true)
    }

    // MARK: Selection

    func selectType(_ type: String) {
        guard selectedType != type else { return }
        let options = sources.filter { $0.type == type }
        guard let first = options.first else {
            selectedType = type
            catalogOptions = []
            selectedCatalogKey = nil
            selectedGenre = nil
            items = []
            canLoadMore = false
            applyEmpty(.noDiscoverCatalogs, message: nil)
            return
        }
        selectedType = type
        catalogOptions = options
        selectedCatalogKey = first.key
        selectedGenre = first.resolveGenre(nil)
        items = []
        canLoadMore = false
        emptyReason = nil
        errorMessage = nil
        Self.savePreferredCatalogKey(first.key)
        loadFeed(reset: true)
    }

    func selectCatalog(_ key: String) {
        guard selectedCatalogKey != key,
              let catalog = catalogOptions.first(where: { $0.key == key }) else { return }
        selectedCatalogKey = catalog.key
        selectedGenre = catalog.resolveGenre(nil)
        items = []
        canLoadMore = false
        emptyReason = nil
        errorMessage = nil
        Self.savePreferredCatalogKey(catalog.key)
        loadFeed(reset: true)
    }

    func selectGenre(_ genre: String?) {
        guard let catalog = selectedCatalog else { return }
        let normalized = catalog.resolveGenre(genre)
        guard selectedGenre != normalized else { return }
        selectedGenre = normalized
        items = []
        canLoadMore = false
        emptyReason = nil
        errorMessage = nil
        loadFeed(reset: true)
    }

    func loadMore() {
        guard !isLoading, canLoadMore else { return }
        loadFeed(reset: false)
    }

    // MARK: Feed

    private func loadFeed(reset: Bool) {
        loadTask?.cancel()
        guard let catalog = selectedCatalog else { return }
        let requestedSkip = reset ? 0 : (nextSkip ?? 0)

        isLoading = true
        canLoadMore = false
        emptyReason = nil
        errorMessage = nil
        if reset { items = []; duplicatePages = 0 }

        let genre = selectedGenre
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let metas = try await fetchPage(catalog, genre, requestedSkip)
                guard !Task.isCancelled else { return }
                self.applyPage(
                    metas,
                    catalog: catalog,
                    requestedSkip: requestedSkip,
                    reset: reset
                )
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.isLoading = false
                self.canLoadMore = false
                self.emptyReason = .requestFailed
                self.errorMessage = "The selected addon could not return titles. Check its connection and try again."
            }
        }
    }

    private func applyPage(
        _ metas: [MediaItem],
        catalog: DiscoverCatalogOption,
        requestedSkip: Int,
        reset: Bool
    ) {
        let previous = reset ? [] : items
        var seen = Set(previous.map { "\($0.type.rawValue):\($0.id)" })
        let fresh = metas.filter { seen.insert("\($0.type.rawValue):\($0.id)").inserted }
        let merged = previous + fresh
        duplicatePages = fresh.isEmpty ? duplicatePages + 1 : 0
        items = merged
        isLoading = false

        let paginates = catalog.supportsPagination && duplicatePages < 3
        nextSkip = (paginates && !metas.isEmpty) ? requestedSkip + metas.count : nil
        canLoadMore = nextSkip != nil
        emptyReason = merged.isEmpty ? .noResults : nil
        errorMessage = nil
    }

    // MARK: Helpers

    func retryPage() { loadFeed(reset: items.isEmpty) }

    private func applyEmpty(_ reason: DiscoverEmptyReason, message: String?) {
        loadTask?.cancel()
        typeOptions = []
        selectedType = nil
        catalogOptions = []
        selectedCatalogKey = nil
        selectedGenre = nil
        items = []
        nextSkip = nil
        duplicatePages = 0
        isLoading = false
        canLoadMore = false
        emptyReason = reason
        errorMessage = message
    }

    static func buildSources(_ active: [InstalledAddon]) -> [DiscoverCatalogOption] {
        active.flatMap { addon -> [DiscoverCatalogOption] in
            guard let manifest = addon.manifest else { return [] }
            return manifest.catalogs.filter(\.canDiscover).map { catalog in
                DiscoverCatalogOption(
                    key: "\(manifest.id):\(catalog.type):\(catalog.id)",
                    addonName: addon.name,
                    manifestURL: addon.manifestURL,
                    type: catalog.type,
                    catalogID: catalog.id,
                    catalogName: catalog.name ?? catalog.id,
                    genreOptions: (catalog.genreExtra?.options ?? []).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty },
                    genreRequired: catalog.genreExtra?.isRequired ?? false,
                    supportsPagination: catalog.canPaginate
                )
            }
        }
    }

    static func resolveSource(
        _ sources: [DiscoverCatalogOption],
        preferred: String?,
        current: String?
    ) -> DiscoverCatalogOption? {
        sources.first { $0.key == preferred }
            ?? sources.first { $0.key == current }
            ?? sources.first
    }

    private static let preferredKeyStoragePrefix = "fastio.discover.catalogKey."

    private static func storageKey() -> String {
        let profile = Settings.shared.activeProfileID?.uuidString ?? "default"
        return preferredKeyStoragePrefix + profile
    }

    static func loadPreferredCatalogKey() -> String? {
        UserDefaults.standard.string(forKey: storageKey())
    }

    static func savePreferredCatalogKey(_ key: String) {
        UserDefaults.standard.set(key, forKey: storageKey())
    }
}

private extension Array where Element == String {
    func deduplicated() -> [String] {
        var seen = Set<String>()
        return filter { seen.insert($0).inserted }
    }
}
