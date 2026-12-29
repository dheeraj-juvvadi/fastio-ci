import FastioControlKit
import Combine
import Foundation

// MARK: - Commands
//
// Every command goes through the controller its button uses. There is no command
// to switch profiles, read or change credentials, delete anything or choose a
// raw stream, so nothing here can do more than a person at the current profile.

@MainActor
final class AgentRouter {
    static let commands = ControlCatalog.entries
    // Keep lookup state local to this grant. Media returned by catalogues
    // may include full series manifests, so only retain navigation fields.
    private var recentIDs: [String] = []
    private let authorized: @MainActor () -> Bool
    private let sources: AgentSources
    init(authorized: @escaping @MainActor () -> Bool = { true }) {
        self.authorized = authorized
        sources = AgentSources(authorized: authorized)
    }

    private var known: [String: MediaItem] = [:]
    private var navigator: AppNavigator { .shared }

    func run(_ request: AgentRequest, grant: AgentGrant) async throws -> [String: Any] {
        try await run(request, access: grant.access, costly: grant.costly, expiresIn: grant.remaining())
    }

    func run(_ request: AgentRequest, access: AgentAccess, costly: Bool = false,
             expiresIn: Int? = nil) async throws -> [String: Any] {
        guard let info = ControlCatalog.byName[request.command] else {
            throw AgentError(code: .unknownCommand, message: "No command named \(request.command). Try \"commands\".")
        }
        guard access.allows(info.access) else {
            throw AgentError(code: .denied, message: "\(info.name) needs \(info.access.title.lowercased()) access. This profile allows: \(access.title.lowercased()).")
        }
        // A locked or unchosen profile shows nothing and does nothing.
        if !["hello", "commands"].contains(info.name) { try requireProfile() }
        if let problem = info.problem(request.args) {
            throw AgentError(code: .invalidArgument, message: problem, hint: "fastioctl help \(info.name)")
        }
        if info.costly && !costly {
            throw AgentError(code: .needsConsent,
                message: "\(info.name) needs the person to allow costly actions for this grant in Fastio > Settings > Advanced > Control from other apps.")
        }
        if info.name.hasPrefix("player."), let session = try request.optionalString("session"),
           PlayerBridge.shared.playbackControlSample?.sessionID != UUID(uuidString: session) {
            throw AgentError(code: .notReady, message: "The session changed. Read player.state again.")
        }
        switch info.name {
        case "hello": return hello(access, costly: costly, expiresIn: expiresIn)
        case "commands":
            if request.args["brief"] as? Bool == true {
                return ["commands": Self.commands.filter { Self.allowed($0, access, costly) }.map(\.brief),
                        "unavailable": Self.commands.filter { !Self.allowed($0, access, costly) }.map(\.name)]
            }
            return ["commands": Self.commands.map {
                $0.manifest.merging(["allowed": Self.allowed($0, access, costly)]) { _, new in new }
            }]
        case "context": return context(access, costly: costly, expiresIn: expiresIn)
        case "episodes.list": return try await sources.episodes(try item(request), request)
        case "sources.list": return try await sources.list(try item(request), request)
        case "sources.play": return try await sources.play(request)
        case "downloads.add": return try sources.addDownload(request)
        case "theme.reset": return try AgentPreferences.perform(request)
        case "state": return state()
        case "wait": return try await waitForState(request)
        case "title.get": return describe(try item(request))
        case "settings.list", "settings.set", "theme.get", "theme.set":
            return try AgentPreferences.perform(request)
        case "downloads.list", "downloads.pause", "downloads.resume", "downloads.play",
             "downloads.retry", "downloads.pauseAll", "downloads.resumeAll":
            return try AgentMedia.downloads(request)
        case "player.tracks", "player.track", "player.next", "player.fullscreen":
            return try AgentMedia.perform(request)
        case "player.speed":
            let rate = try request.number("rate")
            guard (0.25...4.2).contains(rate) else { throw AgentError(code: .invalidArgument, message: "Speed is 0.25 to 4.2.") }
            return try control(PlaybackControlCommand(rate: rate)).merging(["rate": rate]) { _, new in new }
        case "routes":
            return ["routes": AppTab.allCases.map(\.rawValue), "settings": SettingsRoute.agentPages.map(\.name)]
        case "continue.list": return try continueList(request)
        case "library.list": return try libraryList(request)
        case "search": return try await runSearch(request, access: access)
        case "stats": return try stats(request)
        case "navigate": return try navigate(request)
        case "settings.open": return try openSettings(request)
        case "open": return try open(request)
        case "back": return back()
        case "library.set": return try librarySet(request)
        case "play": return try await play(request)
        case "player.state": return player()
        case "player.pip":
            guard let active = request.args["active"] as? Bool else {
                throw AgentError(code: .invalidArgument, message: "Choose active true or false.")
            }
            guard EmbeddedPlayerWindowController.shared.setPictureInPicture(active) else {
                throw AgentError(code: .noPlayer, message: "Start an embedded video first.")
            }
            return player()
        case "player.pause": return try control(PlaybackControlCommand(paused: true))
        case "player.resume": return try control(PlaybackControlCommand(paused: false))
        case "player.seek": return try seek(request)
        case "player.volume":
            let percent = try request.number("percent")
            guard (0...100).contains(percent) else { throw AgentError(code: .invalidArgument, message: "\"percent\" is 0 to 100.") }
            return try control(PlaybackControlCommand(volume: percent)).merging(["volume": percent]) { _, new in new }
        case "player.retryRelease":
            guard let picker = PlayerBridge.shared.resumePicker, PlayerBridge.shared.retryResumeRelease(picker.id) else {
                throw AgentError(code: .needsSource, message: "No release is available for an explicit retry.")
            }
            return ["starting": true]
        case "player.stop":
            guard PlayerBridge.shared.nowPlaying != nil else { throw AgentError(code: .noPlayer, message: "Nothing is playing.") }
            PlayerBridge.shared.flushProgress()
            PlayerBridge.shared.stop()
            return player()
        default: throw AgentError(code: .unknownCommand, message: "Not available.")
        }
    }

