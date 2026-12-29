import AppKit
import Foundation

/// A title or episode whose sources were listed.
struct AgentSourceTarget {
    let item: MediaItem
    let video: Video?
}

/// Sources, episodes and the reviewed download path. Uses the loaders and
/// managers the Details page uses, so ranking, filters, duplicate rules and
/// download eligibility are the person's own. Nothing leaves as a link, hash,
/// file name or path: a source is a short token that lives in this grant.
@MainActor
final class AgentSources {
    private var book = AgentChoiceBook<AgentSourceTarget, ScoredStream>()
    private var reviews = AgentReviewLedger()
    /// Full metadata (with episodes) for at most eight series.
    private var meta: [String: MediaItem] = [:]
    private var metaOrder: [String] = []
    private let authorized: @MainActor () -> Bool

    init(authorized: @escaping @MainActor () -> Bool) {
        self.authorized = authorized
    }

    private func requireCurrent(_ profile: UUID?) throws {
        guard !Task.isCancelled, authorized(), Settings.shared.activeProfileID == profile, profile != nil else {
            throw AgentError(code: .notReady, message: "The profile changed or access ended. Start again.")
        }
    }

    // MARK: Episodes

    func episodes(_ item: MediaItem, _ request: AgentRequest) async throws -> [String: Any] {
        guard item.type == .series else {
            throw AgentError(code: .invalidArgument, message: "episodes.list is for series.")
        }
        let full = try await metadata(item)
        let videos = (full.videos ?? []).filter { $0.season != nil && $0.episode != nil }
        guard !videos.isEmpty else {
            throw AgentError(code: .notFound, message: "No episodes are listed for this series.")
        }
        guard let season = try request.optionalInt("season") else {
            var counts: [Int: Int] = [:]
            for video in videos { counts[video.season ?? 0, default: 0] += 1 }
            return ["id": item.agentID, "title": AgentRedactor.clean(item.name),
                    "seasons": counts.keys.sorted().map { ["season": $0, "episodes": counts[$0] ?? 0] }]
        }
        let rows = videos.filter { $0.season == season }.sorted { ($0.episode ?? 0) < ($1.episode ?? 0) }
        guard !rows.isEmpty else {
            throw AgentError(code: .notFound, message: "No season \(season).", hint: "episodes.list \(item.agentID)")
        }
        var progress: [Int: Int] = [:]
        for entry in WatchHistory.shared.entries where entry.itemID == item.id && entry.season == season {
            if let episode = entry.episode { progress[episode] = entry.percent }
        }
        let offset = try request.optionalInt("offset") ?? 0
        let limit = try request.optionalInt("limit") ?? 50
        return ["id": item.agentID, "season": season, "total": rows.count,
                "episodes": rows.dropFirst(offset).prefix(limit).map { video -> [String: Any] in
                    var row: [String: Any] = ["episode": video.episode ?? 0]
                    if let title = video.title, !title.isEmpty { row["title"] = Self.line(title, 120) }
                    if let released = video.released, released.count >= 10 { row["released"] = String(released.prefix(10)) }
                    if let percent = progress[video.episode ?? -1] { row["percent"] = percent }
                    return row
                }]
    }

    private func metadata(_ item: MediaItem) async throws -> MediaItem {
        if let cached = meta[item.agentID] { return cached }
        let profile = Settings.shared.activeProfileID
        let loader = MetaDetailLoader(item: item)
        let finished = try await AgentWait.run(timeout: 20) { await loader.load(settings: .shared) }
        if !finished { loader.cancelPending() }
        try requireCurrent(profile)
        guard finished, loader.item.videos?.isEmpty == false || item.type == .movie else {
            throw AgentError(code: .notReady, message: loader.errorMessage ?? "Episodes are still loading. Try again.")
        }
        var stored = loader.item
        stored.trailers = nil
        stored.trailerStreams = nil
        if meta.count >= 8, let oldest = metaOrder.first {
            metaOrder.removeFirst()
            meta[oldest] = nil
        }
        meta[item.agentID] = stored
        metaOrder.append(item.agentID)
        return stored
    }

    // MARK: Listing

