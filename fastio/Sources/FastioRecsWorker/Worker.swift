import CryptoKit
import Darwin
import FastioRecs
import FastioRecsBridge
import Foundation
import ImageIO

@main
enum RecsWorker {
    static func main() async {
        let parent = getppid()
        guard parent > 1 else { _exit(EXIT_FAILURE) }
        _ = setpgid(0, 0)
        guard setpriority(PRIO_DARWIN_PROCESS, 0, PRIO_DARWIN_BG) == 0,
              setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_THROTTLE) == 0 else {
            FileHandle.standardError.write(Data("Could not set recommendation worker resource policy.\n".utf8))
            exit(1)
        }
        if CommandLine.arguments.dropFirst() == ["--resource-policy"] {
            print("\(getpriority(PRIO_DARWIN_PROCESS, 0)) \(getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS))")
            return
        }

        let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "fastio.recs.parent", qos: .utility))
        watchdog.schedule(deadline: .now() + 1, repeating: .seconds(1), leeway: .milliseconds(100))
        watchdog.setEventHandler {
            if getppid() != parent { _exit(EXIT_FAILURE) }
        }
        watchdog.activate()
        defer { watchdog.cancel() }

        guard let input = try? FileHandle.standardInput.readToEnd(),
              let work = try? JSONDecoder().decode(RecsWork.self, from: input),
              UUID(uuidString: work.profile) != nil else { exit(2) }
        do {
            try await run(work)
        } catch {
            // Transport and SQLite errors can carry private URLs or paths.
            FileHandle.standardError.write(Data("Recommendation refresh failed.\n".utf8))
            exit(1)
        }
    }

    private static func run(_ work: RecsWork) async throws {
        let files = FileManager.default
        try files.createDirectory(at: work.profileDirectory, withIntermediateDirectories: true)
        let lease = open(work.root.appendingPathComponent("worker.lock").path, O_CREAT | O_RDWR, 0o600)
        guard lease >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(lease) }
        guard flock(lease, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let store = try RecsStore(at: work.root.appendingPathComponent("recs.sqlite"))
        let engine = RecommendationEngine(store: store, profile: work.profile)
        let day = RecsWork.nightKey()
        let budgetDay = RecsWork.nightKey(rolloverHour: 12)
        let counter = work.root.appendingPathComponent("budgets/\(budgetDay)")
        let credential = work.root.appendingPathComponent(".tmdb-key")
        defer { try? files.removeItem(at: credential) }
        try? files.removeItem(at: credential)
        let v3 = work.credential.utf8.count == 32 && work.credential.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
        if v3 {
            guard files.createFile(atPath: credential.path, contents: Data(work.credential.utf8),
                                   attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        }

        let resolver = Resolver(work: work, counter: counter, v3: v3)
        let ingest = work.profileDirectory.appendingPathComponent("ingest", isDirectory: true)
        let history = ingest.appendingPathComponent("history", isDirectory: true)
        try files.createDirectory(at: history, withIntermediateDirectories: true)
        let input = history.appendingPathComponent("\(work.profile).json")
        defer { try? files.removeItem(at: input) }
        try await resolver.prepareHistory(input, store: store)
        let spent = (try? Int(String(contentsOf: counter, encoding: .utf8))) ?? 0
        let pipeline = DataPipeline(store: store, cache: work.root.appendingPathComponent("providers"),
                                    tmdbKey: credential, nightlyBudget: max(0, 300 - spent), tmdbCounter: counter,
                                    tmdbBearerToken: v3 || work.credential.isEmpty ? nil : work.credential)
        // Refresh from the profile's latest history on every page build. Public
        // provider imports and catalogue enrichment still run only nightly.
        _ = try await pipeline.ingest(directory: ingest, personalProfile: work.nightly ? work.profile : nil,
                                      letterboxdUser: work.nightly ? work.letterboxd : nil)
        if work.nightly {
            if !work.credential.isEmpty || work.letterboxd != nil {
                _ = try await pipeline.enrich(profile: work.profile, letterboxdUser: work.letterboxd,
                                              includeCommunity: work.letterboxd != nil)
            }
            _ = try await pipeline.enrichEmbeddings()
        }

        try await drain(work, resolver: resolver, store: store, engine: engine)

        var artworkCache = try ArtworkPrewarmer(directory: work.imageDirectory)
        let localArt = RecsArtworkCache(directory: work.imageDirectory)
        let supplied = work.spotlightMetadata ?? []
        let metadata = Dictionary(supplied.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let now = Date.now
        var rejected = Set<TitleID>()
        var page = RecsPage(hero: nil, rows: [], spotlight: nil)
        // Retry once so artwork failures can be replaced by other qualifying titles.
        for attempt in 0...1 {
            guard let result = try await engine.run(now: now, requiresPoster: true, excluding: rejected,
                                                    spotlightMetadata: supplied, artwork: localArt) else { return }
            let shelves = result.page.rows.enumerated().filter { !$0.element.isProgress }
            let selected = shelves.flatMap { $0.element.titles } + result.page.spotlights.map(\.title)
                + [result.page.hero, result.page.premium?.title].compactMap { $0 }
            let ranked = Dictionary(uniqueKeysWithValues: result.ranked.map { ($0.title.id, $0) })
            let catalog = try await store.titles(ids: Set(selected).subtracting(ranked.keys))
            func card(_ id: TitleID) -> RecsPage.Card? {
                guard let title = ranked[id]?.title ?? catalog[id], !title.name.isEmpty,
                      let poster = artwork(title.poster, width: 342) else {
                    rejected.insert(id)
                    return nil
                }
                return RecsPage.Card(id: id, name: title.name, poster: poster,
                                     backdrop: artwork(title.backdrop, width: 780),
                                     lane: ranked[id]?.lane, propensity: ranked[id]?.propensity,
                                     era: result.page.periods?[id])
            }
            let rows = shelves.map { index, row -> (String, RecsPage.Row) in
                let cards = row.titles.compactMap { id -> RecsPage.Card? in
                    guard row.isEra else { return card(id) }
                    guard let title = ranked[id]?.title ?? catalog[id],
                          let period = result.page.periods?[id] else { return nil }
                    return localArt.eraCard(title, era: period, lane: ranked[id]?.lane, propensity: ranked[id]?.propensity,
                                            metadata: metadata[id])
                }
                return (row.template, RecsPage.Row(id: "\(index):\(row.template)", label: row.label, cards: cards))
            }
            let hero = result.page.hero.flatMap(card)
            // Only the existing poster rails and hero use the normal prewarmer.
            // Extra artwork is matched against the encoded disk tier below.
            let cards = rows.filter { $0.0 != "current-era" && $0.0 != "nostalgia" }
                .flatMap { $0.1.cards } + [hero].compactMap { $0 }
            await artworkCache.warm(cards.compactMap(\.poster) + [hero?.backdrop].compactMap { $0 })
            for card in cards where !artworkCache.isReady(card.poster) { rejected.insert(card.id) }
            func feature(_ card: RecsPage.Card) -> RecsPage.Card? {
                guard artworkCache.isReady(card.poster) else { return nil }
                return RecsPage.Card(id: card.id, name: card.name, poster: card.poster,
                                     backdrop: artworkCache.isReady(card.backdrop) ? card.backdrop : nil,
                                     lane: card.lane, propensity: card.propensity, era: card.era)
            }
            let preparedRows = rows.compactMap { template, row -> RecsPage.Row? in
                let cacheOnly = template == "current-era" || template == "nostalgia"
                let cards = cacheOnly ? row.cards : row.cards.filter { artworkCache.isReady($0.poster) }
                let minimum = template == "top" ? Recommender.maximumRowTitles : Recommender.minimumRowTitles
                guard cards.count >= minimum else { return nil }
                return RecsPage.Row(id: row.id, label: row.label, cards: cards)
            }
            let spotlight = result.page.spotlights.lazy.compactMap { subject -> RecsPage.Card? in
                let id = subject.title
                guard let title = ranked[id]?.title ?? catalog[id] else { return nil }
                return localArt.spotlight(subject, title: title, metadata: metadata[id],
                    lane: ranked[id]?.lane, propensity: ranked[id]?.propensity, era: result.page.periods?[id], now: now)
            }.first
            let premium = result.page.premium.flatMap { pick -> RecsPage.Card? in
                guard let title = ranked[pick.title]?.title ?? catalog[pick.title] else { return nil }
                return localArt.premium(pick, title: title, metadata: metadata[pick.title], now: now)
            }
            page = RecsPage(hero: hero.flatMap(feature), rows: preparedRows, spotlight: spotlight, premium: premium)
            if attempt == 1 || rejected.isEmpty { break }
        }
        if !page.isEmpty {
            try JSONEncoder().encode(page).write(to: work.pageFile, options: .atomic)
        } else if files.fileExists(atPath: work.pageFile.path) {
            try files.removeItem(at: work.pageFile)
        }
        if work.nightly {
            try day.write(to: work.profileDirectory.appendingPathComponent("nightly"), atomically: true, encoding: .utf8)
        }
    }

    private static func drain(_ work: RecsWork, resolver: Resolver, store: RecsStore,
                              engine: RecommendationEngine) async throws {
        let folder = work.profileDirectory.appendingPathComponent("events")
        let batches = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in batches.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where file.pathExtension == "json" {
            let batch = try JSONDecoder().decode([RecsRecord].self, from: Data(contentsOf: file))
            var pending: [RecsRecord] = []
            var events: [Event] = []
            for record in batch {
                guard record.event.profile == work.profile else { continue }
                if record.event.signal == .sessionOpened {
                    events.append(record.event)
                    continue
                }
                let availability = record.event.signal == .availability
                guard let id = try await resolver.id(record.media, allowNetwork: work.nightly && !availability) else {
                    if record.media.imdb != nil && record.event.date > Date.now.addingTimeInterval(-30 * 86_400) {
                        pending.append(record)
                    }
                    continue
                }
                let event = record.resolved(to: id)
                if let action = record.feedback {
                    try await engine.feedback(action, title: event.title, at: event.date, id: event.key,
                                              impression: event.impression, session: event.session)
                } else { events.append(event) }
            }
            try await store.record(events)
            if pending.isEmpty {
                try FileManager.default.removeItem(at: file)
            } else if pending.count != batch.count {
                try JSONEncoder().encode(pending).write(to: file, options: .atomic)
            }
        }
    }

    private static func artwork(_ value: String?, width: Int) -> String? {
        guard let value, !value.isEmpty else { return nil }
        if value.hasPrefix("/") { return "https://image.tmdb.org/t/p/w\(width)\(value)" }
        guard var url = URLComponents(string: value), url.scheme == "https", url.host == "image.tmdb.org" else { return nil }
        let path = url.path.split(separator: "/")
        guard path.count == 4, path[0] == "t", path[1] == "p" else { return nil }
        url.path = "/t/p/w\(width)/\(path[3])"
        return url.string
    }

}

private extension Page.Row {
    var isEra: Bool { template == "current-era" || template == "nostalgia" }

    /// Home builds its own Continue Watching shelf from the current profile history.
    var isProgress: Bool {
        template == "continue" || template == "continue-watching" || template == "next-season"
    }
}

private struct ArtworkPrewarmer {
    let directory: URL
    private var outcomes: [String: Bool] = [:]
    private let session: URLSession

    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 8
        config.httpMaximumConnectionsPerHost = 4
        session = URLSession(configuration: config)
    }

    func isReady(_ value: String?) -> Bool {
        guard let value else { return false }
        return outcomes[value] == true
    }

    mutating func warm(_ values: [String]) async {
        let pending = Set(values).filter { outcomes[$0] == nil }.sorted()
        let session = session
        let directory = directory
        await withTaskGroup(of: (String, Bool).self) { group in
            var urls = pending.makeIterator()
            func enqueue(_ value: String) {
                group.addTask {
                    (value, await Self.warm(value, using: session, directory: directory))
                }
            }
            for value in pending.prefix(4) {
                enqueue(value)
                _ = urls.next()
            }
            for await (value, ready) in group {
                outcomes[value] = ready
                if let next = urls.next() { enqueue(next) }
            }
        }
    }

    private static func warm(_ value: String, using session: URLSession, directory: URL) async -> Bool {
        guard let url = URL(string: value) else { return false }
        let file = directory.appendingPathComponent(RecsPage.artworkCacheKey(value))
        if decodes(file) { return true }
        guard let (temporary, response) = try? await session.download(from: url) else { return false }
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard (response as? HTTPURLResponse)?.statusCode == 200, decodes(temporary) else { return false }
        do {
            try Data(contentsOf: temporary).write(to: file, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private static func decodes(_ file: URL) -> Bool {
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...2_000_000).contains(size),
              let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return false }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 64
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) != nil
    }
}

