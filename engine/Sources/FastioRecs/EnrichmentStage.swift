import Foundation

struct DiscoverRequest {
    let kind: TitleID.Kind
    let filters: [String: String]

    static func current(language: String, now: Date) -> [Self] {
        let start = now.addingTimeInterval(-60 * 86_400).formatted(.iso8601.year().month().day().dateSeparator(.dash))
        let end = now.addingTimeInterval(60 * 86_400).formatted(.iso8601.year().month().day().dateSeparator(.dash))
        return [TitleID.Kind.movie, .tv].flatMap { kind in
            let date = kind == .movie ? "primary_release_date" : "first_air_date"
            let common = ["with_original_language": language, "include_adult": "false",
                date + ".gte": start, date + ".lte": end, "sort_by": "vote_count.desc"]
            let providers = common.merging(["watch_region": "IN", "with_watch_monetization_types": "flatrate|free|ads|rent|buy"]) {
                current, _ in current
            }
            return [Self(kind: kind, filters: common), Self(kind: kind, filters: providers)]
        }
    }
}

enum CompactEmbedding {
    static let version = 1
    static let dimensions = 96
    private static let stop: Set<String> = [
        "about", "after", "against", "also", "among", "another", "before", "being", "between", "could", "does",
        "during", "every", "film", "first", "from", "have", "into", "more", "once", "only", "other", "over",
        "some", "story", "such", "than", "that", "their", "them", "then", "there", "these", "they", "this",
        "those", "through", "upon", "very", "what", "when", "where", "which", "while", "with", "would", "years"
    ]

    static func vector(_ title: Title) -> [Float] {
        var output = Array(repeating: Float(0), count: dimensions)
        func add(_ text: String, weight: Float) {
            for term in text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) where term.count >= 4 {
                guard !stop.contains(String(term)) else { continue }
                let hash = term.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
                let index = Int((hash >> 1) % UInt64(dimensions))
                output[index] += hash & 1 == 0 ? weight : -weight
            }
        }
        add(String(title.overview.prefix(700)), weight: 1)
        for keyword in title.keywords.prefix(32) { add(keyword, weight: 1.8) }
        let norm = sqrt(output.reduce(0) { $0 + $1 * $1 })
        return norm > 0 ? output.map { $0 / norm } : []
    }
}

extension DataPipeline {
    public func enrichEmbeddings(limit: Int = 150) async throws -> Int {
        var cursor = ""
        var visited = 0
        var completed = 0
        while visited < limit {
            try Task.checkCancellation()
            let pending = try await store.titlesWithoutEmbeddings(after: cursor, limit: min(12, limit - visited))
            guard let last = pending.last else { break }
            cursor = last.id.description
            visited += pending.count
            let batch = autoreleasepool {
                pending.map { original in
                    var title = original
                    title.embedding = CompactEmbedding.vector(title)
                    title.embeddingVersion = CompactEmbedding.version
                    return title
                }
            }
            try await store.save(titles: batch)
            completed += batch.count { !$0.embedding.isEmpty }
        }
        return completed
    }

