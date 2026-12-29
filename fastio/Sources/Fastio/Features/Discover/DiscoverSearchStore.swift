import Foundation
import Combine

@MainActor
final class DiscoverSearchStore: ObservableObject {
    @Published private(set) var sections: [DiscoverSearchSection] = []
    /// Publish in provider order in the desktop layout. Maintain this
    /// projection once per response instead of sorting in each SwiftUI body.
    private(set) var desktopSections: [DiscoverSearchSection] = []
    private var requestOrder: [String: Int] = [:]
    private var hideUnreleased = false
    @Published private(set) var isLoading = false
    @Published private(set) var emptyReason: SearchEmptyReason?
    @Published private(set) var errorMessage: String?
    @Published private(set) var failures: [SearchGroupFailure] = []
    @Published private(set) var loadingGroups: Set<String> = []
    @Published private(set) var nextOffsets: [String: Int] = [:]
    /// The answer so far: known titles the moment a key is pressed, then what
    /// the addons add. Rows are only ever appended, so nothing moves under the
    /// pointer, except that a closer title may become the top hit.
    @Published private(set) var best: [MediaItem] = []
    /// A query is typed but its requests have not started yet.
    @Published private(set) var isPending = false
    static let bestLimit = 18
    /// Long enough to skip the middle of a word, short enough not to be felt.
    static let typingPause: Duration = .milliseconds(160)
    @Published var selectedType: String?
    @Published var selectedAddon: UUID?
    @Published var combined = false {
        didSet { UserDefaults.standard.set(combined, forKey: preferenceKey) }
    }
    typealias FetchPage = @Sendable (SearchCatalogRequest, String, Int) async -> SearchPageResult
    private let fetchPage: FetchPage
    private var duplicatePages: [String: Int] = [:]
    var sessionID: UUID { generation }
    private var requests: [SearchCatalogRequest] = []
    private var query = ""
    private var generation = UUID()
    private var searchTask: Task<Void, Never>?
    private var pageTasks: [String: Task<Void, Never>] = [:]
    private var unfinished = Set<String>()
    private var preferenceKey: String {
        "fastio.search.combined.\(Settings.shared.activeProfileID?.uuidString ?? "guest")"
    }

    private let index: TitleIndex
    var own: @MainActor () -> [MediaItem] = DiscoverSearchStore.ownTitles

    init(index: TitleIndex = .shared,
         fetchPage: @escaping FetchPage = { request, query, skip in
        await request.fetch(query: query, skip: skip)
    }) {
        self.index = index
        self.fetchPage = fetchPage
        combined = UserDefaults.standard.bool(forKey: preferenceKey)
    }

    func gridTarget(for section: DiscoverSearchSection) -> DiscoverGridTarget {
        DiscoverGridTarget(id: "grid:\(section.id)", title: section.title,
                           subtitle: section.addonName, items: [],
                           searchSectionID: section.id, searchSessionID: generation)
    }

    var addonFilters: [SearchAddonFilter] {
        var seen = Set<UUID>()
        return requests.compactMap {
            seen.insert($0.addon.id).inserted ? SearchAddonFilter(id: $0.addon.id, name: $0.addon.name) : nil
        }
    }

    var visibleSections: [DiscoverSearchSection] {
        guard selectedType != nil || selectedAddon != nil else { return sections }
        let allowed = selectedAddon.map { addon in
            Set(requests.lazy.filter { $0.addon.id == addon }.map(\.id))
        }
        return sections.filter { section in
            (selectedType == nil || section.type == selectedType) &&
            (allowed?.contains(section.id) ?? true)
        }
    }

    /// This profile's library and history, which need no addon to be found.
    static func ownTitles() -> [MediaItem] {
        LibraryStore.shared.savedItems.map(\.mediaItem) + WatchHistory.shared.continueWatching.map(\.mediaItem)
    }

    /// An addon filter means "what that addon returned", which is only known
    /// from its own rows.
    var visibleBest: [MediaItem] {
        guard selectedAddon == nil else { return [] }
        return selectedType.map { type in best.filter { $0.type.rawValue == type } } ?? best
    }

    /// What is on screen, in order, once each: the keyboard walks this.
    var displayItems: [MediaItem] {
        Self.orderedItems(best: visibleBest, sections: visibleSections, combinedQuery: combined ? query : nil)
    }

    var combinedItems: [MediaItem] {
        Self.orderedItems(best: [], sections: visibleSections, combinedQuery: query)
    }