    private func requireProfile() throws {
        guard !Task.isCancelled, authorized(), Settings.shared.activeProfile != nil, navigator.tab != nil else {
            throw AgentError(code: .notReady, message: "Choose a profile in Fastio first.")
        }
    }

    // MARK: Reading

    private func hello(_ access: AgentAccess, costly: Bool, expiresIn: Int?) -> [String: Any] {
        ["app": "fastio", "version": AppVersion.display, "build": AppVersion.build, "protocol": AgentProtocol.version,
         "access": access.rawValue, "costly": costly, "expiresIn": expiresIn.map { $0 as Any } ?? NSNull()]
    }

    private static func allowed(_ entry: ControlCatalog.Entry, _ access: AgentAccess, _ costly: Bool) -> Bool {
        access.allows(entry.access) && (!entry.costly || costly)
    }

    /// Everything a model needs before its first action, in one small reply.
    private func context(_ access: AgentAccess, costly: Bool, expiresIn: Int?) -> [String: Any] {
        var out = state()
        out["grant"] = ["access": access.rawValue, "costly": costly,
                        "expiresIn": expiresIn.map { $0 as Any } ?? NSNull()] as [String: Any]
        let queue = DownloadManager.shared
        if queue.profileID == Settings.shared.activeProfileID {
            var counts: [String: Int] = [:]
            for item in queue.items { counts[item.state.rawValue, default: 0] += 1 }
            var downloads: [String: Any] = ["counts": counts]
            if let active = queue.activeID, let item = queue.items.first(where: { $0.id == active }) {
                downloads["active"] = ["id": item.id.uuidString, "title": AgentRedactor.clean(item.title),
                                       "percent": Int((item.progress * 100).rounded())] as [String: Any]
            }
            out["downloads"] = downloads
        }
        out["allowed"] = Self.commands.filter { Self.allowed($0, access, costly) }.map(\.name)
        out["recipes"] = ControlCatalog.recipes
        return out
    }

