import Foundation

struct IPTVProgramme: Equatable, Sendable {
    let title: String
    let start: Date
    let stop: Date
}

struct IPTVGuide: Sendable {
    /// Keyed by channel id. The dictionary lives in a class whose storage is
    /// retired off the main thread, like `IPTVChannelIndex`.
    var schedules: [String: Schedule] { storage.schedules }
    private let storage: Storage

    init() { storage = .empty }
    init(schedules: [String: Schedule]) { storage = schedules.isEmpty ? .empty : Storage(schedules) }

    private final class Storage: Sendable {
        static let empty = Storage([:])
        let schedules: [String: Schedule]
        init(_ schedules: [String: Schedule]) { self.schedules = schedules }
        deinit { if !schedules.isEmpty { IPTVRetirement.retire(schedules) } }
    }

    final class Schedule: Sendable {
        let programmes: [IPTVProgramme]
        private let latestStops: [Date]

        init(_ programmes: [IPTVProgramme]) {
            self.programmes = programmes.sorted { $0.start < $1.start }
            var latest = self.programmes.first?.stop ?? .distantPast
            latestStops = self.programmes.map {
                latest = max(latest, $0.stop)
                return latest
            }
        }

        func current(at date: Date) -> IPTVProgramme? {
            // The prefix maximum finds the earliest still-running programme,
            // including overlaps in provider schedules.
            let index = partitionPoint { latestStops[$0] > date }
            guard index < programmes.count, programmes[index].start <= date else { return nil }
            return programmes[index]
        }

        /// Programmes that overlap `start..<end`, in start order.
        func programmes(from start: Date, to end: Date) -> [IPTVProgramme] {
            let first = partitionPoint { latestStops[$0] > start }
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
        var matched: [String: Schedule] = [:]
        var schedules: [String: Schedule] = [:]
        for (id, programmes) in delegate.programmes {
            try Task.checkCancellation()
            schedules[id] = Schedule(programmes)
        }
        for channel in channels {
            try Task.checkCancellation()
            let key = XMLTVReader.normalized(channel.guideID)
            let name = XMLTVReader.normalized(channel.name)
            let schedule = schedules[key] ?? delegate.names[name].flatMap { schedules[$0] }
            if let schedule { matched[channel.id] = schedule }
        }
        return IPTVGuide(schedules: matched)
    }
}

private final class XMLTVReader: NSObject, XMLParserDelegate {
    private let earliest: Date
    private let latest: Date
    private let dates = DateFormatter()
    private let keys: Set<String>
    private let channelNames: Set<String>
    var programmes: [String: [IPTVProgramme]] = [:]
    var names: [String: String] = [:]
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
        keys = Set(channels.map { Self.normalized($0.guideID) }.filter { !$0.isEmpty })
        channelNames = Set(channels.map { Self.normalized($0.name) })
        dates.locale = Locale(identifier: "en_US_POSIX")
        dates.timeZone = TimeZone(secondsFromGMT: 0)
        dates.dateFormat = "yyyyMMddHHmmss Z"
    }

    private func date(_ input: String?) -> Date? {
        guard let input else { return nil }
        let parts = input.split(whereSeparator: \.isWhitespace)
        guard let stamp = parts.first, stamp.count == 14 else { return nil }
        return dates.date(from: String(stamp) + " " + (parts.count > 1 ? String(parts[1]) : "+0000"))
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
            if let channel = attrs["channel"].map(Self.normalized), keys.contains(channel) || trackedAliases.contains(channel),
               let start = date(attrs["start"]), let stop = date(attrs["stop"]),
               stop > earliest, start < latest, stop > start { slot = (channel, start, stop) }
        case "display-name" where elementChannel != nil, "title" where slot != nil && title.isEmpty:
            collecting = name; text = ""
        default: break
        }
    }

    private var trackedAliases = Set<String>()
    func parser(_ parser: XMLParser, foundCharacters string: String) { if collecting != nil { text += string } }
    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        if collecting != nil { text += String(decoding: data, as: UTF8.self) }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == collecting {
            if name == "display-name", let id = elementChannel {
                let normalized = Self.normalized(text)
                if channelNames.contains(normalized) { names[normalized] = id; trackedAliases.insert(id) }
            } else if name == "title" { title = text.trimmingCharacters(in: .whitespacesAndNewlines) }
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
