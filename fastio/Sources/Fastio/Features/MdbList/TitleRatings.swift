import Foundation
import SwiftUI

enum RatingProvider: String, Codable, CaseIterable, Sendable {
    case imdb, tmdb, tomatoes, audience, metacritic, trakt, letterboxd, mal

    var name: String {
        switch self {
        case .imdb: "IMDb"
        case .tmdb: "TMDB"
        case .tomatoes: "Rotten Tomatoes"
        case .audience: "Popcornmeter"
        case .metacritic: "Metacritic"
        case .trakt: "Trakt"
        case .letterboxd: "Letterboxd"
        case .mal: "MyAnimeList"
        }
    }

    var maximum: Double {
        switch self {
        case .imdb, .mal: 10
        case .letterboxd: 5
        default: 100
        }
    }

    init?(wire: String) {
        switch wire.lowercased() {
        case "popcorn", "tomatoesaudience": self = .audience
        case "myanimelist": self = .mal
        default: self.init(rawValue: wire.lowercased())
        }
    }
}

struct TitleRating: Equatable {
    let source: RatingProvider
    let value: Double

    var label: String {
        value.formatted(.number.precision(.fractionLength(0...1))) + "/" + String(Int(source.maximum))
    }

    static func decode(_ data: Data) throws -> [Self] {
        struct Row: Decodable { var source: String?; var value: Double?; var score: Double? }
        struct Payload: Decodable { var ratings: [Row]? }
        let rows = try JSONDecoder().decode(Payload.self, from: data).ratings ?? []
        var found = Set<RatingProvider>()
        return rows.compactMap { row in
            guard let name = row.source, let source = RatingProvider(wire: name) else { return nil }
            let number = source == .letterboxd ? row.score.map { $0 / 20 } ?? row.value : row.value
            guard let number, number.isFinite, (0...source.maximum).contains(number), found.insert(source).inserted else { return nil }
            return Self(source: source, value: number)
        }
    }
}

struct TitleRatingsRow: View {
    let imdbID: String
    let type: MediaType
    let profile: UUID?
    let enabled: Set<RatingProvider>
    @State private var ratings: [TitleRating] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let visible = ratings.filter { enabled.contains($0.source) }
            if !visible.isEmpty {
                ViewThatFits(in: .horizontal) {
                    labels(visible)
                    ScrollView(.horizontal) { labels(visible) }.scrollIndicators(.hidden)
                }
                .padding(.top, 9)
            }
        }
        .task(id: [profile?.uuidString ?? "", type.rawValue, imdbID]) {
            ratings = []
            guard !enabled.isEmpty, imdbID.range(of: #"^tt[0-9]+$"#, options: .regularExpression) != nil,
                  [.series, .movie, .tv].contains(type), profile == Settings.shared.activeProfileID else { return }
            let kind = type == .movie ? "movie" : "show"
            let path = "/imdb/\(kind)/\(imdbID)/"
            let legacyKey = EnrichmentStore.shared.settings.mdblistAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let client = MdbListClient.shared
            let auth = TrackingCredentialStore.shared.state(for: .mdblist)
            let credential = auth.token?.accessToken ?? auth.apiKey ?? legacyKey
            guard !credential.isEmpty else { return }
            let cacheKey = "title-ratings/\(profile?.uuidString ?? "default")/\(DebridResolveKey.account(credential))" + path
            do {
                let data: Data
                if let cached = await ResponseCache.shared.lookup(cacheKey), cached.isFresh(ttl: CacheKind.meta.ttl) {
                    data = cached.data
                } else {
                    data = try await SingleFlight.shared.run(key: cacheKey) {
                        let response: TrackingHTTPResponse
                        if auth.token != nil || auth.hasAPIKey {
                            guard await MainActor.run(body: { Settings.shared.activeProfileID == profile }) else {
                                throw CancellationError()
                            }
                            response = try await client.request(path: path)
                        } else {
                            let url = try TrackingHTTP.url(MdbListClient.apiBase, path: path, query: ["apikey": legacyKey])
                            response = try await TrackingHTTP.request(url, method: "GET", body: nil)
                        }
                        let bytes = try response.checked("MDBList").data
                        _ = try TitleRating.decode(bytes)
                        try Task.checkCancellation()
                        await ResponseCache.shared.store(cacheKey, data: bytes)
                        return bytes
                    }
                }
                try Task.checkCancellation()
                guard profile == Settings.shared.activeProfileID else { return }
                ratings = try TitleRating.decode(data)
            } catch { /* A missing rating must never interrupt the title page. */ }
        }
    }

    private func labels(_ values: [TitleRating]) -> some View {
        HStack(spacing: 14) {
            ForEach(values, id: \.source) { rating in
                HStack(spacing: 4) {
                    Text(rating.source.name).foregroundStyle(Theme.ink2)
                    Text(rating.label).foregroundStyle(Theme.ink).monospacedDigit()
                }
                .font(FFont.caption.weight(.semibold))
                .accessibilityElement(children: .combine)
            }
        }.fixedSize()
    }
}