private actor Resolver {
    let work: RecsWork
    let counter: URL
    let v3: Bool
    private var attempted = Set<String>()
    private var resolved: [String: Int]
    private let mapFile: URL
    private lazy var session = URLSession(configuration: .ephemeral)

    init(work: RecsWork, counter: URL, v3: Bool) {
        self.work = work
        self.counter = counter
        self.v3 = v3
        let file = work.profileDirectory.appendingPathComponent("ids.json")
        mapFile = file
        resolved = (try? JSONDecoder().decode([String: Int].self, from: Data(contentsOf: file))) ?? [:]
    }

    func id(_ media: RecsMedia, allowNetwork: Bool) async throws -> Int? {
        if let id = media.directID ?? resolved[media.key] { return id }
        guard allowNetwork, let imdb = media.imdb, !work.credential.isEmpty,
              attempted.count < 60, attempted.insert(media.key).inserted else { return nil }
        guard let data = try await fetch("/3/find/\(imdb)", query: ["external_source": "imdb_id"], lifetime: .infinity),
              let result = try? JSONDecoder().decode(Results.self, from: data),
              let id = (media.kind == .movie ? result.movie_results : result.tv_results).first?.id else { return nil }
        resolved[media.key] = id
        try JSONEncoder().encode(resolved).write(to: mapFile, options: .atomic)
        return id
    }

    /// Older app history carries IMDb IDs. Normalize known matches in a temporary
    /// input for the engine while preserving the original event IDs and timestamps.
    func prepareHistory(_ input: URL, store: RecsStore) async throws {
        try? FileManager.default.removeItem(at: input)
        guard let data = try? Data(contentsOf: work.history),
              var rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return }
        var titlesByName: [String: [Title]]?
        for index in rows.indices {
            guard let raw = rows[index]["itemID"] as? String else { continue }
            let kind: TitleID.Kind = rows[index]["mediaType"] as? String == "series" ? .tv : .movie
            let media = RecsMedia(id: raw, kind: kind)
            if let id = try await self.id(media, allowNetwork: work.nightly) {
                rows[index]["itemID"] = "tmdb:\(id)"
                continue
            }
            guard let name = rows[index]["title"] as? String, !name.isEmpty else { continue }
            if titlesByName == nil {
                let catalog = try await store.rankingSnapshot(profile: work.profile).titles
                titlesByName = Dictionary(grouping: catalog.values) { Self.historyTitleKey($0.name, kind: $0.id.kind) }
            }
            if let matches = titlesByName?[Self.historyTitleKey(name, kind: kind)], matches.count == 1,
               let match = matches.first {
                rows[index]["itemID"] = "tmdb:\(match.id.tmdb)"
            }
        }
        try JSONSerialization.data(withJSONObject: rows).write(to: input, options: .atomic)
    }

    private static func historyTitleKey(_ title: String, kind: TitleID.Kind) -> String {
        "\(kind.rawValue):" + title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func fetch(_ path: String, query: [String: String], lifetime: TimeInterval) async throws -> Data? {
        guard !work.credential.isEmpty else { return nil }
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "api.themoviedb.org"
        parts.path = path
        parts.queryItems = query.keys.sorted().map { URLQueryItem(name: $0, value: query[$0]) }
        let key = SHA256.hash(data: Data((parts.string ?? path).utf8)).map { String(format: "%02x", $0) }.joined()
        let directory = work.root.appendingPathComponent("tmdb-adapter")
        let cache = directory.appendingPathComponent(key)
        if let date = try? cache.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           Date.now.timeIntervalSince(date) < lifetime,
           let data = try? Data(contentsOf: cache) { return data }
        let spent = (try? Int(String(contentsOf: counter, encoding: .utf8))) ?? 0
        guard spent < 300 else { return nil }
        try FileManager.default.createDirectory(at: counter.deletingLastPathComponent(), withIntermediateDirectories: true)
        try String(spent + 1).write(to: counter, atomically: true, encoding: .utf8)
        if v3 { parts.queryItems?.append(URLQueryItem(name: "api_key", value: work.credential)) }
        guard let url = parts.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 8)
        if !v3 { request.setValue("Bearer " + work.credential, forHTTPHeaderField: "Authorization") }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: cache, options: .atomic)
        return data
    }

    private struct Results: Decodable {
        struct Match: Decodable { let id: Int }
        let movie_results: [Match]
        let tv_results: [Match]
    }
}
