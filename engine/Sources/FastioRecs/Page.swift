import Foundation

public struct RecommendationOutput: Codable, Sendable {
    public let ranked: [Recommendation]
    public let page: Page
    public let taste: TastePageData
    public let retention: RetentionMetrics
}

extension Page {
    /// Additional films are a projection of today's available artwork. Only
    /// the first title-art winner participates in weekly campaign retention.
    var campaignSpotlights: [Spotlight] { Self.campaignWinners(spotlights) }

    fileprivate static func campaignWinners(_ subjects: [Spotlight]) -> [Spotlight] {
        var hasFilm = false
        return subjects.filter { subject in
            guard subject.template == "film-title-art" else { return true }
            guard !hasFilm else { return false }
            hasFilm = true
            return true
        }
    }
}

extension Recommender {
    @concurrent public func page(_ snapshot: Snapshot, now: Date = .now, tuning: Tuning = Tuning(),
                                 priorHero: TitleID? = nil, currentHero: TitleID? = nil,
                                 savedSpotlights: [Page.Spotlight]? = nil,
                                 requiresPoster: Bool = false, excluding: Set<TitleID> = [],
                                 spotlightMetadata: [SpotlightMetadata] = [],
                                 artwork: (any RecommendationArtwork)? = nil) async -> Page {
        let job = Task(priority: .background) {
            buildPage(snapshot, now: now, tuning: tuning, priorHero: priorHero,
                      currentHero: currentHero, savedSpotlights: savedSpotlights,
                      requiresPoster: requiresPoster, excluding: excluding, spotlightMetadata: spotlightMetadata,
                      artwork: artwork)
        }
        return await withTaskCancellationHandler {
            await job.value
        } onCancel: { job.cancel() }
    }

    private struct CandidateRow {
        let template: String
        let label: String
        let titles: [Recommendation]
        let multiplier: Double
        let minimum: Int
        let subject: String?
    }

