import Foundation

/// Era is a presentation and timing signal, independent of the satisfaction
/// lanes. Keep old matches identifiable all the way through page generation.
extension TastePeriod {
    private struct Sample {
        let signature: ContentSignature
        let period: TastePeriod
    }

    static func matches(taste: Taste, titles: [TitleID: Title], now: Date) -> [TitleID: TastePeriod] {
        guard !taste.behavior.era.isEmpty else { return [:] }
        var groups = [String: [Sample]]()
        var included = Set<TitleID>()
        var counts = [TastePeriod: Int]()
        for era in taste.behavior.era {
            let period: TastePeriod = era.current ? .current : .nostalgia
            guard counts[period, default: 0] < 8,
                  !taste.controls.mutedGroups.contains(era.label) else { continue }
            let seeds = era.examples.compactMap { id -> Title? in
                guard let item = taste.items[id], !included.contains(id), item.finished,
                      !item.eventOnly, !item.rejected, !item.snoozed, item.score > 0,
                      !item.title.language.isEmpty, !item.title.genres.isEmpty,
                      !item.title.credits.contains(where: {
                          $0.role != .banner && taste.controls.mutedPeople.contains($0.id)
                      }) else { return nil }
                if let rating = taste.grouped[id]?.last(where: { $0.signal == .rating }), rating.value < 3 { return nil }
                return item.title
            }
            // A single binge is an era. A film phase needs several independent
            // positive examples, even if the profile finished four films.
            guard let first = seeds.first, first.id.kind == .tv || seeds.count >= 2 else { continue }
            counts[period, default: 0] += 1
            for seed in seeds {
                included.insert(seed.id)
                groups[seed.language, default: []].append(Sample(signature: ContentSignature(seed), period: period))
            }
        }
        guard !groups.isEmpty else { return [:] }
        var matches = [TitleID: TastePeriod]()
        for title in titles.values {
            guard let samples = groups[title.language], !title.genres.isEmpty,
                  taste.items[title.id]?.known != true, title.release.map({ $0 <= now }) == true else { continue }
            let candidate = ContentSignature(title)
            var best: (period: TastePeriod, score: Double)?
            for sample in samples {
                let seed = sample.signature
                guard seed.kind == candidate.kind, seed.anime == candidate.anime,
                      !seed.genres.isDisjoint(with: candidate.genres) else { continue }
                let score = seed.similarity(to: candidate)
                // Single-genre matches without keywords reach 0.52. When both
                // sides have tags, require a shared one or strong embedding fit.
                guard score >= 0.48, seed.keywords.isEmpty || candidate.keywords.isEmpty ||
                    !seed.keywords.isDisjoint(with: candidate.keywords) || score >= 0.64 else { continue }
                if let best, best.score >= score { continue }
                best = (sample.period, score)
            }
            // Eras and their samples are newest first, so ties favour a return
            // to the current phase instead of preserving a stale association.
            matches[title.id] = best?.period
        }
        return matches
    }
}