    private func state() -> [String: Any] {
        ["route": navigator.tab?.rawValue ?? "",
         "profile": Settings.shared.activeProfile.map { ["id": $0.id.uuidString, "name": $0.name] } ?? [:],
         "selection": navigator.openTitles.last.map(describe) ?? NSNull(),
         "depth": navigator.openTitles.count,
         "player": player()]
    }

    private func player() -> [String: Any] {
        let bridge = PlayerBridge.shared
        var out: [String: Any] = ["state": Self.stateName(bridge.state),
            "pictureInPicture": EmbeddedPlayerWindowController.shared.isPictureInPicture]
        if case .failed(let message) = bridge.state { out["message"] = AgentRedactor.clean(message) }
        if let picker = bridge.resumePicker {
            let intent = picker.context
            out["sourcePicker"] = ["id": AgentMedia.identifier(intent.item.agentID), "videoID": AgentMedia.identifier(intent.video?.id ?? intent.item.id),
                "position": intent.position, "startOver": intent.startOver,
                "reason": "provider_placeholder", "manualRetry": intent.canRetry] as [String: Any]
        }
        if let now = bridge.nowPlaying {
            var playing: [String: Any] = ["id": AgentMedia.identifier("\(now.mediaType.rawValue)/\(now.itemID)"), "title": AgentRedactor.clean(now.title)]
            if let season = now.season, let episode = now.episode { playing["season"] = season; playing["episode"] = episode }
            out["playing"] = playing
        }
        if let sample = bridge.playbackControlSample {
            out["session"] = sample.sessionID.uuidString
            out["position"] = Self.tenths(sample.position)
            out["duration"] = Self.tenths(sample.duration)
            out["paused"] = sample.paused
            out["buffering"] = sample.buffering
            out["rate"] = sample.rate
            out["ready"] = sample.ready
        }
        return out
    }

    /// Decimal, so JSON shows 64.3 rather than 64.299999999999997.
    private static func tenths(_ value: Double) -> NSDecimalNumber {
        value.isFinite ? NSDecimalNumber(string: String(format: "%.1f", value)) : 0
    }

    private static func stateName(_ state: PlaybackState) -> String {
        switch state {
        case .idle: "idle"
        case .launching: "launching"
        case .buffering: "buffering"
        case .playing: "playing"
        case .switchingServer: "switching_server"
        case .failed: "failed"
        }
    }

    private func describe(_ item: MediaItem) -> [String: Any] {
        let id = AgentMedia.identifier(item.agentID)
        if id == item.agentID {
            if known[id] == nil {
                if recentIDs.count >= 256 { known.removeValue(forKey: recentIDs.removeFirst()) }
                recentIDs.append(id)
            }
            var summary = item
            summary.videos = nil
            summary.trailers = nil
            summary.trailerStreams = nil
            known[id] = summary
        }
        var out: [String: Any] = ["id": id, "type": item.type.rawValue, "title": AgentRedactor.clean(item.name)]
        if let year = item.year { out["year"] = year }
        if let rating = item.rating { out["rating"] = rating }
        if let genres = item.genres, !genres.isEmpty { out["genres"] = genres.prefix(12).map(AgentRedactor.clean) }
        return out
    }

    private func limit(_ request: AgentRequest) throws -> Int {
        let value = try request.optionalInt("limit") ?? 20
        guard (1...100).contains(value) else { throw AgentError(code: .invalidArgument, message: "\"limit\" is 1 to 100.") }
        return value
    }

    private func continueList(_ request: AgentRequest) throws -> [String: Any] {
        let rows = UnfinishedTitle.list(WatchHistory.shared.continueWatching).dropFirst(try request.optionalInt("offset") ?? 0).prefix(try limit(request))
        return ["items": rows.map { row -> [String: Any] in
            var out = describe(Settings.shared.home.seriesMetadata[row.entry.itemID] ?? row.entry.mediaItem)
            out["percent"] = row.entry.percent
            out["lastPlayed"] = row.entry.updatedAt.formatted(.iso8601)
            if let left = row.minutesLeft { out["estimatedMinutesLeft"] = left }
            if let season = row.entry.season, let episode = row.entry.episode { out["season"] = season; out["episode"] = episode }
            return out
        }]
    }