    func list(_ item: MediaItem, _ request: AgentRequest) async throws -> [String: Any] {
        let profile = Settings.shared.activeProfileID
        let season = try request.optionalInt("season"), episode = try request.optionalInt("episode")
        var video: Video?
        var title = item
        if item.type == .series {
            guard let season, let episode else {
                throw AgentError(code: .invalidArgument, message: "Choose season and episode for a series.",
                                 hint: "episodes.list \(item.agentID)")
            }
            title = try await metadata(item)
            video = title.videos?.first { $0.season == season && $0.episode == episode }
            guard video != nil else {
                throw AgentError(code: .notFound, message: "No S\(season)E\(episode) in this series.",
                                 hint: "episodes.list \(item.agentID) season=\(season)")
            }
        } else if season != nil {
            throw AgentError(code: .invalidArgument, message: "Only series take season and episode.")
        }
        let timeout = try request.args["timeout"] == nil ? 20 : request.number("timeout")
        let refresh = request.args["refresh"] as? Bool ?? false
        let loader = StreamsLoader()
        let finished = try await AgentWait.run(timeout: timeout) { [title, video] in
            await loader.load(item: title, video: video, settings: .shared, forceRefresh: refresh)
        }
        if !finished { loader.cancelPending() }
        try requireCurrent(profile)
        guard let profile else { throw AgentError(code: .notReady, message: "Choose a profile in Fastio first.") }

        let selection = Settings.shared.streamSelection
        let showAll = request.args["all"] as? Bool ?? false
        let streams = loader.streams
        let visible = showAll ? streams : streams.filter { selection.includes($0) }
        let ranked = selection.usesScore ? selection.scoreProfile.ranked(visible) : selection.sorted(visible)
        let best = loader.best(for: selection)?.id
        // Keep the summary item only; the listing does not need trailers.
        var stored = title
        stored.trailers = nil
        stored.trailerStreams = nil
        let number = book.store(ranked, context: AgentSourceTarget(item: stored, video: video), profile: profile)
        let offset = try request.optionalInt("offset") ?? 0
        let limit = try request.optionalInt("limit") ?? 10
        let kept = min(ranked.count, AgentChoiceBook<AgentSourceTarget, ScoredStream>.rowLimit)
        var out: [String: Any] = [
            "id": item.agentID, "complete": finished, "total": kept, "hidden": streams.count - visible.count,
            "expiresIn": Int(AgentChoiceBook<AgentSourceTarget, ScoredStream>.lifetime.components.seconds),
            "sources": ranked.prefix(kept).enumerated().dropFirst(offset).prefix(limit).map { index, row in
                Self.describe(row, token: AgentChoiceBook<AgentSourceTarget, ScoredStream>.token(listing: number, index: index),
                              rank: index + 1, recommended: row.id == best)
            }]
        if let season, let episode { out["season"] = season; out["episode"] = episode }
        if !finished { out["note"] = "Some providers were still answering. Use refresh=true or a longer timeout for more." }
        else if let message = loader.emptyMessage, ranked.isEmpty { out["note"] = AgentRedactor.clean(message) }
        else if loader.errorMessage != nil { out["note"] = "Some providers could not be reached." }
        return out
    }

    static func describe(_ row: ScoredStream, token: String, rank: Int, recommended: Bool) -> [String: Any] {
        let stream = row.stream
        var out: [String: Any] = ["source": token, "rank": rank, "addon": line(row.addonName, 60),
                                  "kind": kind(row), "availability": availability(stream.availability),
                                  "canPlay": canPlay(row), "canDownload": canDownload(row)]
        let label = line([stream.name, stream.title ?? stream.description, stream.behaviorHints?.filename]
            .compactMap { $0 }.joined(separator: " · "), 200)
        if !label.isEmpty { out["label"] = label }
        if let quality = stream.quality { out["quality"] = quality }
        if let bytes = stream.sizeBytes, bytes > 0 { out["bytes"] = bytes }
        if recommended { out["recommended"] = true }
        return out
    }

    /// One line of display text: links and secrets removed, whitespace folded.
    static func line(_ text: String, _ limit: Int) -> String {
        let folded = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(AgentRedactor.clean(folded).prefix(limit))
    }

    static func kind(_ row: ScoredStream) -> String {
        switch row.providerKind {
        case .server: return "server"
        case .plugin: return "plugin"
        case .addon: break
        }
        if row.stream.siloSelection != nil { return "cloud" }
        if row.stream.infoHash?.isEmpty == false { return "torrent" }
        if let url = row.stream.url.flatMap(URL.init(string:)),
           ["http", "https"].contains(url.scheme?.lowercased() ?? "") { return "direct" }
        return row.stream.actionURL == nil ? "unknown" : "external"
    }

    static func availability(_ value: StreamAvailability) -> String {
        switch value {
        case .cached: "cached"
        case .pending: "pending"
        case .uncached: "uncached"
        case .unavailable: "unavailable"
        case .unknown: "unknown"
        }
    }

    /// The Details page opens link-only rows in a browser; an agent never does.
    static func canPlay(_ row: ScoredStream) -> Bool {
        let stream = row.stream
        guard row.canRankForPlayback, stream.availability != .unavailable else { return false }
        return stream.url != nil || stream.infoHash?.isEmpty == false || stream.siloSelection != nil
    }

    /// The Download menu item's rule: an HTTP(S) stream link or a torrent hash.
    static func canDownload(_ row: ScoredStream) -> Bool { downloadLink(row) != nil || hasHash(row) }