    /// Stable three-way partition. Dedupe before ranking, keeping the first
    /// provider's metadata and the existing keyboard order within each rank.
    nonisolated static func orderedItems(best: [MediaItem], sections: [DiscoverSearchSection],
                                         combinedQuery: String?) -> [MediaItem] {
        let query = combinedQuery?.lowercased()
        var seen = Set<BrowseTitleKey>()
        var result = best.filter { seen.insert(BrowseTitleKey($0)).inserted }
        var prefixes: [MediaItem] = []
        var remaining: [MediaItem] = []
        for section in sections {
            for item in section.items where seen.insert(BrowseTitleKey(item)).inserted {
                guard let query else { result.append(item); continue }
                let name = item.name.lowercased()
                if name == query { result.append(item) }
                else if name.hasPrefix(query) { prefixes.append(item) }
                else { remaining.append(item) }
            }
        }
        result.append(contentsOf: prefixes)
        result.append(contentsOf: remaining)
        return result
    }

    func clear() {
        generation = UUID()
        pauseRequests()
        unfinished.removeAll()
        requests = []; query = ""; duplicatePages = [:]
        requestOrder.removeAll(keepingCapacity: true)
        desktopSections.removeAll(keepingCapacity: true)
        if !sections.isEmpty { sections = [] }
        if !failures.isEmpty { failures = [] }
        if !nextOffsets.isEmpty { nextOffsets = [:] }
        if !loadingGroups.isEmpty { loadingGroups = [] }
        if isLoading { isLoading = false }
        if emptyReason != nil { emptyReason = nil }
        if errorMessage != nil { errorMessage = nil }
        if !best.isEmpty { best = [] }
        if isPending { isPending = false }
    }

    /// Called on every keystroke. Answers from what is known, at once.
    func preview(query text: String, addons: [InstalledAddon], hideUnreleased: Bool = false) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        clear()
        guard !value.isEmpty else { return }
        self.hideUnreleased = hideUnreleased
        query = value
        best = known(value, addons: addons)
        isPending = true
    }

    private func known(_ value: String, addons: [InstalledAddon]) -> [MediaItem] {
        let sources = Set(addons.filter { $0.enabled && $0.manifest != nil }.compactMap {
            AddonClient(urlString: $0.manifestURL).map { TitleIndex.source($0.manifestURL.absoluteString) }
        })
        return allowed(index.matches(value, sources: sources, own: own(), limit: Self.bestLimit))
    }

    private func allowed(_ items: [MediaItem]) -> [MediaItem] {
        guard hideUnreleased else { return items }
        let policy = HomePreferences(hideUnreleased: true)
        let now = Date()
        return items.filter { policy.permits($0, now: now) }
    }

    private func extendBest(_ items: [MediaItem]) {
        let wanted = TitleMatcher.Query(query)
        func score(_ item: MediaItem) -> Int {
            let key = TitleMatcher.fold(item.name)
            return TitleMatcher.score(wanted, key: key, start: TitleMatcher.start(of: key)) ?? 9
        }
        var seen = Set(best.map { "\($0.type.rawValue):\($0.id)" })
        let fresh = items.map { ($0, score($0)) }
            .filter { $0.1 < 9 && seen.insert("\($0.0.type.rawValue):\($0.0.id)").inserted }
            .enumerated().sorted { ($0.element.1, $0.offset) < ($1.element.1, $1.offset) }.map(\.element)
        guard !fresh.isEmpty else { return }
        var next = best
        if let first = fresh.first, let top = next.first, first.1 < score(top), first.1 <= 1 {
            next.insert(first.0, at: 0)
            next.append(contentsOf: fresh.dropFirst().map(\.0))
        } else {
            next.append(contentsOf: fresh.map(\.0))
        }
        best = Array(next.prefix(Self.bestLimit))
    }

    func search(query: String, addons: [InstalledAddon], hideUnreleased: Bool = false) {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let kept = isPending && value == self.query && hideUnreleased == self.hideUnreleased ? best : nil
        clear()
        self.hideUnreleased = hideUnreleased
        self.query = value
        guard !self.query.isEmpty else { return }
        best = kept ?? known(value, addons: addons)
        let active = addons.filter { $0.enabled && $0.manifest != nil }
        var seenRequests = Set<String>()
        requests = active.flatMap { addon in
            (addon.manifest?.catalogs ?? []).filter(\.canSearch).map {
                SearchCatalogRequest(addon: addon, catalog: $0)
            }
        }.filter { seenRequests.insert($0.id).inserted }
        requestOrder = Dictionary(uniqueKeysWithValues: requests.enumerated().map { ($0.element.id, $0.offset) })
        if let selectedAddon, !requests.contains(where: { $0.addon.id == selectedAddon }) { self.selectedAddon = nil }
        if let selectedType, !requests.contains(where: { $0.catalog.type == selectedType }) { self.selectedType = nil }
        guard !requests.isEmpty else {
            emptyReason = active.isEmpty ? .noActiveAddons : .noSearchCatalogs
            return
        }
        isLoading = true
        unfinished = Set(requests.map(\.id))
        startFirstPages(requests)
    }

    /// Losing focus suspends unfinished work, not the displayed answer.
    /// Keep the session and all completed providers, including empty results.
    func pauseRequests() {
        searchTask?.cancel()
        searchTask = nil
        pageTasks.values.forEach { $0.cancel() }
        pageTasks.removeAll()
    }

    func resumeRequests() {
        if isLoading, searchTask == nil {
            startFirstPages(requests.filter { unfinished.contains($0.id) })
        }
        for id in loadingGroups where pageTasks[id] == nil {
            if let request = requests.first(where: { $0.id == id }) { startPage(request) }
        }
    }

    private func startFirstPages(_ pending: [SearchCatalogRequest]) {
        let run = generation, value = query, fetch = fetchPage
        searchTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await withTaskGroup(of: (String, SearchPageResult).self) { group in
                var iterator = pending.makeIterator()
                for _ in 0..<8 {
                    if let request = iterator.next() {
                        group.addTask { (request.id, await fetch(request, value, 0)) }
                    }
                }
                for await (id, result) in group {
                    guard !Task.isCancelled, let self, self.generation == run else { group.cancelAll(); break }
                    self.unfinished.remove(id)
                    self.apply(result, id: id, offset: 0)
                    if let request = iterator.next() {
                        group.addTask { (request.id, await fetch(request, value, 0)) }
                    }
                }
            }
            guard let self, !Task.isCancelled, self.generation == run else { return }
            self.searchTask = nil
            self.isLoading = false
            self.updateEmptyState()
        }
    }
}

