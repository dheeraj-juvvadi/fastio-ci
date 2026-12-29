import Foundation

struct IPTVProgramme: Hashable, Sendable {
    let title: String
    let start: Date
    let stop: Date
}

struct IPTVGuide: Sendable {
    /// Keyed by channel id. The dictionary lives in a class whose storage is
    /// retired off the main thread, like `IPTVChannelIndex`.
    var schedules: [String: Schedule] { storage.schedules }
    var lastStop: Date? { storage.lastStop }
    private let storage: Storage

    init() { storage = .empty }
    init(schedules: [String: Schedule]) { storage = schedules.isEmpty ? .empty : Storage(schedules) }

    private final class Storage: Sendable {
        static let empty = Storage([:])
        let schedules: [String: Schedule]
        let lastStop: Date?
        init(_ schedules: [String: Schedule]) {
            self.schedules = schedules
            lastStop = schedules.values.lazy.compactMap(\.lastStop).max()
        }
        deinit { if !schedules.isEmpty { IPTVRetirement.retire(schedules) } }
    }

    final class Schedule: Sendable {
        let programmes: [IPTVProgramme]
        private let latestStops: [Date]?
        var lastStop: Date? { latestStops?.last ?? programmes.last?.stop }

        init(_ programmes: [IPTVProgramme]) {
            // XMLTV generally supplies both starts and stops in order. Keep
            // that array directly and use its stop column for binary search.
            let needsSort = programmes.indices.dropFirst().contains {
                programmes[$0].start < programmes[$0 - 1].start
            }
            let ordered = needsSort ? programmes.sorted { $0.start < $1.start } : programmes
            self.programmes = ordered
            guard ordered.indices.dropFirst().contains(where: { ordered[$0].stop < ordered[$0 - 1].stop }) else {
                latestStops = nil
                return
            }
            // A nested programme may finish before a preceding programme.
            // Only these schedules need a separate prefix maximum.
            var latest = ordered.first?.stop ?? .distantPast
            latestStops = ordered.map {
                latest = max(latest, $0.stop)
                return latest
            }
        }

        private func firstEnding(after date: Date) -> Int {
            if let latestStops { return partitionPoint { latestStops[$0] > date } }
            return partitionPoint { programmes[$0].stop > date }
        }

        func current(at date: Date) -> IPTVProgramme? {
            let index = firstEnding(after: date)
            guard index < programmes.count, programmes[index].start <= date else { return nil }
            return programmes[index]
        }

        /// Programmes that overlap `start..<end`, in start order.
        func programmes(from start: Date, to end: Date) -> [IPTVProgramme] {
            guard start < end else { return [] }
            let first = firstEnding(after: start)
            let last = partitionPoint { programmes[$0].start >= end }
            guard first < last else { return [] }
            return programmes[first..<last].filter { $0.stop > start }
        }

        func listings(at date: Date) -> (now: IPTVProgramme?, next: IPTVProgramme?) {
            let current = current(at: date)
            let nextStart = current?.stop ?? date
            let index = partitionPoint { programmes[$0].start >= nextStart }
            return (current, index < programmes.count ? programmes[index] : nil)
        }

        private func partitionPoint(_ matches: (Int) -> Bool) -> Int {
            var low = 0
            var high = programmes.count
            while low < high {
                let mid = low + (high - low) / 2
                if matches(mid) { high = mid } else { low = mid + 1 }
            }
            return low
        }
    }

    func schedule(for channel: IPTVChannel) -> Schedule? { schedules[channel.id] }

    func listings(for channel: IPTVChannel, at date: Date) -> (now: IPTVProgramme?, next: IPTVProgramme?) {
        schedule(for: channel)?.listings(at: date) ?? (nil, nil)
    }

    func matches(_ other: Self) -> Bool {
        schedules.count == other.schedules.count && schedules.allSatisfy { id, schedule in
            guard let otherSchedule = other.schedules[id] else { return false }
            return schedule === otherSchedule || schedule.programmes == otherSchedule.programmes
        }
    }

    static func read(_ data: Data, channels: [IPTVChannel], now: Date = Date()) throws -> IPTVGuide {
        let delegate = XMLTVReader(channels: channels, now: now)
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = delegate
        guard parser.parse(), delegate.hasTV else { try Task.checkCancellation(); throw IPTVError.response }
        try Task.checkCancellation()
        delegate.finishParsing()
        // Simulcasts and variants often list exactly the same programmes under
        // different guide IDs. Intern whole schedules only for this feed.
        // Equality checks every title, start and stop before sharing storage.
        var shared: [[IPTVProgramme]: Schedule] = [:]
        var schedules: [String: Schedule] = [:]
        schedules.reserveCapacity(delegate.programmes.count)
        for (id, programmes) in delegate.programmes {
            try Task.checkCancellation()
            if let existing = shared[programmes] {
                schedules[id] = existing
            } else {
                let schedule = Schedule(programmes)
                schedules[id] = schedule
                if shared.count >= 512 { shared.removeAll(keepingCapacity: true) }
                shared[programmes] = schedule
            }
        }
        shared.removeAll()
        delegate.programmes.removeAll()
        var matched: [String: Schedule] = [:]
        matched.reserveCapacity(min(channels.count, schedules.count))
        for channel in channels {
            try Task.checkCancellation()
            let key = XMLTVReader.normalized(channel.guideID)
            let schedule = schedules[key] ?? delegate.alias(for: channel.name).flatMap { schedules[$0] }
            if let schedule { matched[channel.id] = schedule }
        }
        return IPTVGuide(schedules: matched)
    }
}