    private func libraryList(_ request: AgentRequest) throws -> [String: Any] {
        ["items": LibraryStore.shared.items.dropFirst(try request.optionalInt("offset") ?? 0).prefix(try limit(request)).map { describe($0.mediaItem) }]
    }

    private func runSearch(_ request: AgentRequest, access: AgentAccess) async throws -> [String: Any] {
        let query = try request.string("query")
        guard query.count >= 2 else { throw AgentError(code: .invalidArgument, message: "Search for at least two characters.") }
        let count = try limit(request)
        let show = request.args["show"] as? Bool ?? false
        guard !show || access.allows(.control) else {
            throw AgentError(code: .denied, message: "Showing results needs full control access.")
        }
        let profile = Settings.shared.activeProfileID
        if show {
            navigator.requestedTab = .search
            navigator.requestedQuery = query
        }
        // Each caller owns its results, including when two agent searches overlap.
        let search = DiscoverSearchStore()
        defer { search.clear() }
        search.search(query: query, addons: Settings.shared.addons)
        _ = try await AgentWait.until(search.$isLoading, timeout: 20) { !search.isLoading }
        try requireProfile()
        guard Settings.shared.activeProfileID == profile else {
            throw AgentError(code: .notReady, message: "The profile changed during the search.")
        }
        let kind = try request.optionalString("type")
        let rows = search.displayItems.filter { kind == nil || $0.type.rawValue == kind }.prefix(count)
        return ["query": AgentRedactor.clean(query), "complete": !search.isLoading,
                "items": rows.map(describe)]
    }

    private func stats(_ request: AgentRequest) throws -> [String: Any] {
        guard let document = ViewingLedger.shared.document else {
            throw AgentError(code: .notReady, message: ViewingLedger.shared.loadFailed ? "The viewing record could not be read." : "Stats are still loading.")
        }
        var period = StatsPeriod.current()
        if let text = try request.optionalString("period") {
            guard let parsed = StatsPeriod(text) else { throw AgentError(code: .invalidArgument, message: "\"period\" looks like 2026-12 or 2026.") }
            period = parsed
        }
        let stats = ViewingStats.make(period: period, document: document)
        let coverage: String
        switch stats.coverage { case .full: coverage = "full"; case .partial: coverage = "partial"; case .none: coverage = "none" }
        return ["period": period.id, "coverage": coverage, "countingSince": document.since.formatted(.iso8601),
                "note": "Counted playback on this Mac. Earlier viewing is unknown, not zero.",
                "seconds": Int(stats.seconds), "movieSeconds": Int(stats.movieSeconds), "episodeSeconds": Int(stats.episodeSeconds),
                "activeDays": stats.activeDays, "finishedMovies": stats.finishedMovies, "finishedEpisodes": stats.finishedEpisodes,
                "titles": stats.titles.prefix(20).map { ["id": "\($0.mediaType)/\($0.id)", "title": $0.name, "seconds": Int($0.seconds), "episodes": $0.episodes, "finished": $0.finished] },
                "columns": stats.columns.filter { $0.seconds > 0 }.map { ["key": $0.id, "seconds": Int($0.seconds)] }]
    }

    // MARK: Navigating

    private func navigate(_ request: AgentRequest) throws -> [String: Any] {
        let name = try request.string("route")
        guard let tab = AppTab(rawValue: name) else { throw AgentError(code: .notFound, message: "No page named \(name). Try \"routes\".") }
        navigator.requestedTab = tab
        return ["route": tab.rawValue]
    }

    private func openSettings(_ request: AgentRequest) throws -> [String: Any] {
        let name = try request.string("page")
        guard let page = SettingsRoute.agentPages.first(where: { $0.name == name }) else {
            throw AgentError(code: .notFound, message: "No settings page named \(name). Try \"routes\".")
        }
        navigator.requestedTab = .settings
        navigator.requestedSettings = page.route
        return ["route": "settings", "page": name]
    }

