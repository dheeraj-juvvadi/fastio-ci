import Foundation

struct LetterboxdEntry: Sendable {
    var slug: String
    var name: String
    var id: TitleID?
    var year: Int?
    var watched: Date?
    var published: Date?
    var rating: Double?
    var liked = false
    var rewatch = false
    var review: String?
    var tags: [String] = []
    var sourceID: String?
}

struct Letterboxd {
    let http: CachedHTTP
    let tmdb: TMDB

    private func data(_ path: String) async throws -> Data {
        try await http.data(.letterboxd, url: providerURL("letterboxd.com", path))
    }

    func html(_ path: String) async throws -> String { String(decoding: try await data(path), as: UTF8.self) }

    func rss(_ user: String, includeReviews: Bool = true) async throws -> [LetterboxdEntry] {
        try Self.validate(user)
        let parser = RSSParser(includeReviews: includeReviews)
        let xml = XMLParser(data: try await data("/\(user)/rss/"))
        xml.delegate = parser
        guard xml.parse() else { throw RecsError.input("Unrecognized Letterboxd RSS") }
        return parser.entries
    }

    func history(_ user: String) async throws -> [LetterboxdEntry] {
        try Self.validate(user)
        var result = [LetterboxdEntry]()
        var failures = 0
        do { result = try await rss(user) } catch { failures += 1 }
        for mode in ["diary", "ratings"] {
            for page in 1...16 {
                let prefix = mode == "diary" ? "/\(user)/films/diary" : "/\(user)/films"
                let path = page == 1 ? prefix + "/" : prefix + "/page/\(page)/"
                guard let body = try? await html(path) else { failures += 1; break }
                let items = mode == "diary" ? Self.diary(body) : Self.ratings(body)
                result += items
                if items.isEmpty || !Self.hasNext(body) { break }
            }
        }
        guard !result.isEmpty || failures == 0 else { throw RecsError.input("No Letterboxd history endpoints returned usable data") }
        return result
    }

    func events(_ entries: [LetterboxdEntry], profile: String, known: [String: [Title]]) async -> (titles: [Title], events: [Event]) {
        var titles = [TitleID: Title]()
        var events = [String: Event]()
        var ids = [String: Title]()
        var missed = Set<String>()
        for entry in entries where !entry.slug.isEmpty {
            if let id = entry.id {
                ids[entry.slug] = Title(id: id, name: entry.name)
            }
        }
        let ordered = entries.sorted {
            let left = $0.watched ?? $0.published ?? .distantPast
            let right = $1.watched ?? $1.published ?? .distantPast
            if left != right { return left < right }
            return ($0.sourceID ?? "") < ($1.sourceID ?? "")
        }
        var datedRatings = Set<TitleID>()
        for entry in ordered {
            var result = ids[entry.slug]
            if result == nil, !missed.contains(entry.slug) {
                let matching = known[TMDB.normalized(entry.name)] ?? []
                if matching.count == 1 { result = matching.first }
                if result == nil {
                    result = try? await tmdb.search(entry.name, year: entry.year, kind: .movie)
                }
                if let result { ids[entry.slug] = result }
                else { missed.insert(entry.slug) }
            }
            guard var title = result else { continue }
            if title.release == nil, let year = entry.year {
                title.release = parseDate("\(year)-01-01")
                title.releaseIsYearOnly = true
            }
            titles[title.id] = title
            // Untimestamped ratings are valid for recommendations from the observation date forward.
            let at = entry.watched ?? entry.published ?? Date.now
            let day = at.formatted(.iso8601.year().month().day().dateSeparator(.dash))
            let key = "letterboxd:\(title.id):\(day)"
            if entry.watched != nil {
                let signal: Signal = entry.rewatch ? .rewatch : .finish
                var event = Event(key: key + ":watch", profile: profile, title: title.id, date: at, source: .letterboxd, signal: signal)
                event.text = entry.review
                event.tags = entry.tags
                if let existing = events[event.key] {
                    if existing.signal == .rewatch && signal != .rewatch {
                        let review = event.text
                        let tags = event.tags
                        event = existing
                        event.text = review ?? event.text
                        if let tags, !tags.isEmpty { event.tags = tags }
                    } else {
                        event.text = event.text ?? existing.text
                        if event.tags?.isEmpty == true { event.tags = existing.tags }
                    }
                }
                events[event.key] = event
            }
            if let rating = entry.rating, (0.5...5).contains(rating), entry.watched != nil || !datedRatings.contains(title.id) {
                let ratingAt = max(at, entry.published ?? at)
                let ratingKey = entry.watched == nil && entry.published == nil ? "letterboxd:\(title.id):current" : key
                let event = Event(key: ratingKey + ":rating", profile: profile, title: title.id, date: ratingAt,
                                  source: .letterboxd, signal: .rating, value: rating)
                if events[event.key].map({ $0.date <= event.date }) ?? true { events[event.key] = event }
                if entry.watched != nil { datedRatings.insert(title.id) }
            }
            if entry.liked {
                let event = Event(key: key + ":like", profile: profile, title: title.id, date: at,
                                  source: .letterboxd, signal: .like)
                events[event.key] = event
            }
        }
        // A dated diary rating supersedes the same untimestamped profile rating.
        for id in datedRatings {
            let key = "letterboxd:\(id):current:rating"
            if let current = events[key], events.values.contains(where: {
                $0.title == id && $0.signal == .rating && $0.key != key && $0.value == current.value
            }) { events[key] = nil }
        }
        return (Array(titles.values), events.values.sorted { $0.key < $1.key })
    }