private final class XMLTVReader: NSObject, XMLParserDelegate {
    private let earliest: Date
    private let latest: Date
    private let dates = DateFormatter()
    private enum Alias { case unmatched, channel(String), ambiguous }
    private var keys = Set<String>()
    private var names: [String: Alias] = [:]
    private var hasAliases = false
    private var timestamps: [String: Date] = [:]
    var programmes: [String: [IPTVProgramme]] = [:]
    var hasTV = false
    private var elementChannel: String?
    private var slot: (channel: String, start: Date, stop: Date)?
    private var collecting: String?
    private var text = ""
    private var title = ""

    static func normalized(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    init(channels: [IPTVChannel], now: Date) {
        earliest = now.addingTimeInterval(-3 * 3600)
        latest = now.addingTimeInterval(48 * 3600)
        super.init()
        // Each normalized name and guide ID lives in one lookup. Matched
        // display names update the existing entry rather than copying it.
        for channel in channels {
            let key = Self.normalized(channel.guideID)
            if !key.isEmpty { keys.insert(key) }
            names[Self.normalized(channel.name)] = .unmatched
        }
        dates.locale = Locale(identifier: "en_US_POSIX")
        dates.timeZone = TimeZone(secondsFromGMT: 0)
        dates.dateFormat = "yyyyMMddHHmmss Z"
    }

    func alias(for channelName: String) -> String? {
        guard hasAliases, case .channel(let id)? = names[Self.normalized(channelName)] else { return nil }
        return id
    }

    /// Release parser-only lookups before allocating the output schedules.
    /// On ID-only feeds the entire name table is now redundant too.
    func finishParsing() {
        keys.removeAll()
        timestamps.removeAll()
        if !hasAliases { names.removeAll() }
    }

    private func date(_ input: String?) -> Date? {
        guard let input else { return nil }
        if let value = timestamps[input] { return value }
        let parts = input.split(whereSeparator: \.isWhitespace)
        guard let stamp = parts.first, stamp.count == 12 || stamp.count == 14 else { return nil }
        // XMLTV feeds may omit seconds when listings use minute precision.
        let fullStamp = stamp.count == 12 ? String(stamp) + "00" : String(stamp)
        let value = dates.date(from: fullStamp + " " + (parts.count > 1 ? String(parts[1]) : "+0000"))
        // Neighbouring channels reuse boundary times. Bound the per-feed
        // cache and include the original zone in its key.
        if let value, timestamps.count < 512, input.utf8.count <= 32 { timestamps[input] = value }
        return value
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes attrs: [String: String]) {
        if Task.isCancelled { parser.abortParsing(); return }
        switch name {
        case "tv": hasTV = true
        case "channel": elementChannel = attrs["id"].map(Self.normalized)
        case "programme":
            slot = nil
            title = ""
            if let channel = attrs["channel"].map(Self.normalized), keys.contains(channel),
               let start = date(attrs["start"]), let stop = date(attrs["stop"]),
               stop > earliest, start < latest, stop > start { slot = (channel, start, stop) }
        case "display-name" where elementChannel != nil, "title" where slot != nil && title.isEmpty:
            collecting = name; text = ""
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { if collecting != nil { text += string } }
    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        if collecting != nil { text += String(decoding: data, as: UTF8.self) }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == collecting {
            if name == "display-name", let id = elementChannel {
                let normalized = Self.normalized(text)
                if !normalized.isEmpty, !id.isEmpty, let previous = names[normalized] {
                    switch previous {
                    case .unmatched: names[normalized] = .channel(id)
                    case .channel(let existing) where existing == id: break
                    case .channel, .ambiguous: names[normalized] = .ambiguous
                    }
                    hasAliases = true
                    keys.insert(id)
                }
            } else if name == "title" {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                // Short XMLParser strings fit in Swift's inline UTF-8 storage.
                // Avoid retaining a separate NSString per short programme.
                title = trimmed.utf8.count <= 15 ? String(decoding: trimmed.utf8, as: UTF8.self) : trimmed
            }
            collecting = nil; text = ""
        }
        if name == "channel" { elementChannel = nil }
        if name == "programme", let slot {
            if !title.isEmpty { programmes[slot.channel, default: []].append(.init(title: title, start: slot.start, stop: slot.stop)) }
            self.slot = nil
        }
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        parser.abortParsing()
    }
}