    private func item(_ request: AgentRequest) throws -> MediaItem {
        let id = try request.string("id")
        if let item = known[id] { return item }
        let parts = id.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2, let type = MediaType(rawValue: parts[0]),
              !parts[1].isEmpty, !parts[1].contains("://") else {
            throw AgentError(code: .invalidArgument, message: "\"id\" looks like movie/tt1234567.")
        }
        let entries = WatchHistory.shared.entries.filter { $0.itemID == parts[1] && $0.mediaType == parts[0] }
        if let meta = Settings.shared.home.seriesMetadata[parts[1]], meta.type == type { return meta }
        if let saved = LibraryStore.shared.items.first(where: { $0.id == parts[1] && $0.type == parts[0] }) { return saved.mediaItem }
        if let entry = entries.first { return entry.mediaItem }
        throw AgentError(code: .notFound, message: "Unknown id. Find it with search, library.list or continue.list first.",
                         hint: "search \"<title>\"")
    }

    private func open(_ request: AgentRequest) throws -> [String: Any] {
        let item = try item(request)
        navigator.requestedTab = .home
        navigator.requestedTitle = .init(item: item)
        return ["opening": describe(item)]
    }

    private func back() -> [String: Any] {
        navigator.backRequests &+= 1
        return ["depth": max(0, navigator.openTitles.count - 1)]
    }

    private func librarySet(_ request: AgentRequest) throws -> [String: Any] {
        let item = try item(request)
        guard let saved = request.args["saved"] as? Bool else { throw AgentError(code: .invalidArgument, message: "\"saved\" must be true or false.") }
        if LibraryStore.shared.isSaved(id: item.id, type: item.type.rawValue) != saved { _ = LibraryStore.shared.toggle(item) }
        return ["id": item.agentID, "saved": LibraryStore.shared.isSaved(id: item.id, type: item.type.rawValue)]
    }

    // MARK: Playing

    private func play(_ request: AgentRequest) async throws -> [String: Any] {
        let item = try item(request)
        let season = try request.optionalInt("season"), episode = try request.optionalInt("episode")
        let rows = WatchHistory.shared.continueWatching + WatchHistory.shared.entries
        let entry = rows.first { $0.itemID == item.id && $0.mediaType == item.type.rawValue && (season == nil || $0.season == season) && (episode == nil || $0.episode == episode) }
        // A finished download needs no source at all.
        if let download = DownloadManager.shared.playableDownload(itemID: item.id, mediaType: item.type.rawValue,
                                                                  season: season ?? entry?.season, episode: episode ?? entry?.episode) {
            DownloadManager.shared.play(download.id)
            return ["starting": describe(item), "from": "download"]
        }
        guard let entry else {
            navigator.requestedTab = .home
            navigator.requestedTitle = .init(item: item)
            throw AgentError(code: .needsSource, message: "Nothing to resume. Its page is open; choose a source.",
                             hint: "sources.list \(item.agentID)\(season.map { " season=\($0)" } ?? "")\(episode.map { " episode=\($0)" } ?? "")")
        }
        let coordinator = ResumePlaybackCoordinator.shared
        var missing = false
        coordinator.play(entry, startOver: false, item: item) { missing = true }
        let finished = try await AgentWait.until(coordinator.$startingKey, timeout: 25) {
            coordinator.startingKey != entry.id
        }
        try requireProfile()
        guard finished else { throw AgentError(code: .notReady, message: "Still resolving. Check player.state before retrying.") }
        let outcome = !missing && PlayerBridge.shared.nowPlaying?.key == entry.id
        guard outcome else {
            if PlayerBridge.shared.resumePicker != nil {
                throw AgentError(code: .needsSource, message: "Choose another source or retry the release in the open Sources picker.")
            }
            navigator.requestedTab = .home
            navigator.requestedTitle = .init(item: item)
            throw AgentError(code: .needsSource, message: ResumePlaybackCoordinator.shared.errorMessage
                             ?? "No remembered source. Its page is open; choose a source.", hint: "sources.list \(item.agentID)")
        }
        return ["starting": describe(item), "from": "remembered source"]
    }

