import Foundation

/// A dated diary visit and a currently playable premium home copy are two
/// independent facts. Neither a download intention nor a digital date is proof.
struct TheatreVisit {
    static let observationLifetime: TimeInterval = 2 * 86_400
    static let arrivalWindow: TimeInterval = 30 * 86_400

    let premiumUntil: Date?

    /// Input is the profile's chronological, as-of event stream from Taste.
    init?(title: Title, events: [Event], now: Date) {
        guard title.id.kind == .movie,
              let opening = title.theatricalIndia ?? Self.preciseRelease(title), opening <= now,
              let diary = events.last(where: {
                  $0.title == title.id && $0.date <= now && $0.source == .letterboxd &&
                      ($0.signal == .finish || $0.signal == .rewatch)
              }), (-3...18).contains(days(diary.date, since: opening)),
              !events.contains(where: { event in
                  guard event.title == title.id, event.profile == diary.profile, event.date <= now else { return false }
                  if event.signal == .alreadySeen { return true }
                  guard [.app, .history, .supabase, .stats, .trakt, .simkl].contains(event.source) else { return false }
                  return [.start, .progress, .finish, .rewatch, .watchTime, .seek, .abandon, .sessionEnd].contains(event.signal)
              }) else { return nil }
        // Bound the lifetime of the proof and of the release separately.
        // Rechecking the same available copy must not make it "new" forever.
        var first: Date?
        var latest: Date?
        var deniedAt: Date?
        for event in events where event.title == title.id && event.profile == diary.profile &&
            event.date <= now && event.signal == .availability &&
            (event.source == .app || event.source == .torbox) {
            guard event.cached == true, event.premium == true, event.date != deniedAt else {
                first = nil
                latest = nil
                deniedAt = event.date
                continue
            }
            first = first ?? event.date
            latest = event.date
        }
        // An observation from before the announced digital release can't
        // become proof merely because the wall clock passed that date.
        if let first, let latest, first > diary.date, first >= opening,
           title.digitalRelease.map({ $0 <= latest }) ?? true {
            let expiry = min(first.addingTimeInterval(Self.arrivalWindow),
                             latest.addingTimeInterval(Self.observationLifetime))
            premiumUntil = now < expiry ? expiry : nil
        } else {
            premiumUntil = nil
        }
    }

    private static func preciseRelease(_ title: Title) -> Date? {
        guard title.releaseIsYearOnly != true, let release = title.release else { return nil }
        // Legacy Letterboxd rows predate the precision flag. For an unenriched
        // January 1 placeholder, wait for the title's real release metadata.
        if title.releaseIsYearOnly == nil, !title.detailed, title.marketObservedAt == nil {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .gmt
            let date = calendar.dateComponents([.month, .day], from: release)
            if date.month == 1 && date.day == 1 { return nil }
        }
        return release
    }
}

extension Recommender {
    /// Keep a rare, verified arrival out of Top picks and the ordinary repeat
    /// shelf. A single release does not need nine unrelated titles beside it.
    func premiumPick(in index: FeatureIndex, canDisplay: (Title) -> Bool) -> Page.PremiumPick? {
        let candidates = index.taste.items.values.compactMap { item -> Page.PremiumPick? in
            let title = item.title
            guard let until = item.premiumUntil, until > index.now, canDisplay(title),
                  isRewatch(title.id, in: index), index.supportsFormat(title),
                  index.aversion(title) < FeatureIndex.aversionLimit,
                  index.passed(title, index.features(title)) else { return nil }
            return Page.PremiumPick(title: title.id, until: until)
        }
        return candidates.max {
            $0.until == $1.until ? $0.title > $1.title : $0.until < $1.until
        }
    }
}
