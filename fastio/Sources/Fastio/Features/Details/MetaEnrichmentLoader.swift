import Foundation
import Combine

// MARK: - Details enrichment loader
//
// TMDB supplies cast, crew, trailers, production, collection and related
// titles; Trakt supplies comments when the user has connected tracking. Every
// section fails independently: a missing key or a provider outage only hides
// or annotates that section, never the whole details page.

@MainActor
final class MetaEnrichmentLoader: ObservableObject {
    @Published private(set) var enrichment = MetaEnrichment()
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var comments: [MetaReview] = []
    @Published private(set) var isLoadingComments = false
    @Published private(set) var commentsMessage: String?

    struct Request: Hashable {
        let itemID: String
        let type: MediaType
        let configuration: TmdbConfiguration
    }
    private var loadedKey: Request?
    private var revision = UUID()
    private var loadedCommentsKey: String?
    private var commentsRevision = UUID()
    @Published private(set) var commentsRetry = 0
    private(set) var director: String?
    @Published private(set) var rankedTrailers = [MetaTrailer]()
    private(set) var related = [MediaItem]()
    var firstTrailer: MetaTrailer? { rankedTrailers.first }

    func requestCommentsRetry() {
        loadedCommentsKey = nil
        commentsRetry &+= 1
    }

    func cancelPending() {
        if isLoading {
            revision = UUID()
            loadedKey = nil
            isLoading = false
        }
        if isLoadingComments {
            commentsRevision = UUID()
            loadedCommentsKey = nil
            isLoadingComments = false
        }
    }

    private var embeddedTrailer: MetaTrailer?

    func includeEmbeddedTrailer(from item: MediaItem) {
        guard let key = HomeBannerTrailer.embeddedKey(in: item) else { return }
        let trailer = MetaTrailer(id: key, key: key, name: item.name, site: "YouTube", type: "Trailer", isOfficial: false)
        embeddedTrailer = trailer
        if rankedTrailers.isEmpty { rankedTrailers = [trailer] }
    }

    private func prepareSections(_ result: MetaEnrichment, item: MediaItem) {
        director = result.crew.first { $0.job == "Director" }?.name
        var trailers = MetaTrailer.ranked(result.trailers).filter { $0.youtubeURL != nil }
        if trailers.isEmpty, let embeddedTrailer { trailers = [embeddedTrailer] }
        if rankedTrailers != trailers { rankedTrailers = trailers }
        var seen = Set<String>()
        related = (result.recommendations + result.similar).filter {
            $0.id != item.id && seen.insert($0.type.rawValue + "/" + $0.id).inserted
        }
    }

    private var configuration: TmdbConfiguration {
        TmdbConfiguration(settings: EnrichmentStore.shared.settings)
    }

    var isTMDBConfigured: Bool { configuration.isConfigured }

    func load(item: MediaItem, force: Bool = false) async {
        let key = Request(itemID: item.id, type: item.type, configuration: configuration)
        guard force || loadedKey != key else { return }
        let changingTitle = loadedKey?.itemID != item.id || loadedKey?.type != item.type
        loadedKey = key
        let token = UUID()
        revision = token
        if changingTitle || !key.configuration.isConfigured {
            if enrichment.hasAnyContent || enrichment.localizedTitle != nil || enrichment.backdrop != nil {
                enrichment = MetaEnrichment()
            }
            prepareSections(enrichment, item: item)
        }
        if errorMessage != nil { errorMessage = nil }
        guard key.configuration.isConfigured else {
            if isLoading { isLoading = false }
            return
        }
        if !isLoading { isLoading = true }
        defer {
            if revision == token {
                isLoading = false
                if Task.isCancelled { loadedKey = nil }
            }
        }
        do {
            let client = TmdbClient(settings: EnrichmentStore.shared.settings)
            let result = try await client.enrichment(
                imdbID: item.imdbID,
                tmdbID: item.tmdbID,
                mediaType: item.type,
                forceRefresh: force
            )
            guard revision == token, !Task.isCancelled else { return }
            prepareSections(result, item: item)
            enrichment = result
        } catch let error as TmdbError {
            guard revision == token, !Task.isCancelled else { return }
            errorMessage = error.errorDescription
        } catch {
            guard revision == token, !Task.isCancelled else { return }
            errorMessage = "Couldn't load extra details."
        }
    }

    func loadComments(item: MediaItem, force: Bool = false) async {
        let key = "\(item.type.rawValue)/\(item.id)"
        guard force || loadedCommentsKey != key else { return }
        loadedCommentsKey = key
        let token = UUID()
        commentsRevision = token
        if !comments.isEmpty { comments = [] }
        if commentsMessage != nil { commentsMessage = nil }
        defer {
            if commentsRevision == token {
                if isLoadingComments { isLoadingComments = false }
                if Task.isCancelled { loadedCommentsKey = nil }
            }
        }
        guard TraktClient.shared.isAuthenticated else {
            commentsMessage = "Connect Trakt in Settings → Tracking to see reviews."
            return
        }
        guard let mediaID = item.imdbID ?? (item.id.hasPrefix("trakt:") ? String(item.id.dropFirst(6)) : nil) else {
            commentsMessage = "Reviews need an IMDB or Trakt id for this title."
            return
        }
        if !isLoadingComments { isLoadingComments = true }
        do {
            let rows = try await TraktClient.shared.comments(
                mediaID: mediaID,
                isMovie: item.type == .movie
            )
            guard !Task.isCancelled, commentsRevision == token else { return }
            let parsed = rows.compactMap(Self.parseComment)
            if comments != parsed { comments = parsed }
            if comments.isEmpty {
                commentsMessage = "No reviews yet."
            }
        } catch {
            guard !Task.isCancelled, commentsRevision == token else { return }
            commentsMessage = "Couldn't load reviews."
        }
    }

    func retry(item: MediaItem) async {
        loadedKey = nil
        loadedCommentsKey = nil
        await load(item: item, force: true)
        await loadComments(item: item, force: true)
    }

    static func parseComment(_ row: [String: Any]) -> MetaReview? {
        guard let body = row["comment"] as? String, !body.isEmpty else { return nil }
        let user = row["user"] as? [String: Any]
        let username = (user?["name"] as? String)
            ?? (user?["username"] as? String)
            ?? "Trakt user"
        let images = user?["images"] as? [String: Any]
        let avatar = images?["avatar"] as? [String: Any]
        let rating = (row["rating"] as? Double)
            ?? (row["rating"] as? Int).map(Double.init)
        let likes = (row["likes"] as? Int) ?? 0
        let identifier = (row["id"] as? Int).map(String.init)
            ?? (row["id"] as? String)
            ?? body.prefix(40).description
        return MetaReview(
            id: identifier,
            author: username,
            avatarURL: avatar?["full"] as? String,
            rating: rating,
            body: body,
            spoiler: (row["spoiler"] as? Bool) ?? false,
            likes: likes,
            date: displayDate(row["created_at"] as? String)
        )
    }

    private static func displayDate(_ raw: String?) -> String {
        guard let raw else { return "" }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = formatter.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
        guard let date else { return String(raw.prefix(10)) }
        return DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .none)
    }
}