    func following(_ user: String) async throws -> [String] {
        try Self.validate(user)
        var result = Set<String>()
        for page in 1...8 {
            let path = page == 1 ? "/\(user)/following/" : "/\(user)/following/page/\(page)/"
            let body = try await html(path)
            result.formUnion(Self.members(body))
            if !Self.hasNext(body) { break }
        }
        return result.subtracting([user]).sorted()
    }

    static func members(_ body: String) -> Set<String> {
        let matches = body.matches(of: /(?i)(?:data-username="|href="\/)([a-z0-9_]+)(?:"|\/"[^>]*(?:class="[^"]*(?:name|avatar)|>\s*<img))/)
        return Set(matches.map { String($0.1).lowercased() }).subtracting(["film", "films", "lists", "members", "search", "about", "signin", "welcome"])
    }

    static func listPaths(_ body: String) -> [String] {
        Array(Set(body.matches(of: /(?i)href="(\/[a-z0-9_]+\/list\/[a-z0-9_-]+\/)"/).map { String($0.1) })).sorted()
    }

    static func diary(_ body: String) -> [LetterboxdEntry] {
        var rows = [LetterboxdEntry]()
        body.enumerateMatches(pattern: #"(?is)<tr\b[^>]*class="[^"]*diary-entry-row[^"]*"[^>]*>.*?</tr>"#) { row in
            let entries = posters(row)
            guard var item = entries.first ?? diaryFallback(row) else { return }
            let explicit = row.firstCapture(#"(?:data-viewing-date|datetime)="(\d{4}-\d{2}-\d{2})"#)
            let dateLink = row.firstCapture(#"/(?:films/diary/)?for/(\d{4}/\d{2}/\d{2})"#)?.replacingOccurrences(of: "/", with: "-")
            item.watched = parseDate(explicit ?? dateLink)
            item.rating = readRating(row) ?? row.firstCapture(#"<input\b[^>]*class="[^"]*rateit-field[^"]*"[^>]*\bvalue="(10|[1-9])""#)
                .flatMap(Double.init).map { $0 / 2 }
            item.liked = row.range(of: #"icon-(?:liked|like)(?:\s|")"#, options: .regularExpression) != nil
            if let status = row.firstCapture(#"class="([^"]*js-td-rewatch[^"]*)""#) {
                item.rewatch = !status.contains("icon-status-off")
            } else {
                item.rewatch = row.range(of: #"icon-rewatch(?:\s|")"#, options: .regularExpression) != nil
            }
            item.year = item.year ?? row.firstCapture(#"(?is)(?:td-calendar|td-released).*?>(\d{4})<"#).flatMap(Int.init)
            if item.watched != nil { rows.append(item) }
        }
        return rows
    }

    private static func diaryFallback(_ block: String) -> LetterboxdEntry? {
        guard let slug = block.firstCapture(#"/film/([a-z0-9-]+)/"#) else { return nil }
        let title = block.firstCapture(#"(?is)href="[^"]*/film/[a-z0-9-]+/[^"]*"[^>]*>([^<]+)</a>"#)
        return LetterboxdEntry(slug: slug, name: entities(title ?? slug.replacingOccurrences(of: "-", with: " ")))
    }

    static func ratings(_ body: String) -> [LetterboxdEntry] {
        var items = [LetterboxdEntry]()
        body.enumerateMatches(pattern: #"(?is)<li\b[^>]*class="[^"]*(?:poster-container|griditem)[^"]*"[^>]*>.*?</li>"#) { block in
            for var entry in posters(block) {
                entry.rating = entry.rating ?? readRating(block)
                entry.liked = block.range(of: #"icon-liked(?:\s|")"#, options: .regularExpression) != nil
                items.append(entry)
            }
        }
        return items.isEmpty ? posters(body) : items
    }

    static func posters(_ body: String) -> [LetterboxdEntry] {
        var items = [LetterboxdEntry]()
        var visited = Set<String>()
        body.enumerateMatches(pattern: #"(?is)<(?:div|li|a)\b[^>]*\bdata-(?:film-slug|item-slug|item-link|target-link|film-link|film-name|item-name)="[^"]+"[^>]*>"#) { tag in
            let link = tag.firstCapture(#"data-(?:item-link|target-link|film-link)="[^"]*/film/([^/"]+)"#)
            let named = tag.firstCapture(#"data-(?:film-slug|item-slug)="([^"]+)"#)
            guard let slug = link ?? named, visited.insert(slug).inserted else { return }
            let fullName = tag.firstCapture(#"data-(?:film|item)-full-display-name="([^"]+)""#)
            let shortName = tag.firstCapture(#"data-(?:film|item)-name="([^"]+)""#)
            let display = entities(fullName ?? shortName ?? slug.replacingOccurrences(of: "-", with: " "))
            let clean = display.replacingOccurrences(of: #"\s*\(\d{4}\)$"#, with: "", options: .regularExpression)
            let year = display.firstCapture(#"\((\d{4})\)$"#).flatMap(Int.init) ?? tag.firstCapture(#"data-film-release-year="(\d{4})""#).flatMap(Int.init)
            let id = tag.firstCapture(#"data-tmdb-id="(\d+)""#).flatMap { TitleID(reference: $0) }
            items.append(LetterboxdEntry(slug: slug, name: clean, id: id, year: year, rating: readRating(tag)))
        }
        return items
    }

    static func csvExport(at directory: URL) throws -> [LetterboxdEntry] {
        let candidates = ["diary.csv", "ratings.csv", "reviews.csv", "likes/films.csv"]
        return try candidates.flatMap { path -> [LetterboxdEntry] in
            let file = directory.appending(path: path)
            guard FileManager.default.fileExists(atPath: file.path) else { return [] }
            let rows = parseCSV(try String(contentsOf: file, encoding: .utf8))
            guard let header = rows.first else { return [] }
            return rows.dropFirst().compactMap { cells in
                let fields = Dictionary(zip(header, cells), uniquingKeysWith: { first, _ in first })
                guard let name = fields["Name"], !name.isEmpty else { return nil }
                let uri = fields["Letterboxd URI"] ?? ""
                let slug = uri.firstCapture(#"/film/([^/]+)"#) ?? TMDB.normalized(name).replacingOccurrences(of: " ", with: "-")
                return LetterboxdEntry(slug: slug, name: name, year: fields["Year"].flatMap(Int.init),
                                       watched: parseDate(fields["Watched Date"]), published: parseDate(fields["Date"]),
                                       rating: fields["Rating"].flatMap(Double.init), liked: path.hasPrefix("likes/"),
                                       rewatch: fields["Rewatch"] == "Yes", review: fields["Review"],
                                       tags: fields["Tags"]?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? [])
            }
        }
    }

    static func parseCSV(_ input: String) -> [[String]] {
        var rows = [[String]]()
        var row = [String]()
        var field = ""
        var quoted = false
        var iterator = input.makeIterator()
        var current = iterator.next()
        while let character = current {
            let next = iterator.next()
            if character == "\"" {
                if quoted && next == "\"" {
                    field.append(character)
                    current = iterator.next()
                    continue
                }
                quoted.toggle()
            } else if !quoted && character == "," {
                row.append(field)
                field = ""
            } else if !quoted && character.isNewline {
                row.append(field)
                rows.append(row)
                row = []
                field = ""
            } else {
                field.append(character)
            }
            current = next
        }
        if !row.isEmpty || !field.isEmpty { rows.append(row + [field]) }
        return rows
    }

    static func validate(_ user: String) throws {
        guard user.wholeMatch(of: /[a-zA-Z0-9_]{1,32}/) != nil else { throw RecsError.input("Invalid Letterboxd account name") }
    }

    private static func hasNext(_ body: String) -> Bool {
        body.range(of: #"rel="next"|class="[^"]*\bnext\b[^"]*"[^>]*href="#, options: .regularExpression) != nil
    }

    static func publicQuality(_ html: String) -> (vote: Double, votes: Int)? {
        let container = html.firstCapture(#"(?is)"aggregateRating"\s*:\s*(\{[^}]*\})"#)
        guard let container, let fields = try? json(Data(container.utf8)) else { return nil }
        let rating = fields["ratingValue"] as? Double ?? (fields["ratingValue"] as? String).flatMap(Double.init)
        let count = fields["ratingCount"] as? Int ?? (fields["ratingCount"] as? String).flatMap(Int.init)
        guard let rating, let count, rating > 0, rating <= 5, count > 0 else { return nil }
        return (rating, count)
    }

    static func readRating(_ text: String) -> Double? {
        text.firstCapture(#"\brated-(10|[1-9])\b"#).flatMap(Double.init).map { $0 / 2 }
    }
}

private final class RSSParser: NSObject, XMLParserDelegate {
    var entries = [LetterboxdEntry]()
    private var inside = false
    private var key = ""
    private var fields = [String: String]()
    private let includeReviews: Bool

    init(includeReviews: Bool) { self.includeReviews = includeReviews }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        if elementName == "item" {
            inside = true
            fields = [:]
        }
        if inside { key = elementName }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inside && (key != "description" || includeReviews) { fields[key, default: ""] += string }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if inside && (key != "description" || includeReviews) { fields[key, default: ""] += String(decoding: CDATABlock, as: UTF8.self) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        guard inside, elementName == "item" else {
            if key == elementName { key = "" }
            return
        }
        inside = false
        let published = DateFormatter()
        published.locale = Locale(identifier: "en_US_POSIX")
        published.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        let name = fields["letterboxd:filmTitle"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name, !name.isEmpty else { return }
        let slug = fields["link"]?.firstCapture(#"/film/([^/]+)/"#) ?? TMDB.normalized(name).replacingOccurrences(of: " ", with: "-")
        let description = fields["description"]
        let review = description?.replacingOccurrences(of: #"(?is)<p>\s*<img[^>]*>\s*</p>|<[^>]+>"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        entries.append(LetterboxdEntry(slug: slug, name: name, id: fields["tmdb:movieId"].flatMap { TitleID(reference: $0.trimmingCharacters(in: .whitespacesAndNewlines)) },
                                       year: fields["letterboxd:filmYear"].flatMap(Int.init), watched: parseDate(fields["letterboxd:watchedDate"]),
                                       published: fields["pubDate"].flatMap { published.date(from: $0.trimmingCharacters(in: .whitespacesAndNewlines)) },
                                       rating: fields["letterboxd:memberRating"].flatMap(Double.init),
                                       liked: fields["letterboxd:memberLike"]?.lowercased() == "yes",
                                       rewatch: fields["letterboxd:rewatch"] == "Yes", review: review.map(entities),
                                       sourceID: fields["guid"]))
    }
}

extension String {
    func firstCapture(_ pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: self, range: NSRange(startIndex..<endIndex, in: self)),
              match.numberOfRanges >= 2, let range = Range(match.range(at: 1), in: self) else { return nil }
        return String(self[range])
    }

    func enumerateMatches(pattern: String, _ each: (String) -> Void) {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return }
        for match in regex.matches(in: self, range: NSRange(startIndex..<endIndex, in: self)) {
            if let range = Range(match.range, in: self) { each(String(self[range])) }
        }
    }
}

func entities(_ text: String) -> String {
    let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "ndash": "–", "mdash": "—"]
    var result = text
    for match in text.matches(of: /&(#x[0-9a-fA-F]+|#\d+|[a-zA-Z]+);/).reversed() {
        let entity = String(match.1)
        let scalar = if entity.hasPrefix("#x") { UInt32(entity.dropFirst(2), radix: 16).flatMap(UnicodeScalar.init) }
            else if entity.hasPrefix("#") { UInt32(entity.dropFirst()).flatMap(UnicodeScalar.init) }
            else { nil as UnicodeScalar? }
        if let decoded = scalar.map(String.init) ?? named[entity] {
            result.replaceSubrange(match.range, with: decoded)
        }
    }
    return result
}

struct TasteTwin: Codable, Sendable {
    let member: String
    let match: Double
    let overlap: Int
}

extension Letterboxd {
    static func agreement(_ profile: [TitleID: Double], _ other: [TitleID: Double]) -> (score: Double, overlap: Int) {
        let shared = Set(profile.keys).intersection(other.keys).sorted()
        guard shared.count >= 3 else { return (0, shared.count) }
        let a = mean(Array(profile.values))
        let b = mean(Array(other.values))
        var dot = 0.0
        var left = 0.0
        var right = 0.0
        for id in shared {
            let x = profile[id, default: a] - a
            let y = other[id, default: b] - b
            dot += x * y
            left += x * x
            right += y * y
        }
        guard left > 0 && right > 0 else { return (0, shared.count) }
        return (dot / sqrt(left * right) * Double(shared.count) / Double(shared.count + 5), shared.count)
    }

    func community(user: String, profile: String, catalog: [TitleID: Title], preferences: [Event],
                   languages: [String], at now: Date, previousTwins: [TasteTwin]? = nil) async throws -> CommunityResult {
        try Self.validate(user)
        var result = CommunityResult()
        let names = Dictionary(grouping: catalog.values, by: { TMDB.normalized($0.name) })
        let diary = (try? await history(user)) ?? []
        let personal = Dictionary(preferences.filter { $0.signal == .rating && $0.date <= now }
            .sorted { ($0.date, $0.key) < ($1.date, $1.key) }.map { ($0.title, $0.value) },
            uniquingKeysWith: { _, newer in newer })
        let center = personal.isEmpty ? 3.5 : mean(Array(personal.values))
        var seeds = [LetterboxdEntry]()
        var addedSlugs = Set<String>()
        for entry in diary {
            let own = entry.id.flatMap { personal[$0] } ?? entry.rating
            if own.map({ abs($0 - center) >= 0.7 }) == true, addedSlugs.insert(entry.slug).inserted { seeds.append(entry) }
        }
        let ownTitlesBySlug = Dictionary(diary.compactMap { entry -> (String, TitleID)? in
            if let id = entry.id { return (entry.slug, id) }
            let options = names[TMDB.normalized(entry.name)] ?? []
            return options.count == 1 ? options.first.map { (entry.slug, $0.id) } : nil
        }, uniquingKeysWith: { first, _ in first })
        var following = [String]()
        do { following = try await self.following(user) }
        catch { result.issues.append("Letterboxd following: \(error)") }

        var sourceBySlug = [String: Title?]()
        func resolve(_ entry: LetterboxdEntry, allowSearch: Bool) async -> Title? {
            if let id = entry.id { return catalog[id] ?? Title(id: id, name: entry.name) }
            if let cached = sourceBySlug[entry.slug] { return cached }
            let options = names[TMDB.normalized(entry.name)] ?? []
            if options.count == 1, let title = options.first {
                sourceBySlug[entry.slug] = .some(title)
                return title
            }
            guard allowSearch else { return nil }
            let title = try? await tmdb.search(entry.name, year: entry.year, kind: .movie)
            sourceBySlug[entry.slug] = .some(title)
            return title
        }

        var members = Set<String>()
        var lists = Set<String>()
        func usableSlug(_ slug: String) -> Bool { slug.wholeMatch(of: /[a-zA-Z0-9-]{1,160}/) != nil }
        for seed in seeds.prefix(8) where usableSlug(seed.slug) {
            if previousTwins == nil, let likes = try? await html("/film/\(seed.slug)/likes/") {
                members.formUnion(Self.members(likes).sorted().prefix(16))
            }
            if let title = await resolve(seed, allowSearch: false), let body = try? await html("/film/\(seed.slug)/"),
               let quality = Self.publicQuality(body) {
                var featured = title
                featured.letterboxdVote = quality.vote * 2
                featured.letterboxdVotes = quality.votes
                result.titles.append(featured)
            }
            if let collection = try? await html("/film/\(seed.slug)/lists/") {
                lists.formUnion(Self.listPaths(collection).prefix(6))
            }
        }
        var candidateMembers = [String: [LetterboxdEntry]]()
        let followSet = Set(following.prefix(50))
        let potential = previousTwins.map { $0.map(\.member) }
            ?? Array(members.subtracting(followSet).subtracting([user]).sorted().prefix(85))
        let allMembers = followSet.union(potential).sorted()
        for member in allMembers {
            guard let recent = try? await rss(member, includeReviews: false), !recent.isEmpty else { continue }
            candidateMembers[member] = recent
        }
        var twins = previousTwins ?? []
        if previousTwins == nil {
            var overlaps = [(member: String, count: Int)]()
            func ratings(_ entries: [LetterboxdEntry]) -> [TitleID: Double] {
                Dictionary(entries.compactMap { entry in
                    if let title = entry.id ?? ownTitlesBySlug[entry.slug], let rating = entry.rating { return (title, rating) }
                    return nil
                }, uniquingKeysWith: { earlier, _ in earlier })
            }
            for (member, entries) in candidateMembers where !followSet.contains(member) {
                let match = Self.agreement(personal, ratings(entries))
                if match.score >= 0.13 { twins.append(TasteTwin(member: member, match: match.score, overlap: match.overlap)) }
                else if match.overlap > 0 { overlaps.append((member, match.overlap)) }
            }
            overlaps.sort { $0.count == $1.count ? $0.member < $1.member : $0.count > $1.count }
            for candidate in overlaps.prefix(28) {
                guard let page = try? await html("/\(candidate.member)/films/") else { continue }
                let entries = candidateMembers[candidate.member, default: []] + Self.ratings(page)
                let match = Self.agreement(personal, ratings(entries))
                if match.score >= 0.13 { twins.append(TasteTwin(member: candidate.member, match: match.score, overlap: match.overlap)) }
            }
            twins.sort { $0.match == $1.match ? $0.member < $1.member : $0.match > $1.match }
            twins = Array(twins.prefix(50))
            if !personal.isEmpty && !candidateMembers.isEmpty { result.twins = twins }
        }
        let cohorts = followSet.sorted().map { ($0, 1.0, CommunitySource.followedDiary) } +
            twins.prefix(50).map { ($0.member, $0.match, CommunitySource.twinDiary) }
        var buzz = [String: [TitleID: Double]]()
        for (member, weight, source) in cohorts {
            var members = Set<TitleID>()
            for entry in candidateMembers[member] ?? [] where entry.rating.map({ $0 >= 3.5 }) ?? false {
                guard let title = await resolve(entry, allowSearch: false) else { continue }
                result.titles.append(title)
                members.insert(title.id)
                if let at = entry.published ?? entry.watched, (0...8).contains(days(now, since: at)) {
                    let name = source == .followedDiary ? "following" : "twin"
                    buzz[name, default: [:]][title.id, default: 0] += weight * exp2(-days(now, since: at) / 7)
                }
            }
            if members.count >= 2 {
                result.communities.append(Community(id: "letterboxd:\(source.rawValue):\(member)", source: source,
                    titles: members.sorted(), observed: now, profile: profile))
            }
        }
        for (kind, values) in buzz {
            result.trends += values.map { Trend(title: $0.key, source: kind, date: now, strength: log1p($0.value), profile: profile) }
        }

        for route in lists.sorted().prefix(18) {
            guard let page = try? await html(route) else { continue }
            var ids = Set<TitleID>()
            let entries = Self.posters(page).prefix(55)
            let matches = entries.filter { entry in
                if let id = entry.id { return personal[id, default: 0] >= center + 0.25 }
                return (names[TMDB.normalized(entry.name)] ?? []).contains { personal[$0.id, default: 0] >= center + 0.25 }
            }.count
            guard matches >= 2 else { continue }
            for entry in entries {
                if let title = await resolve(entry, allowSearch: ids.count < 20) {
                    ids.insert(title.id)
                    result.titles.append(title)
                }
            }
            if ids.count > 2 {
                result.communities.append(Community(id: route, source: .letterboxdList, titles: ids.sorted(), observed: now))
            }
        }

        var trendFailures = 0
        let namesByLanguage = languages.prefix(6).map { languageName($0).lowercased().replacingOccurrences(of: " ", with: "-") }
        let trendRoutes = ["/films/popular/this/week/", "/films/popular/this/week/country/india/"] +
            namesByLanguage.map { "/films/popular/this/week/language/\($0)/" }
        for route in trendRoutes {
            guard let body = try? await html(route) else { trendFailures += 1; continue }
            var items = Self.posters(body)
            if items.isEmpty, let fragment = body.firstCapture(#"data-src="(/csi/films/films-browser-list/[^"]+)""#),
               let base = URL(string: "https://letterboxd.com"),
               let url = URL(string: entities(fragment), relativeTo: base)?.absoluteURL,
               let data = try? await http.data(.letterboxd, url: url) {
                items = Self.posters(String(decoding: data, as: UTF8.self))
            }
            if items.isEmpty { trendFailures += 1 }
            for (rank, entry) in items.prefix(35).enumerated() {
                guard let title = await resolve(entry, allowSearch: rank < 5) else { continue }
                result.titles.append(title)
                result.trends.append(Trend(title: title.id, source: "letterboxd" + route, date: now,
                                           strength: 1 / sqrt(1 + Double(rank) / 4)))
            }
        }
        if trendFailures > 0 { result.issues.append("Letterboxd trend pages unavailable: \(trendFailures)") }
        result.issues.append("Letterboxd matching identified \(twins.count) taste twins and read \(candidateMembers.keys.filter { followSet.contains($0) }.count) followed diaries")
        return result
    }
}