    public func enrich(profile: String, letterboxdUser: String? = nil, now: Date = .now,
                       includeCommunity: Bool = true) async throws -> EnrichmentSummary {
        let history = try await store.enrichmentSnapshot(profile: profile, titleLimit: 0)
        let tmdb = TMDB(http: http)
        var summary = EnrichmentSummary()
        var attempted = Set<TitleID>()
        var collections = Set<Int>()
        let preexistingTaste = Taste(history, now: now, tuning: Tuning())
        let anchorIDs = preexistingTaste.items.values.sorted {
            (abs($0.score) + $0.comfort, $0.title.id) > (abs($1.score) + $1.comfort, $1.title.id)
        }.filter { $0.started || $0.finished || abs($0.score) > 0.1 }.prefix(100).map { $0.title.id }

        func write(_ titles: [Title], _ communities: [Community] = [], _ trends: [Trend] = []) async throws {
            for start in stride(from: 0, to: titles.count, by: 16) {
                let batch = autoreleasepool { Array(titles[start..<min(start + 16, titles.count)]) }
                try await store.save(titles: batch)
            }
            for start in stride(from: 0, to: communities.count, by: 16) {
                try await store.save(titles: [], communities: Array(communities[start..<min(start + 16, communities.count)]))
            }
            for start in stride(from: 0, to: trends.count, by: 32) {
                try await store.save(titles: [], trends: Array(trends[start..<min(start + 32, trends.count)]))
            }
            summary.communities += communities.count
            summary.trends += trends.count
        }

        func details(_ id: TitleID) async throws {
            guard attempted.insert(id).inserted else { return }
            guard let (title, neighbors, edges) = try await tmdb.details(id) else { return }
            try await write([title] + neighbors, edges)
            if let franchise = title.franchise { collections.insert(franchise) }
        }

        var anchorErrors = 0
        for id in anchorIDs {
            do { try await details(id) }
            catch {
                anchorErrors += 1
                if case RecsError.budget = error { break }
            }
        }
        if anchorErrors > 0 { summary.issues.append("TMDB anchor details unavailable: \(anchorErrors)") }

        let enriched = try await store.enrichmentSnapshot(profile: profile, titleLimit: 0)
        let taste = Taste(enriched, now: now, tuning: Tuning())
        let languages = taste.languages.sorted { ($0.value, $0.key) > ($1.value, $1.key) }.prefix(6).map(\.key)
        let supported = languages.isEmpty ? ["en"] : languages
        func fetch(_ path: String, _ filters: [String: String], kind: TitleID.Kind? = nil) async throws -> [Title] {
            let data = try await http.data(.tmdb, url: providerURL("api.themoviedb.org", "/3" + path, filters))
            return try autoreleasepool {
                let response = try json(data)
                return (response["results"] as? [JSON] ?? []).compactMap { row in
                    let media = kind ?? (row["media_type"] as? String).flatMap(TitleID.Kind.init(rawValue:))
                    return media.flatMap { TMDB.title(row, kind: $0) }
                }
            }
        }
        var releaseIDs = Set<TitleID>()
        var releaseErrors = 0
        for language in supported {
            for request in DiscoverRequest.current(language: language, now: now) {
                do {
                    let found = try await fetch("/discover/\(request.kind.rawValue)", request.filters, kind: request.kind)
                        .filter { $0.language == language }
                    releaseIDs.formUnion(found.map(\.id))
                    try await write(found)
                } catch { releaseErrors += 1 }
            }
        }
        summary.releaseCandidates = releaseIDs.count
        if releaseErrors > 0 { summary.issues.append("TMDB release feeds unavailable: \(releaseErrors)") }
        let day = now.formatted(.iso8601.year().month().day().dateSeparator(.dash))
        for period in ["day", "week"] {
            do {
                let items = try await fetch("/trending/all/\(period)", ["language": "en-US", "observation": day])
                    .filter { supported.contains($0.language) }
                try await write(items, [], items.enumerated().map { index, title in
                    Trend(title: title.id, source: "tmdb-\(period)", date: now, strength: 1 / sqrt(1 + Double(index) / 4))
                })
            } catch { summary.issues.append("TMDB \(period) trend: \(error)") }
        }

        var used = Set<String>()
        let favorites = taste.people.sorted {
            let a = $0.value * taste.roleWeights[$0.key.role, default: 1]
            let b = $1.value * taste.roleWeights[$1.key.role, default: 1]
            return a == b ? $0.key.affinityKey < $1.key.affinityKey : a > b
        }.filter { $0.value > 0.09 && used.insert($0.key.affinityKey).inserted }
        let composers = favorites.filter { $0.key.role == .composer }.prefix(6).map(\.key)
        let other = favorites.filter { $0.key.role != .composer }.prefix(10).map(\.key)
        let recentCraft = taste.items.values.filter { item in
            !item.eventOnly && item.finished && !item.rejected &&
                taste.grouped[item.title.id]?.contains {
                    $0.signal == .like && $0.value > 0 && (0...120).contains(days(now, since: $0.date))
                } == true
        }.sorted { ($0.last, $0.title.id) > ($1.last, $1.title.id) }
            .flatMap { $0.title.credits.filter { $0.role == .composer } }
        var uniqueRoles = Set<String>()
        let preferred = (Array(recentCraft.prefix(6)) + composers + other).filter {
            uniqueRoles.insert($0.affinityKey).inserted
        }
        var craftIDs = Set<TitleID>()
        for credit in preferred {
            do {
                let works: [Title]
                if credit.role == .banner {
                    works = try await fetch("/discover/movie", ["with_companies": String(credit.id),
                        "sort_by": "primary_release_date.desc", "include_adult": "false"], kind: .movie)
                } else {
                    works = try await tmdb.filmography(credit)
                }
                let best = works.filter {
                    $0.release.map { days($0, since: now) <= 365 } == true && !anchorIDs.contains($0.id)
                }.sorted {
                    func priority(_ title: Title) -> Double {
                        let age = title.release.map { abs(days($0, since: now)) } ?? 10_000
                        return (supported.contains(title.language) ? 1.2 : 0) + exp(-age / 365) + title.quality / 5
                    }
                    return (priority($0), $0.id) > (priority($1), $1.id)
                }.prefix(18)
                craftIDs.formUnion(best.map(\.id))
                try await write(Array(best))
            } catch {
                summary.issues.append("TMDB role filmography: \(error)")
                if case RecsError.budget = error { break }
            }
        }
        summary.craftCandidates = craftIDs.count

        if includeCommunity {
            let local = try await store.enrichmentSnapshot(profile: profile, titleLimit: 380)
            let anime = AniList(http: http, tmdb: tmdb)
            do {
                let input = anchorIDs.compactMap { local.titles[$0] }.filter(\.anime)
                let result = try await anime.collect(anchors: Array(input.prefix(8)), known: Array(local.titles.values), at: now)
                try await write(result.titles, result.communities, result.trends)
            } catch { summary.issues.append("AniList: \(error)") }
            do { try await write([], [], try await anime.karma(titles: local.titles.values.filter(\.anime), at: now)) }
            catch { summary.issues.append("Anime community: \(error)") }

            if let user = letterboxdUser {
                do {
                    let month = now.formatted(.iso8601.year().month())
                    let existing = try await store.twins(profile: profile, month: month)
                    let result = try await Letterboxd(http: http, tmdb: tmdb).community(user: user, profile: profile,
                        catalog: local.titles, preferences: history.events, languages: supported, at: now, previousTwins: existing)
                    if existing == nil, let twins = result.twins { try await store.save(twins: twins, profile: profile, month: month) }
                    try await write(result.titles, result.communities, result.trends)
                    summary.issues += result.issues
                } catch { summary.issues.append("Letterboxd community: \(error)") }
            }
        }

        let local = try await store.enrichmentSnapshot(profile: profile, titleLimit: 0)
        let fit = FeatureIndex(local, now: now, tuning: Tuning())
        let candidates = try await store.detailCandidates(languages: supported, perLanguage: 55)
        let ranked = autoreleasepool { candidates.compactMap { title -> (TitleID, Double)? in
            guard !attempted.contains(title.id) else { return nil }
            let f = fit.features(title)
            let score = f.personal + 0.8 * f.person + 0.6 * f.community + 0.6 * f.values[4] +
                0.38 * f.registerFit + 0.22 * f.moment + (craftIDs.contains(title.id) ? 0.18 : 0) +
                (releaseIDs.contains(title.id) ? 0.22 : 0)
            return (title.id, score)
        }.sorted { ($0.1, $0.0) > ($1.1, $1.0) } }
        var detailErrors = 0
        for (id, _) in ranked.prefix(100) {
            do { try await details(id) }
            catch {
                detailErrors += 1
                if case RecsError.budget = error { break }
            }
        }
        if detailErrors > 0 { summary.issues.append("TMDB candidate details unavailable: \(detailErrors)") }

        let mapped = try await store.pendingCollections(limit: 75)
        collections.formUnion(mapped)
        for id in collections.sorted() {
            do { try await write(try await tmdb.collection(id)) }
            catch {
                summary.issues.append("TMDB collection mapping: \(error)")
                if case RecsError.budget = error { break }
            }
        }
        let counts = try await store.catalogCounts()
        summary.titles = counts.titles
        summary.detailed = counts.detailed
        return summary
    }
}
