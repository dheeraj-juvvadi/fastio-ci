import Foundation

/// All inputs that can change which files are shown. The version alone is
/// scoped to one loader, so also keep the playback target in the request.
struct DetailSourceQuery: Equatable, Sendable {
    let target: DetailSourceTarget
    let version: Int
    let selection: StreamSelectionSettings
    let displaySelection: StreamSelectionSettings
    var provider: String?
    var showAll = false
    var remembered: RememberedStreamSource?
    var resolution: String?
    var search = ""
    var roomRelease: PartyReleaseHint?
    /// The desktop and in-player lists put the recommended result in its
    /// original provider section, so their keyboard order must include it.
    var groupByProvider = false
}

/// Immutable worker result. The header, best match, filter counts, menus and
/// keyboard traversal must agree, even when providers finish out of order.
struct DetailSourceProjection: Sendable {
    struct Group: Identifiable, Sendable {
        let id: String
        let title: String
        let streams: [ScoredStream]
        let offset: Int
    }

    var request: DetailSourceQuery?
    var displayed = [StreamProviderGroup]()
    var providers = [StreamProviderGroup]()
    var streams = [ScoredStream]()
    var groups = [Group]()
    var visible = [ScoredStream]()
    var visibleIDs = [String]()
    var indices = [String: Int]()
    var remembered: ScoredStream?
    var recommended: ScoredStream?
    var roomMatch: ScoredStream?
    var reason = ""
    var facts = [String: DetailSourceFacts]()
    var counts = [String: Int]()
    var total = 0
    var hidden = 0

    init() {}

    init(_ rows: [ScoredStream], query: DetailSourceQuery) {
        request = query
        let selection = query.selection
        let selected = query.provider
        let text = query.search.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = StreamSelectionProjection.groups(rows, selection: query.displaySelection, showAll: query.showAll)
        guard !Task.isCancelled else { return }
        hidden = max(0, rows.count - shown.reduce(0) { $0 + $1.streams.count })
        displayed = shown.filter { selected == nil || $0.id == selected }
        // Menus need provider counts, not a second full sort of every file.
        var providerOrder = [String]()
        var byProvider = [String: [ScoredStream]]()
        for row in rows {
            if byProvider[row.providerID] == nil { providerOrder.append(row.providerID) }
            byProvider[row.providerID, default: []].append(row)
        }
        if query.groupByProvider {
            // Responses arrive in network order. Stabilise the filter strip
            // against configured provider order, including filtered-out ones.
            let order = byProvider.mapValues { rows in rows.map(\.sourceOrder).min() ?? .max }
            providerOrder.sort { order[$0, default: .max] < order[$1, default: .max] }
        }
        providers = providerOrder.compactMap { id in
            guard let values = byProvider[id], let first = values.first else { return nil }
            return StreamProviderGroup(id: id, name: first.addonName, streams: values)
        }
        for group in displayed {
            let offset = streams.count
            for row in group.streams {
                guard !Task.isCancelled else { return }
                if !text.isEmpty {
                    let fields = [row.addonName, row.stream.behaviorHints?.filename, row.stream.name,
                                  row.stream.title, row.stream.description]
                    guard fields.contains(where: { $0?.localizedCaseInsensitiveContains(text) == true }) else { continue }
                }
                total += 1
                let quality = row.stream.quality ?? "Other"
                counts[quality, default: 0] += 1
                if query.resolution == nil || quality == query.resolution { streams.append(row) }
            }
            if query.groupByProvider, streams.count > offset {
                groups.append(Group(id: group.id, title: group.name,
                                    streams: Array(streams[offset...]), offset: offset))
            }
        }

        let playable = streams.filter(\.canRecommendForPlayback)
        if let memory = query.remembered, memory.itemID == query.target.title,
           memory.mediaType == query.target.type.rawValue {
            remembered = memory.preferred(in: selection.sorted(playable),
                                          season: query.target.season, episode: query.target.episode)
        }
        recommended = selection.usesScore ? selection.scoreProfile.ranked(playable).first
            : remembered ?? selection.sorted(playable).first
        roomMatch = query.roomRelease?.match(in: streams)
        guard !Task.isCancelled else { return }

        if !query.groupByProvider { groupRemaining(selection: selection) }
        visible = groups.flatMap(\.streams)
        for (index, row) in visible.enumerated() {
            guard !Task.isCancelled else { return }
            let id = row.id
            visibleIDs.append(id)
            indices[id] = index
            if index < 16 { facts[id] = DetailSourceFacts(row.stream) }
        }
        if !query.groupByProvider { describeRecommendation(selection: selection, playable: playable) }
    }

    private mutating func groupRemaining(selection: StreamSelectionSettings) {
        let bestID = recommended?.id
        let remaining = streams.filter { $0.id != bestID }
        if selection.sortMode == .preferenceScore {
            if !remaining.isEmpty {
                groups = [Group(id: "ranked", title: "Ranked sources",
                                streams: selection.scoreProfile.ranked(remaining), offset: 0)]
            }
        } else {
            let byQuality = Dictionary(grouping: remaining) { $0.stream.quality ?? "Other" }
            let qualities = byQuality.keys.sorted {
                let l = StreamOrdering.qualityRank($0), r = StreamOrdering.qualityRank($1)
                return l == r ? $0 < $1 : l > r
            }
            var offset = 0
            for quality in qualities {
                let files = byQuality[quality] ?? []
                groups.append(Group(id: quality, title: quality == "2160p" ? "4K" : quality,
                                    streams: files, offset: offset))
                offset += files.count
            }
        }
    }

    private mutating func describeRecommendation(selection: StreamSelectionSettings, playable: [ScoredStream]) {
        if let best = recommended {
            let detail = DetailSourceFacts(best.stream)
            facts[best.id] = detail
            if selection.usesScore {
                reason = "\(selection.scoreProfile.total(for: best.stream)) preference points"
            } else if best.stream.isCached, let quality = detail.quality, let size = detail.bytes {
                let matches = playable.filter { $0.stream.quality == best.stream.quality && $0.stream.isCached }
                let largest = matches.allSatisfy { row in
                    guard let bytes = row.stream.sizeBytes, bytes > 0 else { return false }
                    return bytes <= size
                }
                reason = largest && matches.count > 1 ? "largest of \(matches.count) instant at \(quality)"
                                                       : "Instant · \(best.addonName)"
            } else {
                reason = best.stream.isCached ? "Instant · \(best.addonName)" : best.addonName
            }
        }
    }
}