    /// Stricter than the menu: a page-only `externalUrl` is never downloaded.
    private static func downloadLink(_ row: ScoredStream) -> URL? {
        guard let raw = row.stream.url?.trimmingCharacters(in: .whitespacesAndNewlines), let link = URL(string: raw),
              ["http", "https"].contains(link.scheme?.lowercased() ?? "") else { return nil }
        return link
    }

    private static func hasHash(_ row: ScoredStream) -> Bool { row.stream.infoHash?.isEmpty == false }

    // MARK: Playing a chosen source

    func play(_ request: AgentRequest) async throws -> [String: Any] {
        let token = try request.string("source")
        let profile = Settings.shared.activeProfileID
        let (target, row) = try book.lookup(token, profile: profile)
        guard Self.canPlay(row) else {
            throw AgentError(code: .needsSource, message: "This source cannot play here. Choose one with canPlay true.")
        }
        guard let profile else { throw AgentError(code: .notReady, message: "Choose a profile in Fastio first.") }
        let item = target.item, video = target.video
        let bridge = PlayerBridge.shared
        let addons = Settings.shared.addons
        let selectedAt = Date()
        let remember: @MainActor (Stream) -> Void = { stream in
            guard Settings.shared.activeProfileID == profile, stream == row.stream else { return }
            var memory = row
            if let addon = addons.first(where: { $0.id == row.addonID }) { memory.addonBase = addon.manifestURL }
            let saved = memory
            Task { await StreamSourceMemory.shared.remember(saved, item: item, video: video, profileID: profile, linkMintedAt: selectedAt) }
        }
        bridge.play(stream: row.stream, title: Self.playbackTitle(item, video), source: Self.playbackSource(row, item: item, video: video, addons: addons),
                    itemID: item.id, mediaType: item.type, poster: item.poster,
                    season: video?.season, episode: video?.episode, videoID: video?.id,
                    resumeOverride: true, resumeMatchProfile: profile, onSourceConfirmed: remember)
        let started = try await AgentWait.until(bridge.$state, timeout: 10) {
            if case .failed = bridge.state { return true }
            guard let now = bridge.nowPlaying else { return false }
            return now.itemID == item.id && now.season == video?.season && now.episode == video?.episode
        }
        try requireCurrent(profile)
        if case .failed(let message) = bridge.state {
            throw AgentError(code: .failed, message: AgentRedactor.clean(message), hint: "sources.list \(item.agentID)")
        }
        return ["requested": true, "confirmed": started, "source": token,
                "note": started ? "Starting. Use wait playing=true." : "Not confirmed yet. Check player.state before retrying."]
    }

    static func playbackTitle(_ item: MediaItem, _ video: Video?) -> String {
        if let video, let code = DetailFormatting.episodeCode(season: video.season, episode: video.episode) {
            let name = video.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return "\(item.name) \(code)\(name.isEmpty ? "" : " \(name)")"
        }
        return item.name
    }

    /// Mirrors StreamListView.playSource(for:) for a manual pick, so the player
    /// can re-mint an expired link and keep the binge plan.
    static func playbackSource(_ row: ScoredStream, item: MediaItem, video: Video?,
                               addons: [InstalledAddon]) -> PlayerBridge.PlaybackSource? {
        let raw = row.stream.url?.trimmingCharacters(in: .whitespacesAndNewlines)
        var token: String?
        if let raw, let url = URL(string: raw) {
            if url.lastPathComponent.count >= 16 { token = url.lastPathComponent }
            if token == nil, let query = url.query, query.count >= 16 { token = query.split(separator: "&").first.map(String.init) }
        }
        var source: PlayerBridge.PlaybackSource?
        if row.addonBase != nil || token != nil {
            source = PlayerBridge.PlaybackSource(
                addonBase: addons.first(where: { $0.id == row.addonID })?.manifestURL ?? row.addonBase,
                type: item.type.rawValue, id: item.id, season: video?.season, episode: video?.episode,
                matchToken: token, matchName: row.stream.behaviorHints?.filename ?? row.stream.name,
                infoHash: row.stream.infoHash, fileIdx: row.stream.fileIdx, sizeBytes: row.stream.exactSizeBytes,
                durationSeconds: DetailFormatting.runtimeMinutes(item.runtime).map { Double($0) * 60 })
        }
        if item.type == .series, let current = video, let videos = item.videos,
           let next = NextEpisodePlan.forPlayback(videos: videos, matchingID: current.id, season: current.season, episode: current.episode,
                                           item: item, manifests: addons.filter(\.enabled).map(\.manifestURL),
                                           otherProviders: PluginStore.shared.offersStreams(type: "series") || !MediaServerStore.shared.matches(item).isEmpty) {
            if source == nil {
                source = PlayerBridge.PlaybackSource(addonBase: nil, type: item.type.rawValue, id: item.id,
                                                     season: video?.season, episode: video?.episode, matchToken: nil, matchName: nil)
            }
            source?.providerID = row.providerID
            source?.nextEpisode = next
        }
        return source
    }

