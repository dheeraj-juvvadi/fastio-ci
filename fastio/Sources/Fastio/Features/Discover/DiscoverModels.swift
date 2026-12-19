import Foundation

// MARK: - Discover models
//
// Ports of `features/search/SearchModels.kt` (`DiscoverCatalogOption`,
// `DiscoverUiState`, `DiscoverEmptyStateReason`) and the `AddonCatalog`
// capability helpers (`supportsSearch`, `supportsDiscover`, `supportsPagination`,
// `genreExtra`, `resolveGenreSelection`) from `SearchRepository.kt`.

struct DiscoverCatalogOption: Identifiable, Hashable, Sendable {
    var key: String
    var addonName: String
    var manifestURL: String
    var type: String
    var catalogID: String
    var catalogName: String
    var genreOptions: [String] = []
    var genreRequired: Bool = false
    var supportsPagination: Bool = false

    var id: String { key }
}

enum DiscoverEmptyReason: Hashable {
    case noActiveAddons
    case noDiscoverCatalogs
    case noResults
    case requestFailed
}

enum SearchEmptyReason: Hashable {
    case noActiveAddons
    case noSearchCatalogs
    case noResults
    case requestFailed
}

/// One addon-scoped search result group (port of one `HomeCatalogSection`
/// produced by `SearchRepository.buildSearchRequests`).
struct DiscoverSearchSection: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let addonName: String
    let type: String
    let catalogID: String
    let manifestURL: String
    let items: [MediaItem]
}

/// Payload for the "See all" grid page.
struct DiscoverGridTarget: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let items: [MediaItem]
    var searchSectionID: String? = nil
    var searchSessionID: UUID? = nil
}

// MARK: - Media type labels (port of `displayTypeLabel`)

func discoverTypeLabel(_ raw: String) -> String {
    switch raw.lowercased() {
    case "movie": return "Movies"
    case "series": return "Series"
    case "anime": return "Anime"
    case "channel": return "Channels"
    case "tv": return "TV"
    default: return raw.prefix(1).uppercased() + raw.dropFirst()
    }
}

// MARK: - AddonCatalog capability helpers

extension AddonCatalog {
    private var extras: [CatalogExtra] { extra ?? [] }

    /// `supportsSearch()` — the catalog advertises `search` and requires no
    /// other extra, so a bare query is a legal request.
    var canSearch: Bool {
        extras.contains { $0.name == "search" }
            && extras.allSatisfy { !($0.isRequired ?? false) || $0.name == "search" }
    }

    /// `supportsDiscover()` — usable as a browsable feed (no required search,
    /// no unsatisfiable required extras).
    var canDiscover: Bool {
        if extras.contains(where: { $0.name == "search" && ($0.isRequired ?? false) }) {
            return false
        }
        return !extras.contains { property in
            switch property.name {
            case "genre": return (property.isRequired ?? false) && (property.options?.allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? true)
            case "skip", "search": return false
            default: return property.isRequired ?? false
            }
        }
    }

    /// `supportsPagination()` — the `skip` extra is advertised.
    var canPaginate: Bool {
        extras.contains { $0.name.lowercased() == "skip" }
    }

    var genreExtra: CatalogExtra? {
        extras.first { $0.name == "genre" }
    }
}

extension DiscoverCatalogOption {
    /// `resolveGenreSelection` — keep a valid request, fall back to the first
    /// option when genre is required, otherwise "all".
    func resolveGenre(_ requested: String?) -> String? {
        guard !genreOptions.isEmpty else { return nil }
        if let requested, genreOptions.contains(requested) { return requested }
        if genreRequired { return genreOptions.first }
        return nil
    }
}