    private func control(_ command: PlaybackControlCommand) throws -> [String: Any] {
        guard let sample = PlayerBridge.shared.playbackControlSample else {
            throw AgentError(code: .noPlayer, message: "Nothing is playing.")
        }
        guard sample.ready else { throw AgentError(code: .notReady, message: "The player is still starting.") }
        guard PlayerBridge.shared.applyPlaybackControl(command, sessionID: sample.sessionID) else {
            throw AgentError(code: .failed, message: "The player did not accept the command.")
        }
        return ["applied": true, "title": AgentRedactor.clean(PlayerBridge.shared.nowPlaying?.title ?? "")]
    }

    private func waitForState(_ request: AgentRequest) async throws -> [String: Any] {
        let seconds = try request.args["timeout"] == nil ? 10.0 : request.number("timeout")
        let targets = ["route", "playing", "download"].filter { request.args[$0] != nil }
        guard (0.1...30).contains(seconds), targets.count == 1 else {
            throw AgentError(code: .invalidArgument, message: "Choose route, playing or download and a timeout of 0.1 to 30 seconds.")
        }
        let met: Bool
        if let raw = try request.optionalString("download") {
            let queue = DownloadManager.shared
            guard let id = UUID(uuidString: raw), queue.items.contains(where: { $0.id == id }),
                  let status = DownloadState(rawValue: try request.string("status")) else {
                throw AgentError(code: .notFound, message: "Choose a download from downloads.list.", hint: "downloads.list")
            }
            met = try await AgentWait.until(queue.$items, timeout: seconds) {
                queue.items.first { $0.id == id }?.state == status
            }
            try requireProfile()
            var out: [String: Any] = ["matched": met]
            if let item = queue.items.first(where: { $0.id == id }) {
                out["download"] = ["id": id.uuidString, "status": item.state.rawValue, "received": item.bytesReceived,
                                   "percent": Int((item.progress * 100).rounded())] as [String: Any]
            } else { out["download"] = NSNull() }
            return out
        } else if let name = try request.optionalString("route") {
            guard let route = AppTab(rawValue: name) else { throw AgentError(code: .notFound, message: "Unknown route.") }
            met = try await AgentWait.until(navigator.$tab, timeout: seconds) { self.navigator.tab == route }
        } else {
            let running = try request.bool("playing")
            let bridge = PlayerBridge.shared
            met = try await AgentWait.until(bridge.telemetryPublisher, timeout: seconds) {
                let sample = bridge.playbackControlSample
                return (sample?.ready == true && sample?.paused == false && sample?.buffering == false) == running
            }
        }
        try requireProfile()
        return ["matched": met, "state": state()]
    }

    private func seek(_ request: AgentRequest) throws -> [String: Any] {
        guard let sample = PlayerBridge.shared.playbackControlSample else {
            throw AgentError(code: .noPlayer, message: "Nothing is playing.")
        }
        let target: Double
        if request.args["by"] != nil { target = sample.position + (try request.number("by")) }
        else { target = try request.number("seconds") }
        let upper = sample.duration > 0 ? max(0, sample.duration - 1) : target
        let clamped = min(max(0, target), max(0, upper))
        return try control(PlaybackControlCommand(position: clamped)).merging(["seconds": clamped]) { _, new in new }
    }
}

extension MediaItem {
    /// Stable across launches: the type and the catalog id.
    var agentID: String { "\(type.rawValue)/\(id)" }
}

extension SettingsRoute {
    static let agentPages: [(name: String, route: SettingsRoute)] = [
        ("playback", .playback), ("sources", .sources), ("subtitles", .subtitles), ("appearance", .appearance),
        ("profiles", .profiles), ("notifications", .notifications), ("integrations", .integrations), ("privacy", .privacy),
        ("about", .about), ("debrid", .debrid), ("addons", .addons), ("streams", .streams), ("media-servers", .mediaServers),
        ("plugins", .plugins), ("skip-sources", .skipSources), ("content-discovery", .contentDiscovery), ("home", .home),
        ("continue-watching", .continueWatching), ("posters", .posters), ("meta", .meta), ("downloads", .downloads),
        ("advanced", .advanced), ("backup", .backup), ("tracking", .tracking), ("licenses", .licenses),
    ]
}