    // MARK: Adding a download (costly, reviewed)

    func addDownload(_ request: AgentRequest) throws -> [String: Any] {
        let token = try request.string("source")
        let profile = Settings.shared.activeProfileID
        let queue = DownloadManager.shared
        guard let profile, queue.profileID == profile else {
            throw AgentError(code: .notReady, message: "Downloads are switching profiles.")
        }
        let (target, row) = try book.lookup(token, profile: profile)
        guard Self.canDownload(row) else {
            throw AgentError(code: .needsSource, message: "This source cannot be downloaded. Choose one with canDownload true.")
        }
        let start = try request.optionalString("start") ?? "now"
        let candidate = Self.candidate(row, target)
        let fingerprint = [token, start, row.id, target.item.agentID, "\(target.video?.season ?? -1)", "\(target.video?.episode ?? -1)"]
            .joined(separator: "|")
        let existing = queue.items.first { DownloadManager.isDuplicate($0, candidate) }

        let free = Self.freeBytes(at: queue.rootURL)
        guard let confirm = try request.optionalString("confirm") else {
            if existing == nil { try Self.requireCapacity(free: free, bytes: row.stream.sizeBytes) }
            var review = Self.describe(row, token: token, rank: 0, recommended: false)
            review["rank"] = nil
            review["title"] = AgentRedactor.clean(Self.playbackTitle(target.item, target.video))
            review["start"] = start
            if let free { review["freeBytes"] = free }
            if let existing {
                review["alreadyQueued"] = ["id": existing.id.uuidString, "status": existing.state.rawValue]
            }
            if PlayerBridge.shared.isRunning { review["waitsForPlayback"] = true }
            return ["review": review, "confirm": reviews.issue(fingerprint: fingerprint, profile: profile),
                    "expiresIn": Int(AgentReviewLedger.lifetime.components.seconds),
                    "next": "Show this review to the person, then repeat with confirm=<token>."]
        }
        try reviews.redeem(confirm, fingerprint: fingerprint, profile: profile)
        if let existing {
            return ["added": false, "id": existing.id.uuidString, "status": existing.state.rawValue,
                    "reason": "Already in Downloads."]
        }
        try Self.requireCapacity(free: free, bytes: row.stream.sizeBytes)
        let before = Set(queue.items.map(\.id))
        let subtitle = [target.video?.title, row.stream.name]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " · ")
        queue.enqueue(title: target.item.name, subtitle: subtitle.isEmpty ? row.addonName : subtitle, poster: target.item.poster,
                      url: Self.downloadLink(row), requestHeaders: row.stream.behaviorHints?.proxyHeaders?.request ?? [:],
                      infoHash: row.stream.infoHash, fileIdx: row.stream.fileIdx, sizeBytes: row.stream.sizeBytes,
                      itemID: target.item.id, mediaType: target.item.type.rawValue,
                      season: target.video?.season, episode: target.video?.episode, startPaused: start == "paused")
        guard let added = queue.items.first(where: { !before.contains($0.id) }) else {
            throw AgentError(code: .failed, message: "Downloads did not accept this source.", hint: "downloads.list")
        }
        let status = queue.items.first { $0.id == added.id }?.state ?? added.state
        let pending = queue.items.filter { $0.state != .completed }
        return ["added": true, "id": added.id.uuidString, "status": status.rawValue,
                "position": (pending.firstIndex { $0.id == added.id } ?? 0) + 1]
    }

    /// The item the Download menu would enqueue, for the duplicate check only.
    static func candidate(_ row: ScoredStream, _ target: AgentSourceTarget) -> DownloadItem {
        DownloadItem(title: target.item.name, sourceURL: downloadLink(row)?.absoluteString ?? "",
                     itemID: target.item.id, mediaType: target.item.type.rawValue,
                     season: target.video?.season, episode: target.video?.episode, fileName: "",
                     infoHash: row.stream.infoHash?.lowercased(), fileIdx: row.stream.fileIdx)
    }

    static func requireCapacity(free: Int64?, bytes: Int64?) throws {
        guard let free, free >= 2_000_000_000, max(0, bytes ?? 0) <= free - 2_000_000_000 else {
            throw AgentError(code: .failed, message: "Could not verify enough free disk space for this download.")
        }
    }

    static func freeBytes(at root: URL) -> Int64? {
        var url = root
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 { url.deleteLastPathComponent() }
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    func reset() {
        book.removeAll()
        reviews.removeAll()
        meta.removeAll()
        metaOrder.removeAll()
    }
}