extension DiscoverSearchStore {
    func loadMore(_ id: String, retry: Bool = false) {
        guard !isLoading, !loadingGroups.contains(id),
              let request = requests.first(where: { $0.id == id }),
              (retry && failures.contains { $0.id == id }) || nextOffsets[id] != nil else { return }
        loadingGroups.insert(id)
        failures.removeAll { $0.id == id }
        startPage(request)
    }

    private func startPage(_ request: SearchCatalogRequest) {
        let id = request.id
        let offset = nextOffsets[id] ?? 0, run = generation, value = query, fetch = fetchPage
        pageTasks[id] = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await fetch(request, value, offset)
            guard let self, !Task.isCancelled, self.generation == run else { return }
            self.apply(result, id: id, offset: offset)
            self.loadingGroups.remove(id)
            self.pageTasks[id] = nil
            self.updateEmptyState()
        }
    }

    private func apply(_ result: SearchPageResult, id: String, offset: Int) {
        guard let request = requests.first(where: { $0.id == id }) else { return }
        failures.removeAll { $0.id == id }
        if let message = result.error {
            failures.append(SearchGroupFailure(id: id, title: "\(request.addon.name) · \(request.title)", message: message))
            return
        }
        let previous = offset == 0 ? [] : (sections.first { $0.id == id }?.items ?? [])
        var seen = Set(previous.map { "\($0.type.rawValue):\($0.id)" })
        let fresh = allowed(result.items).filter { seen.insert("\($0.type.rawValue):\($0.id)").inserted }
        let merged = previous + fresh
        let place = sections.firstIndex { $0.id == id }
        desktopSections.removeAll { $0.id == id }
        // A finished group keeps its place; a new one goes below what is shown.
        if !merged.isEmpty {
            let section = request.section(items: merged)
            let ordinal = requestOrder[id] ?? .max
            let slot = desktopSections.firstIndex { (requestOrder[$0.id] ?? .max) > ordinal }
            desktopSections.insert(section, at: slot ?? desktopSections.endIndex)
            if let place { sections[place] = section }
            else { sections.append(section) }
        } else if let place { sections.remove(at: place) }
        if offset == 0 { extendBest(merged) }
        duplicatePages[id] = fresh.isEmpty ? (duplicatePages[id] ?? 0) + 1 : 0
        nextOffsets[id] = request.catalog.canPaginate && !result.items.isEmpty && duplicatePages[id, default: 0] < 3
            ? offset + result.items.count : nil
    }

    private func updateEmptyState() {
        emptyReason = sections.isEmpty && best.isEmpty ? (failures.count == requests.count ? .requestFailed : .noResults) : nil
        errorMessage = failures.isEmpty ? nil : "Some addons could not return results. Retry them below."
    }
}