    private func buildPage(_ snapshot: Snapshot, now: Date, tuning: Tuning, priorHero: TitleID?,
                           currentHero: TitleID?, savedSpotlights: [Page.Spotlight]?, requiresPoster: Bool,
                           excluding: Set<TitleID>, spotlightMetadata: [SpotlightMetadata],
                           artwork: (any RecommendationArtwork)?) -> Page {
        let index = FeatureIndex(snapshot, now: now, tuning: tuning)
        let model = MultiTask.fit(snapshot, now: now, tuning: tuning)
        let ranked = rank(snapshot, now: now, tuning: tuning, limit: 400, allowUpcoming: true,
                          fitted: model, enforcePresentationCaps: false, prepared: index)
        func canDisplay(_ title: Title) -> Bool {
            !excluding.contains(title.id) && (!requiresPoster || title.poster.map { !$0.isEmpty } == true)
        }
        func seen(_ id: TitleID) -> Bool {
            index.taste.items[id]?.watched == true
        }
        let metadata = Dictionary(spotlightMetadata.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func spotlightDisplayable(_ title: Title) -> Bool {
            canDisplay(title) || (!excluding.contains(title.id) && metadata[title.id]?.poster?.isEmpty == false)
        }
        func cachedPoster(_ title: Title) -> Bool {
            spotlightDisplayable(title) && (artwork?.hasPoster(for: title, metadata: metadata[title.id]) ?? true)
        }
        func canFeature(_ subject: Page.Spotlight, _ title: Title) -> Bool {
            artwork?.hasSpotlight(subject, for: title, metadata: metadata[title.id], now: now) ?? true
        }
        let premium = premiumPick(in: index, canDisplay: cachedPoster)
        let nostalgia = ranked.filter {
            $0.era == .nostalgia && $0.lane != .event && !$0.known && !seen($0.title.id) &&
                cachedPoster($0.title) && $0.title.release.map { $0 <= now } == true
        }
        let displayable = ranked.filter {
            canDisplay($0.title) && index.periods[$0.title.id] != .nostalgia &&
                index.taste.items[$0.title.id]?.theatre != true
        }
        let presentation = displayable.filter { $0.lane != .event && !seen($0.title.id) }
        let live = presentation.filter { $0.title.release.map { $0 <= now } ?? $0.title.detailed }
        let future = presentation.filter { row in row.title.release.map { (0...115).contains(days($0, since: now)) } ?? false }
        let continueWatching = index.taste.items.values.filter {
            $0.started && $0.fraction > 0.04 && $0.fraction < 0.9 && !$0.rejected && !$0.snoozed &&
                !snapshot.controls.mutes($0.title) &&
                index.aversion($0.title) < FeatureIndex.aversionLimit
        }.sorted { ($0.activity ?? .distantPast, $0.title.id) > ($1.activity ?? .distantPast, $1.title.id) }
        var rows = [Page.Row]()
        if !continueWatching.isEmpty {
            let titles = Self.rowTitles(continueWatching.map(\.title), limit: 10)
            rows.append(Page.Row(template: "continue", label: "Continue Watching", titles: titles.map(\.id)))
        }
        var proposals = [CandidateRow]()
        func propose(_ template: String, _ label: String, _ titles: [Recommendation], priority: Double = 1,
                     minimum: Int = Self.minimumRowTitles, subject: String? = nil) {
            guard titles.count >= minimum,
                  Self.rowTitles(titles.map(\.title), limit: minimum, subject: subject).count == minimum else { return }
            proposals.append(CandidateRow(template: template, label: label, titles: titles, multiplier: priority,
                                          minimum: minimum, subject: subject))
        }

        let aboveFold = Set(ranked.prefix(30).map { $0.title.id })
        propose("top", "Top picks", live.filter {
            !$0.known && (index.canonicalReach[$0.title.id] == nil || aboveFold.contains($0.title.id))
        }, priority: 1.21, minimum: Self.maximumRowTitles)
        propose("current-era", "Right now", ranked.filter {
            $0.era == .current && !$0.known && cachedPoster($0.title)
        }, priority: 1.15)
        propose("nostalgia", "A little nostalgia", nostalgia, priority: 0.94)
        propose("fortnight", "New for you", displayable.filter { item in
            let dates = [item.title.release, item.title.digitalRelease].compactMap { $0 }
            return !seen(item.title.id) && dates.contains { abs(days(now, since: $0)) <= 14 } &&
                (!item.known || item.lane == .event)
        }, priority: 1.11)
        propose("upcoming", "Coming soon", future, priority: 0.91)
        propose("ready", "Ready instantly", live.filter { index.taste.items[$0.title.id]?.cached == true }, priority: 1.08)
        propose("comfort", "One more episode", live.filter { $0.lane == .comfort && $0.title.id.kind == .tv }, priority: 1.04)
        propose("big-screen", "Big screen night", live.filter { index.bigScreen($0.title) },
                priority: Taste.weekend(now) ? 1.09 : 0.88)
        let loveScores = live.compactMap { $0.probabilities[.highRating] }.sorted()
        let loveCutoff = loveScores.isEmpty ? 1 : max(0.22, loveScores[Int(Double(loveScores.count - 1) * 0.70)])
        let localLove = Dictionary(grouping: live, by: { $0.title.language }).compactMapValues { picks -> Double? in
            let scores = picks.compactMap { $0.probabilities[.highRating] }.sorted()
            guard scores.count >= 5 else { return nil }
            return max(0.30, scores[Int(Double(scores.count - 1) * 0.70)])
        }
        func qualifiesAsGem(_ pick: Recommendation) -> Bool {
            index.hiddenGem(pick, loveCutoff: localLove[pick.title.language] ?? max(0.30, loveCutoff))
        }
        var gems = live.filter(qualifiesAsGem)
        if gems.count < 12, !index.gemPopularity.isEmpty {
            let existing = Set(gems.map { $0.title.id })
            let recovered = rank(snapshot, now: now, tuning: tuning, limit: 28, allowRepeat: false,
                                 fitted: model, enforcePresentationCaps: false, scope: .hiddenGems, prepared: index)
            gems += recovered.filter {
                $0.era != .nostalgia && canDisplay($0.title) && !existing.contains($0.title.id) && qualifiesAsGem($0)
            }
        }
        propose("discovery", "Hidden gems", gems.sorted {
            let a = $0.score + index.taste.behavior.surprise(for: $0.title)
            let b = $1.score + index.taste.behavior.surprise(for: $1.title)
            return a == b ? $0.title.id < $1.title.id : a > b
        }, priority: 1.01)
        propose("repeat", "Worth another watch", displayable.filter { $0.lane != .event && isRewatch($0.title.id, in: index) &&
                    ($0.title.release.map { $0 <= now } ?? $0.title.detailed) },
                priority: 1.11)

        let languages = index.taste.languages.sorted { ($0.value, $0.key) > ($1.value, $1.key) }.filter { $0.value > 0.25 }.prefix(6)
        for (language, _) in languages {
            let name = languageName(language)
            propose("language-new", "New in \(name)", live.filter { item in
                item.title.language == language && [item.title.release, item.title.digitalRelease].compactMap { $0 }
                    .contains { (0...60).contains(days(now, since: $0)) }
            }, priority: 1.06)
            propose("language-upcoming", "Coming soon in \(name)", future.filter { $0.title.language == language },
                    priority: 0.93)
        }
        var people = Set<String>()
        let editorial = index.editorial
        let credits = index.taste.people.keys.sorted {
            let a = editorial?.people[$0.affinityKey] ?? 0
            let b = editorial?.people[$1.affinityKey] ?? 0
            return a == b ? ($0.key, $0.role.rawValue, $0.billing, $0.name) <
                ($1.key, $1.role.rawValue, $1.billing, $1.name) : a > b
        }
        for credit in credits {
            let affinity = editorial?.people[credit.affinityKey] ?? 0
            guard affinity > 0.08, index.taste.positiveCredits[credit.affinityKey, default: 0] >= 2 else { continue }
            let works = live.filter { pick in
                let title = pick.title
                guard title.credits.contains(where: { $0.affinityKey == credit.affinityKey }) else { return false }
                if credit.role == .banner {
                    return title.language != index.largestMarket && editorial?.supportsBanner(credit, title: title) == true &&
                        pick.probabilities[.highRating, default: 0] >= loveCutoff
                }
                return title.id.kind == .movie || editorial?.matchesSeries(title, credit: credit) == true
            }
            if credit.role == .banner {
                for (language, local) in Dictionary(grouping: works, by: { $0.title.language }).sorted(by: { $0.key < $1.key }) {
                    propose("banner", "From \(credit.name) · \(languageName(language))", local, priority: 0.95)
                }
            } else if Self.rowTitles(works.map(\.title), limit: Self.maximumRowTitles,
                                     subject: credit.key).count >= Self.minimumRowTitles,
                      people.insert(credit.key).inserted {
                propose("person", "From \(credit.name)", works,
                        priority: 0.98 + min(0.18, affinity * 0.20), subject: credit.key)
            }
        }
        if let last = index.taste.lastFinished, !snapshot.controls.mutes(last) {
            let adjacent = Set(snapshot.communities.filter { $0.anchor == last.id && ($0.observed.map { $0 <= now } ?? true) }.flatMap(\.titles))
            propose("after", "After \(last.name)", live.filter {
                adjacent.contains($0.title.id) || contentSimilarity(last, $0.title) >= 0.38
            }, priority: 1.12)
        }
        let slots = editorial?.slots(taste: index.taste, now: now, shrinkage: tuning.shrinkage) ?? []
        for (label, group) in Dictionary(grouping: slots, by: \.label).sorted(by: { $0.key < $1.key }) {
            let matches = live.filter { pick in group.contains { $0.matches(pick.title) } }
            propose("cluster", "More \(label)", matches,
                    priority: 0.95 + min(0.12, 0.2 * (group.map(\.affinity).max() ?? 0)))
        }
        for item in index.taste.items.values.sorted(by: { $0.title.id < $1.title.id }) where item.title.id.kind == .tv {
            guard let watched = item.season, let upcoming = item.title.nextSeason, watched < upcoming,
                  !snapshot.controls.mutes(item.title), !item.rejected, !item.snoozed,
                  item.score > 0.2, item.comfort > 0.30, index.aversion(item.title) < FeatureIndex.aversionLimit,
                  item.title.nextEpisode.map({ abs(days(now, since: $0)) <= 90 }) == true else { continue }
            if rows.count < 3 {
                rows.append(Page.Row(template: "next-season", label: "Next season of \(item.title.name)", titles: [item.title.id]))
            }
        }

        let stats = ThompsonStats(events: snapshot.events, now: now)
        var generator = RandomSequence(seed: UInt64(max(1, now.timeIntervalSince1970 / 86_400)))
        let progressRows = rows.count
        let progressTitles = Set(rows.flatMap(\.titles))
        var picked = progressTitles
        var exposures = [String: Int]()
        var templates = [String: Int]()
        var rowMinimums = [Int]()
        let maxRows = 12
        while rows.count < maxRows && !proposals.isEmpty {
            var winner: (index: Int, titles: [Recommendation], score: Double)?
            let hasTop = proposals.contains { $0.template == "top" && $0.titles.contains { !picked.contains($0.title.id) } }
            for (position, row) in proposals.enumerated() {
                if hasTop && row.template != "top" { continue }
                if row.template == "banner" && templates["banner", default: 0] >= 1 { continue }
                if row.template == "person" && templates["person", default: 0] >= 3 { continue }
                let available = row.titles.filter { !picked.contains($0.title.id) }
                let selected = Set(Self.rowTitles(available.map(\.title), limit: Self.maximumRowTitles,
                                                  subject: row.subject).map(\.id))
                let unique = available.filter { selected.contains($0.title.id) }
                guard unique.count >= row.minimum,
                      Double(unique.count) / Double(min(Self.maximumRowTitles, row.titles.count)) >= 0.35 else { continue }
                let finish = mean(unique.map { $0.probabilities[.finish, default: 0] })
                let high = mean(unique.map { $0.probabilities[.highRating, default: 0] })
                let regret = mean(unique.map { $0.probabilities[.abandon, default: 0] + $0.probabilities[.notInterested, default: 0] })
                let clusterSet = Set(unique.map(\.cluster))
                let coverage = mean(clusterSet.sorted().map { 1 / sqrt(1 + Double(exposures[$0, default: 0])) })
                let freshness = mean(unique.map { candidate in
                    let date = candidate.title.digitalRelease ?? candidate.title.release ?? .distantPast
                    return exp(-abs(days(now, since: date)) / 90)
                })
                let score = row.multiplier * (finish + 0.6 * high - 1.20 * regret + 0.24)
                    * (0.85 + 0.18 * freshness) * (0.75 + 0.25 * coverage)
                    + 0.12 * stats.draw(row.template, using: &generator)
                if winner.map({ score > $0.score }) ?? true { winner = (position, Array(unique), score) }
            }
            guard let winner else { break }
            let row = proposals.remove(at: winner.index)
            templates[row.template, default: 0] += 1
            let titles = winner.titles.map { $0.title.id }
            rows.append(Page.Row(template: row.template, label: row.label, titles: titles))
            rowMinimums.append(row.minimum)
            picked.formUnion(titles)
            for group in Set(winner.titles.map(\.cluster)) { exposures[group, default: 0] += 1 }
        }

        func hasFilmArt(_ title: Title) -> Bool {
            title.id.kind == .movie && !title.anime &&
                (title.logo?.isEmpty == false || metadata[title.id]?.logo?.isEmpty == false)
        }
        let hasAnimeTaste = index.taste.items.values.contains {
            $0.title.anime && $0.score > 0 && !$0.rejected && !$0.snoozed && !$0.eventOnly
        }
        let existing = Page.campaignWinners(savedSpotlights ?? []).filter { spotlight in
            guard let title = snapshot.titles[spotlight.title], spotlightDisplayable(title), index.supportsFormat(title),
                  index.periods[title.id] != .nostalgia,
                  eligible(title, in: index, allowUpcoming: true, allowRepeat: false),
                  index.aversion(title) < FeatureIndex.aversionLimit else { return false }
            let features = index.features(title)
            guard !features.known, index.passed(title, features), canFeature(spotlight, title) else { return false }
            switch spotlight.template {
            case "anime-of-the-week":
                return hasAnimeTaste && title.anime && (editorial?.animeFit(title) ?? 0) > 0 &&
                    title.release.map { $0 <= now } == true
            case "big-screen-night": return index.bigScreen(title) && (!requiresPoster || hasFilmArt(title))
            case "new-in-language", "coming-soon", "film-title-art": return hasFilmArt(title)
            // Standalone callers can still read a saved legacy subject, but
            // no new person treatment is generated or sent to Home.
            case "from-person": return !requiresPoster
            default: return false
            }
        }
        let occupiedTemplates = Set(existing.map(\.template))
        var spotlightLive = ranked.filter { pick in
            pick.lane != .event && !pick.known && pick.era != .nostalgia && !seen(pick.title.id) &&
                spotlightDisplayable(pick.title) && (pick.title.release.map { $0 <= now } ?? pick.title.detailed)
        }
        let displayed = Set(spotlightLive.map { $0.title.id })
        for id in index.animeTrend.keys.sorted() where hasAnimeTaste && !displayed.contains(id) {
            guard let title = snapshot.titles[id], spotlightDisplayable(title), index.periods[id] != .nostalgia,
                  title.release.map({ $0 <= now }) == true,
                  eligible(title, in: index, allowUpcoming: false, allowRepeat: false) else { continue }
            let feature = index.features(title)
            guard index.supportsFormat(title), index.passed(title, feature),
                  index.aversion(title) < FeatureIndex.aversionLimit else { continue }
            spotlightLive.append(Recommendation(title: title, lane: .love, score: 0, probabilities: [:],
                cluster: feature.cluster, thread: feature.thread, known: feature.known, propensity: 1))
        }
        let generated = spotlights(live: spotlightLive, future: future, index: index, retained: existing,
                                   requiresArtwork: requiresPoster, hasAnimeTaste: hasAnimeTaste,
                                   collectFilms: artwork != nil,
                                   hasFilmArt: hasFilmArt, canFeature: canFeature)
        let episode = episodeSpotlight(in: index, metadata: metadata, canDisplay: spotlightDisplayable, canFeature: canFeature)
        var subjects = [episode].compactMap { $0 } + existing + generated.winners.filter { !occupiedTemplates.contains($0.template) }
        let spotlightTitles = Set(subjects.map(\.title))
        let evening = Taste.weekend(now) && (17...23).contains(Calendar.current.component(.hour, from: now))
        func timely(_ pick: Recommendation) -> Bool {
            let item = index.taste.items[pick.title.id]
            let recent = [pick.title.release, pick.title.digitalRelease, item?.cacheArrival, item?.premiumArrival]
                .compactMap { $0 }.contains { (0...14).contains(days(now, since: $0)) }
            return recent || item?.premium == true && item?.cached == true
        }
        func heroPriority(_ row: Recommendation) -> Double {
            let premium = index.taste.items[row.title.id]?.premium == true && (row.title.runtime ?? 0) >= 120
            return row.score + (evening && premium ? 0.35 : 0)
        }
        func selectHero(excluding occupied: Set<TitleID>) -> TitleID? {
            let qualified = live.filter { pick in
                guard !occupied.contains(pick.title.id) else { return false }
                guard index.canonicalReach[pick.title.id] == nil || aboveFold.contains(pick.title.id) else { return false }
                return pick.probabilities[.finish, default: 0] >= 0.24 &&
                    index.quality(pick.title) >= max(6.8, index.qualityFloor(pick.title) + 0.2) && timely(pick)
            }
            let rankedFallback = live.filter {
                !occupied.contains($0.title.id) && index.quality($0.title) >= index.qualityFloor($0.title) &&
                    (index.canonicalReach[$0.title.id] == nil || aboveFold.contains($0.title.id))
            }
            let timelyFallback = rankedFallback.filter { !$0.known && timely($0) &&
                ($0.thread != nil || $0.probabilities[.highRating, default: 0] >= loveCutoff) }
            let primary = if !qualified.isEmpty { qualified }
                else if !timelyFallback.isEmpty { timelyFallback }
                else { rankedFallback }
            let heroCandidates = primary.filter { $0.title.id != priorHero }.sorted {
                let a = heroPriority($0), b = heroPriority($1)
                return a == b ? $0.title.id < $1.title.id : a > b
            }
            let best = heroCandidates.first
            let nearBest = heroCandidates.prefix(3).filter { heroPriority($0) >= (best.map(heroPriority) ?? 0) - 0.10 }
            if let currentHero, primary.contains(where: { $0.title.id == currentHero }) { return currentHero }
            if !nearBest.isEmpty { return nearBest[Int(generator.next() % UInt64(nearBest.count))].title.id }
            if let alternate = rankedFallback.first(where: { $0.title.id != priorHero }) { return alternate.title.id }
            if let first = primary.first { return first.title.id }
            return snapshot.titles.values.lazy.filter { title in
                canDisplay(title) && !occupied.contains(title.id) && index.periods[title.id] != .nostalgia &&
                    eligible(title, in: index, allowUpcoming: false, allowRepeat: false) &&
                    index.canonicalReach[title.id] == nil && index.supportsFormat(title) &&
                    index.aversion(title) < FeatureIndex.aversionLimit &&
                    index.quality(title) >= index.qualityFloor(title) &&
                    index.passed(title, index.features(title))
            }.max {
                let a = ($0.id != priorHero, index.quality($0), $0.id)
                let b = ($1.id != priorHero, index.quality($1), $1.id)
                return (a.0 ? 1 : 0, a.1, a.2) < (b.0 ? 1 : 0, b.1, b.2)
            }?.id
        }

        var hero = selectHero(excluding: picked.union(spotlightTitles))
        // Give the hero its own slot. Prefer taking it from a row that can
        // spare a card, then from the lowest-priority shelf.
        if hero == nil {
            let movable = rows.indices.dropFirst(progressRows).reversed()
            for preserveRow in [true, false] {
                for position in movable {
                    let row = rows[position]
                    let minimum = rowMinimums[position - progressRows]
                    guard (row.titles.count > minimum) == preserveRow else { continue }
                    let occupied = picked.subtracting(row.titles).union(spotlightTitles)
                    guard let spare = selectHero(excluding: occupied) else { continue }
                    hero = spare
                    if preserveRow {
                        rows[position] = Page.Row(template: row.template, label: row.label,
                                                  titles: row.titles.filter { $0 != spare })
                    } else {
                        rows.remove(at: position)
                    }
                    break
                }
                if hero != nil { break }
            }
        }
        var presented = Set(rows.flatMap(\.titles)).union(spotlightTitles).union([hero].compactMap { $0 })
        // The hero may have reclaimed a card or an entire shelf. Only now is
        // it safe to spend the remaining places, without displacing either.
        if let artwork, subjects.count < Self.maximumSpotlights, !generated.remainingFilms.isEmpty {
            let released = Set(live.map { $0.title.id })
            for id in generated.remainingFilms {
                guard !Task.isCancelled, subjects.count < Self.maximumSpotlights else { break }
                guard !presented.contains(id), premium?.title != id, released.contains(id),
                      let title = snapshot.titles[id],
                      eligible(title, in: index, allowUpcoming: false, allowRepeat: false) else { continue }
                let subject = Page.Spotlight(template: "film-title-art", title: id, subject: title.name)
                guard artwork.hasSpotlight(subject, for: title, metadata: metadata[id], now: now) else { continue }
                subjects.append(subject)
                presented.insert(id)
            }
        }
        let periods = index.periods.filter { presented.contains($0.key) }
        return Page(hero: hero, rows: rows, spotlights: subjects, premium: premium, periods: periods.isEmpty ? nil : periods)
    }

    /// Home renders each row as a full-width rail: 10 is the fewest that fills it, 20 the most worth scrolling.
    public static let minimumRowTitles = 10
    public static let maximumRowTitles = 20
    private static let maximumSpotlights = 12

    static func rowTitles(_ titles: [Title], limit: Int, subject: String? = nil) -> [Title] {
        var selected = [Title]()
        var includedFranchise = false
        var peopleCounts = [String: Int]()
        for title in titles {
            guard selected.count < limit else { break }
            let installment = !title.franchiseKeys.isEmpty || title.predecessor != nil || title.sequelHint
            let people = title.diversityPeople.filter { $0 != subject }
            guard !(installment && includedFranchise),
                  !people.contains(where: { peopleCounts[$0, default: 0] >= 2 }) else { continue }
            selected.append(title)
            for person in people { peopleCounts[person, default: 0] += 1 }
            includedFranchise = includedFranchise || installment
        }
        return selected
    }

    private func spotlights(live: [Recommendation], future: [Recommendation], index: FeatureIndex,
                            retained: [Page.Spotlight], requiresArtwork: Bool, hasAnimeTaste: Bool,
                            collectFilms: Bool, hasFilmArt: (Title) -> Bool,
                            canFeature: (Page.Spotlight, Title) -> Bool)
        -> (winners: [Page.Spotlight], remainingFilms: [TitleID]) {
        var subjects = [Page.Spotlight]()
        var remainingFilms = [TitleID]()
        var used = Set(retained.map(\.title))
        let occupied = Set(retained.map(\.template))
        func choose(_ kind: String, from entries: [(Title, Double)]) {
            let sorted = entries.sorted { a, b in a.1 == b.1 ? a.0.id < b.0.id : a.1 > b.1 }
            // Reuse the exact campaign fit, quality, score and tie-breaks.
            // A retained winner already passed its own artwork check.
            let keepRest = collectFilms && kind == "film-title-art"
            if keepRest && occupied.contains(kind) {
                remainingFilms = sorted.map { $0.0.id }
                return
            }
            for (position, entry) in sorted.enumerated() {
                let title = entry.0
                let subject = Page.Spotlight(template: kind, title: title.id, subject: title.name)
                guard canFeature(subject, title) else { continue }
                used.insert(title.id)
                subjects.append(subject)
                if keepRest { remainingFilms = sorted.dropFirst(position + 1).map { $0.0.id } }
                return
            }
        }
        func pick(_ kind: String, from entries: [Recommendation], score: (Recommendation) -> Double) {
            guard !occupied.contains(kind) || (collectFilms && kind == "film-title-art") else { return }
            let candidates = entries.filter {
                !used.contains($0.title.id) && !$0.known && $0.lane != .event && $0.title.quality >= index.qualityFloor($0.title)
            }.compactMap { entry -> (Title, Double)? in
                let fit = index.features(entry.title)
                guard fit.personal >= 0.30 || fit.person >= 0.24 || fit.registerFit >= 0.6 else { return nil }
                let personal = fit.personal + 0.65 * fit.person + 0.55 * fit.registerFit
                let timing = 0.15 + score(entry)
                let twins = 0.55 + index.twinTrend[entry.title.id, default: 0]
                return (entry.title, personal * personal * timing * twins)
            }
            choose(kind, from: candidates)
        }
        if hasAnimeTaste && !occupied.contains("anime-of-the-week") {
            let anime = live.compactMap { entry -> (Title, Double)? in
                let title = entry.title
                let trend = index.animeTrend[title.id, default: 0]
                guard title.anime, trend > 0, !entry.known, entry.lane != .event, !used.contains(title.id),
                      index.quality(title) >= index.qualityFloor(title),
                      let register = index.editorial?.animeFit(title), register > 0 else { return nil }
                let trendWeight = 0.35 + min(1, trend)
                let twins = 1 + min(1, index.twinTrend[title.id, default: 0])
                return (title, register * register * trendWeight * twins)
            }
            choose("anime-of-the-week", from: anime)
        }
        let films = live.filter { $0.title.id.kind == .movie && !$0.title.anime && (!requiresArtwork || hasFilmArt($0.title)) }
        let new = films.filter { candidate in
            candidate.title.release.map { (0...30).contains(days(index.now, since: $0)) } == true
                && index.taste.languages[candidate.title.language, default: 0] > 0.2
        }
        func momentum(_ pick: Recommendation) -> Double {
            index.features(pick.title).moment + min(1, index.trend[pick.title.id, default: 0])
        }
        pick("new-in-language", from: new, score: momentum)
        pick("big-screen-night", from: films.filter { index.bigScreen($0.title) }, score: momentum)
        pick("film-title-art", from: films.filter { hasFilmArt($0.title) }, score: { $0.score })
        pick("coming-soon", from: future.filter { hasFilmArt($0.title) }, score: momentum)
        return (subjects, remainingFilms)
    }
}

public actor RecommendationEngine {
    private let store: RecsStore
    private let profile: String
    private var playing = false
    private var refresh: Task<RecommendationOutput?, Error>?

    public init(store: RecsStore, profile: String) {
        self.store = store
        self.profile = profile
    }

    public func setPlaybackActive(_ active: Bool) {
        playing = active
        if active { refresh?.cancel() }
    }

    public func feedback(_ action: Feedback, title: TitleID, at date: Date = .now, id: String = UUID().uuidString,
                         impression: String? = nil, session: String? = nil) async throws {
        var event = Event(key: id, profile: profile, title: title, date: date, source: .app, signal: action.signal)
        event.impression = impression
        event.session = session
        try await store.record([event])
    }

    public func run(now: Date = .now, weeklyTune: Bool = false, limit: Int = 30,
                    requiresPoster: Bool = false, excluding: Set<TitleID> = [],
                    spotlightMetadata: [SpotlightMetadata] = [],
                    artwork: (any RecommendationArtwork)? = nil) async throws -> RecommendationOutput? {
        guard !playing else { return nil }
        if let refresh { return try await refresh.value }
        let store = self.store
        let profile = self.profile
        let task = Task(priority: .background) {
            try await Self.compute(store: store, profile: profile, now: now, weeklyTune: weeklyTune, limit: limit,
                                   requiresPoster: requiresPoster, excluding: excluding, spotlightMetadata: spotlightMetadata,
                                   artwork: artwork)
        }
        refresh = task
        defer { refresh = nil }
        return try await task.value
    }

    @concurrent private static func compute(store: RecsStore, profile: String, now: Date, weeklyTune: Bool,
                                           limit: Int, requiresPoster: Bool, excluding: Set<TitleID>,
                                           spotlightMetadata: [SpotlightMetadata],
                                           artwork: (any RecommendationArtwork)?) async throws -> RecommendationOutput? {
        let recommender = Recommender()
        let tuning = try await store.configuration(profile: profile) ?? Tuning()
        let week = Self.week(now)
        let previousDay = now.addingTimeInterval(-86_400).formatted(.iso8601.year().month().day())
        let currentDay = now.formatted(.iso8601.year().month().day())
        let saved = try await store.spotlights(profile: profile, week: week + "-v3")
        let hero = try await store.hero(profile: profile, day: previousDay)
        let currentHero = try await store.hero(profile: profile, day: currentDay)
        var chosen = tuning
        if weeklyTune, try await store.lastTunedWeek(profile: profile) != week {
            let catalogue = try await store.metricV2Snapshot(profile: profile)
            chosen = recommender.metricV2Tuning(catalogue, from: tuning, now: now).chosen
            try Task.checkCancellation()
            try await store.save(configuration: chosen, profile: profile, week: week)
        }
        let snapshot = try await store.recommendationSnapshot(profile: profile, now: now)
        let ranked = await recommender.recommend(snapshot, now: now, tuning: chosen, limit: limit)
        try Task.checkCancellation()
        let page = await recommender.page(snapshot, now: now, tuning: chosen, priorHero: hero, currentHero: currentHero,
                                          savedSpotlights: saved, requiresPoster: requiresPoster, excluding: excluding,
                                          spotlightMetadata: spotlightMetadata, artwork: artwork)
        let taste = await recommender.tastePage(snapshot, now: now, tuning: chosen)
        try Task.checkCancellation()
        try await store.recordPage(page, profile: profile, week: week + "-v3", day: currentDay)
        return RecommendationOutput(ranked: ranked, page: page, taste: taste,
            retention: RetentionMetrics(events: snapshot.events, until: now))
    }

    private static func week(_ date: Date) -> String {
        let calendar = Calendar(identifier: .iso8601)
        return "\(calendar.component(.yearForWeekOfYear, from: date))-W\(calendar.component(.weekOfYear, from: date))"
    }
}

public enum Feedback: String, Codable, Sendable {
    case moreLikeThis, notNow, notForMe, alreadySeen

    var signal: Signal {
        switch self {
        case .moreLikeThis: .moreLikeThis
        case .notNow: .notNow
        case .notForMe: .notInterested
        case .alreadySeen: .alreadySeen
        }
    }
}
