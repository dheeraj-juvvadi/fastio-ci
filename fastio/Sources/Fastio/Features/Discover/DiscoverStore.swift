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
    private var seenIDs = Set<BrowseTitleKey>()
    private var hideUnreleased = false

    var selectedCatalog: DiscoverCatalogOption? {
        catalogOptions.first { $0.key == selectedCatalogKey }
    }

    var genreOptions: [String] { selectedCatalog?.genreOptions ?? [] }

    // MARK: Refresh

    func refresh(addons: [InstalledAddon], force: Bool = false, initialType: String? = nil,
                 hideUnreleased: Bool = false) {
        let changedFilter = self.hideUnreleased != hideUnreleased
        self.hideUnreleased = hideUnreleased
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
        // Returning to a retained feed must not throw away its pages, search
        // position or a user-selected genre. A changed transport is a new feed.
        if !force, !changedFilter, built == sources, selectedCatalog != nil { return }
        let current = selectedCatalog
        sources = built
        guard let selected = Self.initialSource(built, initialType: initialType,
                                                preferred: Self.loadPreferredCatalogKey(), current: current) else {
            applyEmpty(.noDiscoverCatalogs, message: nil)
            return
        }

        let types = built.map(\.type).deduplicated()
        let options = built.filter { $0.type == selected.type }
        let genre = selected.resolveGenre(current?.key == selected.key ? selectedGenre : nil)
        if typeOptions != types { typeOptions = types }
        if selectedType != selected.type { selectedType = selected.type }
        if catalogOptions != options { catalogOptions = options }
        if selectedCatalogKey != selected.key { selectedCatalogKey = selected.key }
        if selectedGenre != genre { selectedGenre = genre }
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
        Self.savePreferredCatalogKey(first.key)
        loadFeed(reset: true)
    }

    func selectCatalog(_ key: String) {
        guard selectedCatalogKey != key,
              let catalog = catalogOptions.first(where: { $0.key == key }) else { return }
        selectedCatalogKey = catalog.key
        selectedGenre = catalog.resolveGenre(nil)
        Self.savePreferredCatalogKey(catalog.key)
        loadFeed(reset: true)
    }

    func selectGenre(_ genre: String?) {
        guard let catalog = selectedCatalog else { return }
        let normalized = catalog.resolveGenre(genre)
        guard selectedGenre != normalized else { return }
        selectedGenre = normalized
        loadFeed(reset: true)
    }

    func loadMore() {
        guard !isLoading, canLoadMore else { return }
        loadFeed(reset: false)
    }

    func suspendPage() {
        guard isLoading else { return }
        loadTask?.cancel()
        loadTask = nil
    }

    func resumeInterruptedPage() {
        guard isLoading, loadTask == nil else { return }
        loadFeed(reset: nextSkip == nil)
    }

    // MARK: Feed

    private func loadFeed(reset: Bool) {
        loadTask?.cancel()
        guard let catalog = selectedCatalog else { return }
        let requestedSkip = reset ? 0 : (nextSkip ?? 0)

        if !isLoading { isLoading = true }
        if canLoadMore { canLoadMore = false }
        if emptyReason != nil { emptyReason = nil }
        if errorMessage != nil { errorMessage = nil }
        if reset {
            if !items.isEmpty { items = [] }
            seenIDs.removeAll(keepingCapacity: true)
            nextSkip = nil
            duplicatePages = 0
        }

        let genre = selectedGenre
        loadTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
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
        let policy = HomePreferences(hideUnreleased: hideUnreleased)
        let now = Date()
        let fresh = metas.filter { policy.permits($0, now: now) && seenIDs.insert(BrowseTitleKey($0)).inserted }
        duplicatePages = fresh.isEmpty ? duplicatePages + 1 : 0
        if reset { items = fresh }
        else if !fresh.isEmpty { items.append(contentsOf: fresh) }
        isLoading = false

        let paginates = catalog.supportsPagination && duplicatePages < 3
        nextSkip = (paginates && !metas.isEmpty) ? requestedSkip + metas.count : nil
        if canLoadMore != (nextSkip != nil) { canLoadMore = nextSkip != nil }
        if items.isEmpty { emptyReason = .noResults }
    }

    // MARK: Helpers

    func retryPage() { loadFeed(reset: items.isEmpty) }

    private func applyEmpty(_ reason: DiscoverEmptyReason, message: String?) {
        loadTask?.cancel()
        loadTask = nil
        seenIDs.removeAll()
        guard emptyReason != reason || errorMessage != message || isLoading || !typeOptions.isEmpty ||
              !items.isEmpty || selectedType != nil || canLoadMore else { return }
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

    /// Pick the route's type before starting a request. Previously opening
    /// Series could launch the Movies feed first, then cancel and replace it.
    static func initialSource(_ sources: [DiscoverCatalogOption], initialType: String?,
                              preferred: @autoclosure () -> String?, current: DiscoverCatalogOption?) -> DiscoverCatalogOption? {
        if let current, let match = sources.first(where: { $0.key == current.key }) { return match }
        let candidates: [DiscoverCatalogOption]
        if let current, sources.contains(where: { $0.type == current.type }) {
            candidates = sources.filter { $0.type == current.type }
        } else if let initialType {
            candidates = sources.filter { $0.type == initialType }
        } else {
            candidates = sources
        }
        guard candidates.count > 1 else { return candidates.first }
        return resolveSource(candidates, preferred: preferred(), current: nil)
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
