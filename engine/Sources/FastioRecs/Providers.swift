import CryptoKit
import Darwin
import Foundation

public struct RequestUsage: Codable, Sendable {
    public var requests: [String: Int] = [:]
    public var cacheHits: [String: Int] = [:]
    public var failures: [String: Int] = [:]
}

enum Provider: String {
    case tmdb, letterboxd, anilist, reddit
    var lifetime: TimeInterval? {
        switch self {
        case .tmdb: nil
        case .letterboxd: 7 * 86_400
        case .anilist, .reddit: 86_400
        }
    }
}

actor CachedHTTP {
    private struct Receipt: Codable {
        var at: Date
        var status: Int
        var body: Data
    }

    private let root: URL
    private let keyFile: URL
    private let tmdbBearerToken: String?
    private let limit: Int
    private let tmdbCounter: URL
    private var usage = RequestUsage()
    private var inFlight: [String: Task<Data, Error>] = [:]

    init(root: URL, keyFile: URL, limit: Int, tmdbCounter: URL? = nil, tmdbBearerToken: String? = nil) {
        self.root = root
        self.keyFile = keyFile
        self.tmdbBearerToken = tmdbBearerToken
        self.limit = max(0, min(300, limit))
        self.tmdbCounter = tmdbCounter ?? root.appending(path: "tmdb/attempts")
    }

    func counters() -> RequestUsage { usage }

    func data(_ provider: Provider, url: URL, body: Data? = nil) async throws -> Data {
        let fingerprint = url.absoluteString + (body.map { "\n" + String(decoding: $0, as: UTF8.self) } ?? "")
        let digest = SHA256.hash(data: Data(fingerprint.utf8)).map { String(format: "%02x", Int($0)) }.joined()
        if let existing = inFlight[digest] { return try await existing.value }
        let task = Task { try await fetch(provider, url: url, body: body, digest: digest) }
        inFlight[digest] = task
        defer { inFlight[digest] = nil }
        return try await task.value
    }

    private func fetch(_ provider: Provider, url: URL, body: Data?, digest: String) async throws -> Data {
        let group = root.appending(path: provider.rawValue)
        try FileManager.default.createDirectory(at: group, withIntermediateDirectories: true)
        let descriptor = try await lock(group.appending(path: ".lock"))
        defer {
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
        let filename = group.appending(path: digest)
        let clock = Date.now
        if let content = try? Data(contentsOf: filename),
           let receipt = try? JSONDecoder().decode(Receipt.self, from: content),
           clock.timeIntervalSince(receipt.at) < (provider.lifetime ?? .infinity) {
            usage.cacheHits[provider.rawValue, default: 0] += 1
            guard receipt.status == 200 else { throw RecsError.provider(provider.rawValue, receipt.status) }
            return receipt.body
        }

        var target = url
        if provider == .tmdb {
            guard usage.requests[provider.rawValue, default: 0] < limit else { throw RecsError.budget("TMDB nightly") }
            if tmdbBearerToken == nil {
                guard let raw = try? String(contentsOf: keyFile, encoding: .utf8),
                      !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                    throw RecsError.input("TMDB key is missing or unreadable")
                }
                components.queryItems = (components.queryItems ?? []) + [
                    URLQueryItem(name: "api_key", value: raw.trimmingCharacters(in: .whitespacesAndNewlines))
                ]
                guard let credentialed = components.url else { throw RecsError.input("Invalid TMDB request") }
                target = credentialed
            }
            try await reserveAttempt(at: tmdbCounter)
        }
        if provider == .letterboxd {
            let timestamp = group.appending(path: ".last-start")
            let previous = (try? String(contentsOf: timestamp, encoding: .utf8)).flatMap(Double.init) ?? 0
            let interval = Date.now.timeIntervalSince1970 - previous
            if interval < 1.02 {
                try await Task.sleep(for: .milliseconds(Int64((1.02 - max(0, interval)) * 1_000) + 1))
            }
            try String(Date.now.timeIntervalSince1970).write(to: timestamp, atomically: true, encoding: .utf8)
        }

        usage.requests[provider.rawValue, default: 0] += 1
        let result = try autoreleasepool { try transfer(provider, url: target, body: body) }
        let (status, data) = result
        if status == 200 || status == 404 || provider == .letterboxd || provider == .reddit && status == 403 {
            try autoreleasepool {
                try save(Receipt(at: clock, status: status, body: status == 200 ? data : Data()), to: filename)
            }
        }
        guard status == 200 else {
            usage.failures[provider.rawValue, default: 0] += 1
            throw RecsError.provider(provider.rawValue, status)
        }
        return data
    }

    private func reserveAttempt(at counter: URL) async throws {
        try FileManager.default.createDirectory(at: counter.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = try await lock(counter.appendingPathExtension("lock"))
        defer { flock(descriptor, LOCK_UN); close(descriptor) }
        let total: Int
        if FileManager.default.fileExists(atPath: counter.path) {
            guard let stored = try? String(contentsOf: counter, encoding: .utf8), let value = Int(stored), value >= 0
            else { throw RecsError.input("Invalid TMDB request counter") }
            total = value
        } else { total = 0 }
        guard total < 3_000 else { throw RecsError.budget("TMDB lifetime") }
        try String(total + 1).write(to: counter, atomically: true, encoding: .utf8)
    }

    private func transfer(_ provider: Provider, url: URL, body: Data?) throws -> (Int, Data) {
        // Keep network buffers out of the recommender process. A credentialed URL goes over
        // the anonymous config pipe so it is absent from process arguments, files, and logs.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        func quoted(_ value: String) throws -> String {
            try String(decoding: encoder.encode(value), as: UTF8.self)
        }
        var settings = try "url = " + quoted(url.absoluteString) + "\n"
        if provider == .tmdb, let tmdbBearerToken {
            settings += try "header = " + quoted("Authorization: Bearer " + tmdbBearerToken) + "\n"
        }
        if let body {
            settings += "header = \"Content-Type: application/json\"\n"
            settings += try "data-binary = " + quoted(String(decoding: body, as: UTF8.self)) + "\n"
        }
        let input = Pipe()
        let output = Pipe()
        let curl = Process()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.arguments = ["-q", "--config", "-", "--silent", "--compressed", "--max-time", "25",
            "--max-filesize", "3500000", "--connect-timeout", "12", "--proto", "=https",
            "--write-out", "%{http_code}", "--user-agent",
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"]
        if provider == .anilist || provider == .reddit { curl.arguments? += ["--location", "--max-redirs", "3", "--proto-redir", "=https"] }
        curl.standardInput = input
        curl.standardOutput = output
        curl.standardError = FileHandle.nullDevice
        try curl.run()
        input.fileHandleForWriting.write(Data(settings.utf8))
        try input.fileHandleForWriting.close()
        var payload = Data()
        while let chunk = try output.fileHandleForReading.read(upToCount: 65_536), !chunk.isEmpty {
            if payload.count + chunk.count > 3_500_003 {
                curl.terminate()
                curl.waitUntilExit()
                return (0, Data())
            }
            payload.append(chunk)
        }
        curl.waitUntilExit()
        guard curl.terminationStatus == 0, payload.count >= 3,
              let code = Int(String(decoding: payload.suffix(3), as: UTF8.self)) else { return (0, Data()) }
        payload.removeLast(3)
        guard payload.count <= 3_500_000 else { return (0, Data()) }
        return (code, payload)
    }

    private func lock(_ url: URL) async throws -> Int32 {
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw RecsError.input("Could not open provider cache lock") }
        do {
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK || errno == EINTR else {
                    throw RecsError.input("Could not acquire provider cache lock")
                }
                try await Task.sleep(for: .milliseconds(80))
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private func save(_ receipt: Receipt, to url: URL) throws {
        guard receipt.body.count <= 3_500_000 else { throw RecsError.input("Provider response exceeds cache entry limit") }
        let data = try JSONEncoder().encode(receipt)
        // Three thousand TMDB requests typically occupy tens of MB. Bound the combined cache as well.
        let size = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .reduce(0) { total, directory in
                guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey]) else {
                    return total
                }
                return files.reduce(total) { sum, file in
                    sum + ((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                }
            }
        guard size + data.count <= 900_000_000 else { throw RecsError.budget("Disk cache") }
        try data.write(to: url, options: .atomic)
    }
}

typealias JSON = [String: Any]

func json(_ data: Data) throws -> JSON {
    guard let object = try JSONSerialization.jsonObject(with: data) as? JSON else {
        throw RecsError.input("Unexpected provider response")
    }
    return object
}

func providerURL(_ host: String, _ path: String, _ query: [String: String] = [:]) throws -> URL {
    var parts = URLComponents()
    parts.scheme = "https"
    parts.host = host
    parts.path = path
    if !query.isEmpty {
        parts.queryItems = query.sorted(by: { $0.key < $1.key }).map { URLQueryItem(name: $0.key, value: $0.value) }
    }
    guard let url = parts.url else { throw RecsError.input("Invalid provider URL") }
    return url
}

extension TitleID {
    public init?(reference: String, defaultKind: Kind = .movie) {
        let parts = reference.split(separator: ":")
        guard let last = parts.last, let id = Int(last), id > 0 else { return nil }
        self.init(parts.compactMap { Kind(rawValue: String($0)) }.first ?? defaultKind, id)
    }
}

struct TMDB {
    let http: CachedHTTP

    func get(_ path: String, _ query: [String: String] = [:]) async throws -> JSON {
        try json(await http.data(.tmdb, url: providerURL("api.themoviedb.org", "/3" + path, query)))
    }

    func find(_ imdb: String, kind: TitleID.Kind) async throws -> Title? {
        let result = try await get("/find/" + imdb, ["external_source": "imdb_id"])
        let key = kind == .movie ? "movie_results" : "tv_results"
        return (result[key] as? [JSON])?.first.flatMap { Self.title($0, kind: kind) }
    }

    func search(_ name: String, year: Int?, kind: TitleID.Kind?, language: String? = nil) async throws -> Title? {
        var query = ["query": name, "include_adult": "false"]
        if let year, let kind { query[kind == .movie ? "year" : "first_air_date_year"] = String(year) }
        let response = try await get("/search/\(kind?.rawValue ?? "multi")", query)
        let terms = Self.normalized(name)
        let ranked = (response["results"] as? [JSON] ?? []).compactMap { entry -> (Title, Double)? in
            guard let kind = kind ?? (entry["media_type"] as? String).flatMap(TitleID.Kind.init(rawValue:)),
                  let title = Self.title(entry, kind: kind) else { return nil }
            let aliases = [title.name, entry["original_title"] as? String, entry["original_name"] as? String].compactMap { $0 }
            let match = aliases.map { Self.nameMatch(terms, Self.normalized($0)) }.max() ?? 0
            guard match >= 0.65 else { return nil }
            if let year, let release = title.release, abs(Calendar(identifier: .gregorian).component(.year, from: release) - year) > 1 { return nil }
            var score = match + min(0.05, log1p(max(0, title.popularity)) / 180)
            if let language, title.language == language { score += 0.15 }
            if let year, let release = title.release, Calendar(identifier: .gregorian).component(.year, from: release) == year { score += 0.12 }
            return (title, score)
        }
        return ranked.max { $0.1 < $1.1 }?.0
    }

    func details(_ id: TitleID) async throws -> (Title, [Title], [Community])? {
        let movie = id.kind == .movie
        let append = movie ? "credits,keywords,recommendations,similar,release_dates" : "aggregate_credits,keywords,recommendations,similar,content_ratings"
        let endpoint = try providerURL("api.themoviedb.org", "/3/\(id.kind.rawValue)/\(id.tmdb)", ["append_to_response": append])
        let payload = try await http.data(.tmdb, url: endpoint)
        return try autoreleasepool { try Self.detailBatch(json(payload), id: id) }
    }

    static func detailBatch(_ raw: JSON, id: TitleID) -> (Title, [Title], [Community])? {
        let movie = id.kind == .movie
        guard var title = Self.title(raw, kind: id.kind), title.id == id else { return nil }
        let credits = (raw[movie ? "credits" : "aggregate_credits"] as? JSON) ?? [:]
        title.credits = Self.credits(credits, companies: raw["production_companies"] as? [JSON] ?? [])
        let tags = raw["keywords"] as? JSON
        title.keywords = ((tags?[movie ? "keywords" : "results"] as? [JSON]) ?? []).compactMap { $0["name"] as? String }.prefix(28).map { $0 }
        if movie {
            let regions = (raw["release_dates"] as? JSON)?["results"] as? [JSON] ?? []
            let india = regions.first { $0["iso_3166_1"] as? String == "IN" }
            let releases = india?["release_dates"] as? [JSON] ?? []
            title.digitalRelease = releases.filter { $0["type"] as? Int == 4 }.compactMap { parseDate($0["release_date"] as? String) }.min()
            title.theatricalIndia = releases.filter { [2, 3].contains($0["type"] as? Int ?? 0) }
                .compactMap { parseDate($0["release_date"] as? String) }.min()
            let us = regions.first { $0["iso_3166_1"] as? String == "US" }
            let certifications = releases + (us?["release_dates"] as? [JSON] ?? [])
            title.certification = certifications.compactMap { $0["certification"] as? String }
                .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        } else {
            let regions = (raw["content_ratings"] as? JSON)?["results"] as? [JSON] ?? []
            title.certification = ["IN", "US"].lazy.compactMap { country in
                regions.first { $0["iso_3166_1"] as? String == country }?["rating"] as? String
            }.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let episode = raw["next_episode_to_air"] as? JSON
            title.nextEpisode = parseDate(episode?["air_date"] as? String)
            title.nextSeason = episode?["season_number"] as? Int
            let aired = raw["last_episode_to_air"] as? JSON
            title.lastSeason = aired?["season_number"] as? Int
            if let season = title.lastSeason, season > 0, let number = aired?["episode_number"] as? Int,
               number > 0, let date = parseDate(aired?["air_date"] as? String) {
                let previous = (raw["seasons"] as? [JSON])?.first { $0["season_number"] as? Int == season - 1 }
                let episodeID = (aired?["id"] as? Int).flatMap { $0 > 0 ? String($0) : nil }
                title.lastAiredEpisode = SpotlightEpisode(season: season, episode: number, released: date,
                    id: episodeID, still: aired?["still_path"] as? String,
                    previousSeasonCount: previous?["episode_count"] as? Int)
            }
            title.totalSeasons = raw["number_of_seasons"] as? Int
        }
        title.detailed = true
        var nearby = [Title]()
        var groups = [Community]()
        for (field, source) in [("similar", CommunitySource.tmdbSimilar), ("recommendations", .tmdbRecommendation)] {
            let rows = (raw[field] as? JSON)?["results"] as? [JSON] ?? []
            let candidates = rows.prefix(20).compactMap { Self.title($0, kind: id.kind) }
            nearby += candidates
            if !candidates.isEmpty {
                groups.append(Community(id: "\(source.rawValue):\(id)", source: source, anchor: id, titles: candidates.map(\.id)))
            }
        }
        return (title, nearby, groups)
    }

    static func title(_ row: JSON, kind: TitleID.Kind) -> Title? {
        guard let id = row["id"] as? Int, let name = (row["title"] ?? row["name"]) as? String, !name.isEmpty else { return nil }
        var result = Title(id: TitleID(kind, id), name: name, language: row["original_language"] as? String ?? "")
        result.origin = (row["origin_country"] as? [String])
            ?? (row["production_countries"] as? [JSON] ?? []).compactMap { $0["iso_3166_1"] as? String }
        result.release = parseDate((row["release_date"] ?? row["first_air_date"]) as? String)
        if result.release != nil { result.releaseIsYearOnly = false }
        result.genres = (row["genres"] as? [JSON])?.compactMap { $0["name"] as? String }
            ?? (row["genre_ids"] as? [Int] ?? []).compactMap { genres[$0] }
        result.overview = row["overview"] as? String ?? ""
        result.vote = row["vote_average"] as? Double ?? 0
        result.votes = row["vote_count"] as? Int ?? 0
        result.popularity = row["popularity"] as? Double ?? 0
        result.marketObservedAt = .now
        result.franchise = (row["belongs_to_collection"] as? JSON)?["id"] as? Int
        result.runtime = row["runtime"] as? Int ?? (row["episode_run_time"] as? [Int])?.first
        result.poster = row["poster_path"] as? String
        result.backdrop = row["backdrop_path"] as? String
        // Only title imagery in an already supplied response. Company and network
        // logos belong to other entities and must never stand in for title art.
        let logos = (row["images"] as? JSON)?["logos"] as? [JSON] ?? []
        let preferred = logos.first { $0["iso_639_1"] as? String == result.language }
            ?? logos.first { $0["iso_639_1"] as? String == "en" } ?? logos.first
        result.logo = preferred?["file_path"] as? String ?? row["logo_path"] as? String
        result.anime = result.language == "ja" && result.genres.contains("Animation")
        return result
    }

    private static func credits(_ data: JSON, companies: [JSON]) -> [Credit] {
        var result = [Credit]()
        for (index, row) in (data["cast"] as? [JSON] ?? []).prefix(8).enumerated() {
            if let id = row["id"] as? Int, let name = row["name"] as? String {
                result.append(Credit(id: id, name: name, role: .cast, billing: row["order"] as? Int ?? index))
            }
        }
        
        for row in data["crew"] as? [JSON] ?? [] {
            guard let id = row["id"] as? Int, let name = row["name"] as? String else { continue }
            let entries = (row["jobs"] as? [JSON]) ?? [row]
            for entry in entries {
                if let job = entry["job"] as? String, let role = jobs[job] {
                    let credit = Credit(id: id, name: name, role: role)
                    if !result.contains(credit) { result.append(credit) }
                }
            }
        }
        for row in companies.prefix(5) {
            if let id = row["id"] as? Int, let name = row["name"] as? String {
                result.append(Credit(id: id, name: name, role: .banner))
            }
        }
        return result
    }

    private static let jobs: [String: Role] = [
        "Director": .director, "Writer": .writer, "Screenplay": .writer,
        "Original Music Composer": .composer, "Music": .composer, "Music Director": .composer,
        "Director of Photography": .cinematographer, "Editor": .editor
    ]

    func filmography(_ credit: Credit) async throws -> [Title] {
        let response = try await http.data(.tmdb,
            url: providerURL("api.themoviedb.org", "/3/person/\(credit.id)/combined_credits"))
        return try autoreleasepool { Self.filmography(try json(response), for: credit) }
    }

    static func filmography(_ response: JSON, for credit: Credit) -> [Title] {
        let rows = response[credit.role == .cast ? "cast" : "crew"] as? [JSON] ?? []
        return rows.compactMap { row in
            guard credit.role == .cast || (row["job"] as? String).flatMap({ jobs[$0] }) == credit.role,
                  row["adult"] as? Bool != true,
                  let kind = (row["media_type"] as? String).flatMap(TitleID.Kind.init(rawValue:)),
                  var title = title(row, kind: kind) else { return nil }
            var attached = credit
            attached.billing = row["order"] as? Int ?? credit.billing
            title.credits = [attached]
            title.craftRetrieved = true
            return title
        }
    }

    func collection(_ id: Int) async throws -> [Title] {
        let response = try await http.data(.tmdb,
            url: providerURL("api.themoviedb.org", "/3/collection/\(id)"))
        return try autoreleasepool { Self.orderedCollection(try json(response), id: id) }
    }

    static func orderedCollection(_ response: JSON, id: Int) -> [Title] {
        let parts = (response["parts"] as? [JSON] ?? []).compactMap { title($0, kind: .movie) }
            .sorted { ($0.release ?? .distantFuture, $0.id) < ($1.release ?? .distantFuture, $1.id) }
        return parts.enumerated().map { index, part in
            var title = part
            title.franchise = id
            if part.release != nil {
                title.collectionPosition = index
                if index > 0 { title.predecessor = parts[index - 1].id }
            }
            return title
        }
    }

    static func normalized(_ name: String) -> String {
        name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func nameMatch(_ a: String, _ b: String) -> Double {
        if a == b { return 1 }
        if a.replacingOccurrences(of: " ", with: "") == b.replacingOccurrences(of: " ", with: "") { return 0.98 }
        let terms = Set(a.split(separator: " "))
        let other = Set(b.split(separator: " "))
        return Double(terms.intersection(other).count) / Double(max(1, terms.union(other).count))
    }

    private static let genres = [28:"Action", 12:"Adventure", 16:"Animation", 35:"Comedy", 80:"Crime", 99:"Documentary",
        18:"Drama", 10751:"Family", 14:"Fantasy", 36:"History", 27:"Horror", 10402:"Music", 9648:"Mystery",
        10749:"Romance", 878:"Science Fiction", 10770:"TV Movie", 53:"Thriller", 10752:"War", 37:"Western",
        10759:"Action & Adventure", 10762:"Kids", 10763:"News", 10764:"Reality", 10765:"Sci-Fi & Fantasy",
        10766:"Soap", 10767:"Talk", 10768:"War & Politics"]
}
