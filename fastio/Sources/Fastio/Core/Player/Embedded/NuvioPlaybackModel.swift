// Swift adaptation of Nuvio Desktop 0.1.45-beta Mac controls. GPL-3.0. Fastio, 2026-12-26.
// PlayerLayout.kt, PlayerTimeline.kt, PlayerControlActions.kt and
// ParentalGuideRepository.kt. See fastio/Notices/NuvioDesktop.
import AppKit
import Foundation
import Observation

/// The Mac overlay is laid out in window points. Only the final three
/// fractions cross into mpv's backing-pixel coordinate space.
struct NuvioPlayerMetrics: Equatable {
    let viewport: CGSize
    let inset, vertical, title, episode, time, topEdge, bottom: CGFloat

    init(_ size: CGSize) {
        let width = size.width.isFinite ? max(1, size.width) : 1
        let height = size.height.isFinite ? max(1, size.height) : 1
        viewport = CGSize(width: width, height: height)
        switch width {
        case 1440...:
            (inset, vertical, title, episode, time, topEdge, bottom) = (28, 28, 28, 16, 18, 44, 28)
        case 1024...:
            (inset, vertical, title, episode, time, topEdge, bottom) = (24, 24, 24, 15, 18, 42, 24)
        case 768...:
            (inset, vertical, title, episode, time, topEdge, bottom) = (20, 20, 22, 14, 15, 40, 20)
        case 540...:
            (inset, vertical, title, episode, time, topEdge, bottom) = (20, 16, 18, 14, 12, 38, 12)
        default:
            (inset, vertical, title, episode, time, topEdge, bottom) = (12, 12, 17, 13, 12, 34, 10)
        }
    }

    var compact: Bool { viewport.width < 768 }
    var scale: CGFloat { compact ? 0.90 : 1 }
    var centerY: CGFloat { viewport.height / 2 }
    var icon: CGFloat { compact ? 20 : 24 }
    var sidePadding: CGFloat { compact ? (viewport.width < 540 ? 8 : 11) : 12 }
    var playPadding: CGFloat { sidePadding }
    /// Preferred pitch between adjacent button centres in the bottom row.
    var centerOffset: CGFloat { icon + sidePadding + playPadding + 10 }
    var barHeight: CGFloat { compact ? (viewport.width < 540 ? 46 : 52) : 48 }
    var railHeight: CGFloat { 10 }
    var railY: CGFloat { max(0, viewport.height - bottom - barHeight - 16 - railHeight / 2) }
    var railWidth: CGFloat { max(1, viewport.width - 2 * inset) }
    var metadataBottom: CGFloat { viewport.height - railY + railHeight / 2 + 4 }
    var metadataWidth: CGFloat { min(railWidth, viewport.width * (compact ? 0.62 : 0.59)) }

    /// These two surfaces belong to the OSC. Keep their top-left coordinates
    /// in points here so native buttons and titles stay clear at either scale.
    var seekTarget: CGRect {
        CGRect(x: inset, y: railY - 13 * scale, width: railWidth, height: 24 * scale)
    }

    var upNextFrame: CGRect {
        let desktop = railWidth >= 448 * scale
        let width = min(railWidth, (desktop ? 432 : 384) * scale)
        let height = (desktop ? 90 : 124) * scale
        return CGRect(x: viewport.width - inset - width,
                      y: railY - (desktop ? 57 : 22) * scale - height,
                      width: width, height: height)
    }

    func titleWidth(upNext: Bool) -> CGFloat {
        upNext ? max(0, min(metadataWidth, upNextFrame.minX - inset - 12)) : metadataWidth
    }

    func skipFrame(floating: Bool) -> CGRect {
        if floating {
            // The PiP panel's two native controls use the trailing 82 points.
            return CGRect(x: 10, y: viewport.height - 48, width: min(164, max(0, viewport.width - 114)), height: 38)
        }
        let width = min(184 * scale, max(0, railWidth - metadataWidth - 12))
        let height = 46 * scale
        return CGRect(x: viewport.width - inset - width, y: seekTarget.minY - 12 - height,
                      width: width, height: height)
    }

    func toolbar(locked: Bool) -> [NuvioPlayerAction: CGRect] {
        let gap: CGFloat = compact ? 6 : 10
        var frames: [NuvioPlayerAction: CGRect] = [:]
        let trailing: [NuvioPlayerAction] = locked ? [.lock] : [.lock, .fullscreen, .pip]
        for (index, action) in trailing.enumerated() {
            let x = viewport.width - inset - topEdge - CGFloat(index) * (topEdge + gap)
            frames[action] = CGRect(x: x, y: vertical, width: topEdge, height: topEdge)
        }
        if !locked { frames[.close] = CGRect(x: inset, y: vertical, width: topEdge, height: topEdge) }
        return frames
    }
    var volumeWidth: CGFloat {
        switch viewport.width {
        case 980...: 150
        case 768...: 112
        case 700...: 144
        case 540...: 104
        default: max(46, min(84, viewport.width * 0.17))
        }
    }

    /// A hit target is never sacrificed to fit the clock. At small widths
    /// keep the essential labels and expose every other action in the menu.
    func transport(actions: [NuvioPlayerAction], longClock: Bool) -> NuvioTransportLayout {
        NuvioTransportLayout(metrics: self, actions: actions, longClock: longClock)
    }

    /// The preview follows the pointer on the same rail. Move text only when
    /// its column would intersect the 320 × 180 maximum render footprint.
    func previewLift(_ rail: NuvioPlayerRail?) -> CGFloat {
        guard let rail, let time = rail.previewTime, rail.duration > 0 else { return 0 }
        let available = max(0, railY - 18 * scale - viewport.height * 0.63)
        let half = min(160, available * 8 / 9)
        guard time / rail.duration * railWidth < metadataWidth + half + 12 else { return 0 }
        return min(180, available) + 18
    }

    var fractions: String {
        String(format: "%.8f|%.8f|%.8f", locale: Locale(identifier: "en_US_POSIX"),
               Double(inset / viewport.width), Double(railY / viewport.height), Double(scale / viewport.height))
    }

    static func clock(_ seconds: Double) -> String {
        let total = seconds.isFinite ? Int(min(max(0, seconds), 100_000_000)) : 0
        if total < 3600 { return String(format: "%02d:%02d", total / 60, total % 60) }
        return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }
    static func runtime(position: Double, duration: Double, remaining: Bool) -> String {
        remaining ? "−" + clock(duration - position) : clock(position) + " / " + clock(duration)
    }
    static func nextSpeed(_ current: Double) -> Double {
        [1.0, 1.25, 1.5, 2].first { $0 > current + 0.01 } ?? 1
    }
    static func nextSizing(_ mode: VideoSizing) -> VideoSizing {
        switch mode {
        case .fit: return .zoom
        case .fill, .zoom: return .stretch
        case .stretch: return .fit
        }
    }
}

struct NuvioPlayerChapter: Codable, Equatable, Sendable {
    let time: Double
    let title: String?

    static func load(_ json: String) -> [Self] {
        guard json.utf8.count < 2_097_152, let data = json.data(using: .utf8),
              let all = try? JSONDecoder().decode([Self].self, from: data) else { return [] }
        return all.filter { $0.time >= 0 && $0.time.isFinite }.sorted { $0.time < $1.time }
    }

    static func index(in chapters: [Self], position: Double) -> Int? {
        var lo = 0, hi = chapters.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if chapters[mid].time <= position { lo = mid + 1 } else { hi = mid }
        }
        return lo == 0 ? nil : lo - 1
    }
}

struct NuvioPlayerRail: Equatable {
    let seconds: Double
    let duration: Double
    let hovering: Bool
    let dragging: Bool
    let panel: Bool
    let skipping: Bool
    let holding: Bool
    let hasNext: Bool
    let previewTime: Double?
    init?(_ payload: String) {
        let parts = payload.split(separator: "|", omittingEmptySubsequences: false)
        guard (8...9).contains(parts.count), let position = Double(parts[0]), position.isFinite,
              let length = Double(parts[1]), length.isFinite, length >= 0 else { return nil }
        seconds = min(max(position, 0), length)
        duration = length
        hovering = parts[2] == "1"
        dragging = parts[3] == "1"
        panel = parts[4] == "1"
        skipping = parts[5] == "1"
        holding = parts[6] == "1"
        hasNext = parts[7] == "1"
        if parts.count == 9, !parts[8].isEmpty {
            guard let point = Double(parts[8]), point.isFinite else { return nil }
            previewTime = hovering || dragging ? min(max(point, 0), length) : nil
        } else {
            previewTime = dragging ? seconds : nil
        }
    }
}

struct NuvioWarning: Identifiable, Equatable, Sendable {
    let label: String
    let severity: String
    var id: String { label }

    private struct Guide: Decodable {
        struct Category: Decodable {
            struct Vote: Decodable {
                let severityLevel: String
                let voteCount: Int
            }
            let category: String
            let severityBreakdowns: [Vote]?
        }
        let parentsGuide: [Category]
    }

    static func parse(_ data: Data) -> [Self] {
        guard data.count <= 262_144, let answer = try? JSONDecoder().decode(Guide.self, from: data) else { return [] }
        let labels = [("SEXUAL_CONTENT","Sex & Nudity"), ("VIOLENCE","Violence & Gore"),
                      ("PROFANITY","Profanity"), ("ALCOHOL_DRUGS","Alcohol, Drugs & Smoking"),
                      ("FRIGHTENING_INTENSE_SCENES","Frightening & Intense Scenes")]
        let levels = ["severe","moderate","mild"]
        var warnings: [Self] = []
        for (key, label) in labels {
            guard let votes = answer.parentsGuide.last(where: { $0.category.uppercased() == key })?.severityBreakdowns,
                  let top = votes.filter({ levels.contains($0.severityLevel.lowercased()) }).max(by: { $0.voteCount < $1.voteCount }),
                  top.voteCount > (votes.first { $0.severityLevel.lowercased() == "none" }?.voteCount ?? 0) else { continue }
            warnings.append(Self(label: label, severity: top.severityLevel.capitalized))
        }
        return warnings.sorted {
            (levels.firstIndex(of: $0.severity.lowercased()) ?? 3) < (levels.firstIndex(of: $1.severity.lowercased()) ?? 3)
        }
    }

    static func imdb(_ id: String) -> String? {
        guard let first = id.split(separator: ":").first, (5...16).contains(first.count),
              first.hasPrefix("tt"), first.dropFirst(2).utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return String(first)
    }

    static func load(id: String) async -> [Self] {
        guard let code = imdb(id), let url = URL(string: "https://api.tiffara.com/titles/\(code)/parentsGuide") else { return [] }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false
        guard let (body, reply) = try? await URLSession.shared.data(for: request),
              (reply as? HTTPURLResponse)?.statusCode == 200, !Task.isCancelled else { return [] }
        return parse(body)
    }
}

enum NuvioPlayerAction: String, Identifiable {
    case close, lock, playPause, backward, forward, next, subtitles, audio, chapters
    case sources, episodes, speed, sizing, info, cache, pip, fullscreen, more, timer, volume, mute, runtime
    var id: String { rawValue }
}

/// The OSC owns playback, interaction deadlines and exact hover requests.
/// This is a projection for the native window only. It owns no media engine.
@MainActor @Observable
final class NuvioPlaybackModel {
    /// The overlay delivers one event synchronously to the desktop, then to
    /// its separate menu host. Consume the association in that same delivery
    /// so a later classic player or snapshot never inherits a desktop anchor.
    private static weak var menuOwner: NuvioPlaybackModel?

    static func takeMenuOwner() -> NuvioPlaybackModel? {
        defer { Self.menuOwner = nil }
        return Self.menuOwner
    }

    let identity: PlaybackIdentity
    let session: UUID
    let prefs: PlayerInterfacePreferences
    let timer: PlayerSleepTimer
    let skip = NuvioSkipControl()
    private(set) var sheetOpen = false
    var menuAction: NuvioPlayerAction?
    private(set) var fullscreen = false
    private(set) var upNextDismissed = false
    private(set) var feedback: NuvioPlayerAction?
    @ObservationIgnored private var feedbackTask: Task<Void, Never>?
    @ObservationIgnored weak var player: EmbeddedMPV?
    @ObservationIgnored var onClose: () -> Void = {}
    @ObservationIgnored var hitAreas: [NuvioPlayerAction: CGRect] = [:]
    @ObservationIgnored var pauseTask: Task<Void, Never>?
    @ObservationIgnored var guideTask: Task<Void, Never>?
    @ObservationIgnored private var guideChecked = false
    @ObservationIgnored var currentSize: CGSize = .zero
    @ObservationIgnored var stopped = false
    var rail: NuvioPlayerRail?
    var position: Double = 0
    var buffered: Double = 0
    var speed: Double = 1
    var paused = false
    var visible = true
    var remaining = false
    private(set) var opening = true
    private(set) var openingStatus = "Opening stream"
    private(set) var openingProgress: Double?
    private(set) var volume = 100.0
    private(set) var muted = false
    @ObservationIgnored private var lastActivity: TimeInterval?
    @ObservationIgnored private var lastEditedVolume: Int?
    let details: NuvioPlaybackDetails?
    var locked = false
    var pauseCard = false
    var chaptersShowing = false
    var chapters = [NuvioPlayerChapter]()
    var warnings = [NuvioWarning]()
    var metadata: MediaItem?
    var sizing: VideoSizing

    init(identity: PlaybackIdentity, session: UUID, prefs: PlayerInterfacePreferences,
         timer: PlayerSleepTimer, sizing: VideoSizing, player: EmbeddedMPV?) {
        self.identity = identity
        details = identity.displayDetails.flatMap { $0.matches(identity) ? $0 : nil }
        self.session = session
        self.prefs = prefs
        self.timer = timer
        self.player = player
        self.sizing = sizing
    }

    var chapterIndex: Int? { NuvioPlayerChapter.index(in: chapters, position: rail?.seconds ?? position) }

    /// The OSC transfers Next from the transport to the card when it appears.
    /// Never spend that session's action a second time after a seek or restart.
    var upNextVisible: Bool {
        !opening && identity.nextEpisode != nil && (rail?.duration ?? 0) >= UpNextPreferences.minimumDuration
            && rail?.hasNext == false && !upNextDismissed
            && rail?.panel != true && rail?.dragging != true
    }

    /// Keep the menu's reading order independent of the desktop button pitch.
    var actions: [NuvioPlayerAction] {
        var result: [NuvioPlayerAction] = []
        if rail?.hasNext == true, !upNextDismissed { result.append(.next) }
        result += [.subtitles, .audio]
        let numbered = identity.mediaType == .series && identity.season != nil && identity.episode != nil
        if !identity.itemID.isEmpty, identity.mediaType == .movie || numbered {
            result.append(.sources)
            if numbered { result.append(.episodes) }
        }
        if prefs.chaptersEnabled, !chapters.isEmpty { result.append(.chapters) }
        result += [.info, .playPause, .backward, .forward, .sizing, .speed, .cache, .timer]
        return result
    }

    func transport(_ metrics: NuvioPlayerMetrics) -> NuvioTransportLayout {
        metrics.transport(actions: actions, longClock: (rail?.duration ?? 0) >= 3_600)
    }

    var title: String {
        details?.title ?? metadata?.name ?? identity.nextEpisode?.title ?? identity.title
    }

    var episodeCode: String? {
        guard let season = identity.season, let episode = identity.episode else { return nil }
        return "S\(season) E\(episode)"
    }

    var episodeTitle: String? {
        if let name = details?.episodeTitle { return name }
        return loadedEpisodeTitle
    }
    private var loadedEpisodeTitle: String?
    private var loadedOverview: String?
    var overview: String? { details?.overview ?? loadedOverview ?? metadata?.description }

    private(set) var videoHeight: Int?
    private(set) var videoWidth: Int?
    private(set) var videoFormat: String?
    private(set) var audioCodec: String?
    private(set) var audioChannels: String?

    var technicalText: String {
        let resolution = videoHeight.map { "\($0)p" }
        let dimensions = videoWidth.flatMap { width in videoHeight.map { "\(width)x\($0)" } }
        return [resolution, dimensions, videoFormat, audioCodec, audioChannels].compactMap { $0 }.joined(separator: " ")
    }

    var releaseName: String? { NuvioPlaybackDetails.safeSource(identity.captionRequest?.filename) }
    var badgeMetadata: [String] {
        [releaseName, details?.releaseInfo ?? NuvioPlaybackDetails.safeSource(metadata?.releaseInfo)].compactMap { $0 }
    }

    var pausedSource: String? {
        let result = [releaseName, details?.provider].compactMap { $0 }.joined(separator: "  ·  ")
        return result.isEmpty ? nil : result
    }

    var current: Bool {
        guard !stopped, let sample = PlayerBridge.shared.playbackControlSample else { return false }
        return sample.sessionID == session
    }

    func updateSize(_ size: CGSize) {
        guard size.width > 1, size.height > 1, size != currentSize else { return }
        currentSize = size
        let metrics = NuvioPlayerMetrics(size)
        let hold = prefs.holdToSpeedEnabled ? String(prefs.holdToSpeedValue) : "0"
        let status = prefs.showPlayerLoadingStatus ? "1" : "0"
        player?.setProperty("user-data/fastio-desktop", "\(metrics.fractions)|\(hold)|\(status)")
    }

    func receive(_ event: EmbeddedMPV.Event) {
        guard !stopped else { return }
        switch event.name {
        case "user-data/fastio-next":
            // EmbeddedPlaybackSession owns the countdown and EOF decision.
            // Mirror only a dismissal for this session, using its same parser.
            var action = UpNextAction()
            if !opening, identity.nextEpisode != nil, !upNextDismissed,
               action.request(event.value as? String, session: session) == .dismiss {
                upNextDismissed = true
            }
        case "user-data/fastio-menu":
            if let text = event.value as? String, !text.isEmpty, player != nil {
                Self.menuOwner = self
                setChapters(false, reveal: false)
                clearPause()
            } else {
                if Self.menuOwner === self { Self.menuOwner = nil }
                menuAction = nil
            }
        case "user-data/fastio-skip-prompt":
            skip.update(NuvioSkipInterval(event.value as? String ?? ""))
        case "user-data/fastio-skip-available":
            skip.available = (event.value as? String) == "1"
        case "user-data/fastio-desktop-sheet":
            sheetOpen = (event.value as? String) == "1"
            if sheetOpen { setChapters(false, reveal: false); clearPause() }
        case "user-data/fastio-rail":
            guard let payload = event.value as? String, let update = NuvioPlayerRail(payload), update != rail else { return }
            let wasBusy = rail.map { $0.panel || $0.dragging || $0.hovering } ?? false
            rail = update
            if update.panel { setChapters(false, reveal: false) }
            if update.panel || update.dragging || update.hovering {
                if pauseTask != nil || pauseCard { clearPause() }
            } else if wasBusy && paused {
                updatePause()
            }
        case "user-data/fastio-chapters":
            guard prefs.chaptersEnabled else { return }
            let loaded = NuvioPlayerChapter.load(event.value as? String ?? "")
            if chapters != loaded { chapters = loaded }
            if chapters.isEmpty { setChapters(false, reveal: false) }
        case "user-data/fastio-osc-visible":
            if let active = event.value as? Bool, visible != active {
                visible = active
                skip.setControls(active)
                if !active {
                    lastActivity = nil
                    setChapters(false, reveal: false)
                    clearFeedback()
                    clearPause()
                }
            }
        case "pause":
            guard let active = event.value as? Bool, paused != active else { return }
            paused = active
            updatePause()
        case "time-pos":
            if let value = event.value as? Double, value.isFinite, value >= 0, value != position { position = value }
        case "demuxer-cache-duration":
            if let value = event.value as? Double, value.isFinite, value >= 0, visible, abs(value - buffered) > 0.1 { buffered = value }
        case "speed":
            if let value = event.value as? Double, value.isFinite, value > 0, speed != value { speed = value }
        case "fullscreen":
            if let active = event.value as? Bool, fullscreen != active { fullscreen = active }
        case "width", "height":
            let pixels = (event.value as? Double).flatMap { (1...65_536).contains($0) ? Int($0) : nil }
            if event.name == "height", videoHeight != pixels { videoHeight = pixels }
            if event.name == "width", videoWidth != pixels { videoWidth = pixels }
        case "video-format", "audio-codec-name", "audio-params/hr-channels":
            let value = NuvioPlaybackDetails.safeSource(event.value as? String)
            if event.name == "video-format", videoFormat != value { videoFormat = value }
            if event.name == "audio-codec-name", audioCodec != value { audioCodec = value }
            if event.name == "audio-params/hr-channels", audioChannels != value { audioChannels = value }
        case "volume":
            guard let raw = event.value as? Double, raw.isFinite else { return }
            let value = min(200, max(0, raw))
            if value != volume { volume = value }
        case "mute":
            if let next = event.value as? Bool, muted != next { muted = next }
        case "file-loaded", "paused-for-cache":
            if opening, event.name == "file-loaded" || event.value as? Bool == true,
               openingStatus != "Buffering" { openingStatus = "Buffering" }
        case "cache-buffering-state":
            guard opening, let raw = event.value as? Double, raw.isFinite else { return }
            let next = min(1, max(0, raw / 100))
            if openingProgress != next { openingProgress = next }
        case "playback-restart":
            if opening { opening = false }
            if paused { updatePause() }
            showGuideIfNeeded()
        default: break
        }
    }

    func hits(_ position: CGPoint) -> Bool {
        guard !stopped, visible, !sheetOpen, menuAction == nil, rail?.panel != true else { return false }
        if chaptersShowing { return true }
        if pauseCard { return false }
        if locked { return hitAreas[.lock]?.contains(position) == true }
        return hitAreas.values.contains { $0.contains(position) }
    }

    func press(_ action: NuvioPlayerAction) {
        guard current, let player, !locked || action == .lock else { return }
        if action == .next && (upNextDismissed || rail?.hasNext != true) { return }
        interacted()
        let bridge = PlayerBridge.shared
        switch action {
        case .close: onClose()
        case .lock:
            setChapters(false, reveal: false)
            clearFeedback()
            clearPause()
            locked.toggle()
            player.setProperty("user-data/fastio-lock", locked ? "1" : "0")
        case .playPause: player.scriptMessage("fastio-desktop-action", "toggle")
        case .backward, .forward:
            player.scriptMessage("fastio-desktop-action", action.rawValue)
            showFeedback(action)
        case .next: _ = bridge.agentSession?.advanceFromAgent()
        case .audio: bridge.openPlaybackMenu(.audio, sessionID: session)
        case .subtitles: bridge.openPlaybackMenu(.subtitles, sessionID: session)
        case .sources: bridge.openPlaybackMenu(.sources, sessionID: session)
        case .episodes: bridge.openPlaybackMenu(.episodes, sessionID: session)
        case .chapters: setChapters(!chaptersShowing)
        case .speed: player.scriptMessage("fastio-open-menu", "speed")
        case .sizing:
            let next = NuvioPlayerMetrics.nextSizing(sizing)
            sizing = next
            for (key, value) in next.playerProperties { player.setProperty(key, value) }
            showFeedback(.sizing)
        case .info, .cache: player.scriptMessage("fastio-desktop-action", action.rawValue)
        case .pip:
            clearPause()
            clearFeedback()
            _ = EmbeddedPlayerWindowController.shared.setPictureInPicture(true)
        case .fullscreen: EmbeddedPlayerWindowController.shared.toggleFullscreen()
        case .mute: player.setProperty("mute", muted ? "no" : "yes")
        case .runtime: remaining.toggle()
        case .more, .timer, .volume: break
        }
    }

    private func showFeedback(_ action: NuvioPlayerAction) {
        feedbackTask?.cancel()
        if feedback != action { feedback = action }
        feedbackTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
            self?.feedback = nil
            self?.feedbackTask = nil
        }
    }

    private func clearFeedback() {
        feedbackTask?.cancel()
        feedbackTask = nil
        if feedback != nil { feedback = nil }
    }

    func editVolume(_ value: Double, ended: Bool = false) {
        defer { if ended { lastEditedVolume = nil } }
        guard current, !locked, !sheetOpen, menuAction == nil, !chaptersShowing,
              value.isFinite, let player else { return }
        let target = Int(min(200, max(0, value)).rounded())
        guard lastEditedVolume != target else { return }
        lastEditedVolume = target
        if volume != Double(target) {
            volume = Double(target)
            player.setProperty("volume", String(target))
        }
        if muted, target > 0 {
            muted = false
            player.setProperty("mute", "no")
        }
        pointerActivity()
    }

    func setChapters(_ show: Bool, reveal: Bool = true) {
        guard chaptersShowing != show else { return }
        chaptersShowing = show
        player?.setProperty("user-data/fastio-chapters-open", show ? "1" : "0")
        if !show && reveal { interacted() }
    }

    func select(_ chapter: NuvioPlayerChapter) {
        guard current, !locked, chapters.contains(chapter) else { return }
        _ = PlayerBridge.shared.applyPlaybackControl(.init(position: chapter.time), sessionID: session)
        setChapters(false)
    }

    /// The OSC also sees mouse motion. Keep the explicit activity hint for
    /// stationary controls, but don't enqueue a second script call per pixel.
    func pointerActivity(force: Bool = false) {
        guard !stopped else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if !force, !pauseCard, let lastActivity, now - lastActivity < 0.12 { return }
        lastActivity = now
        if pauseCard || pauseTask != nil { updatePause() }
        player?.scriptMessage("fastio-activity", "")
    }

    func interacted() { pointerActivity() }

    func clearPause() {
        pauseTask?.cancel()
        pauseTask = nil
        if pauseCard { pauseCard = false }
    }

    func updatePause() {
        clearPause()
        guard prefs.pauseOverlayEnabled, paused, !opening, !locked, !stopped,
              menuAction == nil, !sheetOpen, !chaptersShowing, !upNextVisible else { return }
        pauseTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, self.paused, self.current, !self.chaptersShowing, self.visible,
                  self.rail?.panel != true, self.rail?.hovering != true, !self.locked, !self.upNextVisible,
                  self.menuAction == nil, !self.sheetOpen,
                  !EmbeddedPlayerWindowController.shared.isPictureInPicture else { return }
            self.pauseCard = true
            if self.metadata == nil && self.details == nil && !self.identity.itemID.isEmpty && !IsolatedRun.isActive && !SnapshotHarness.isActive {
                let item = MediaItem(id: self.identity.itemID, type: self.identity.mediaType,
                                     name: self.identity.title, poster: self.identity.poster)
                let loader = MetaDetailLoader(item: item)
                await loader.load(settings: .shared)
                guard !Task.isCancelled, self.current, loader.item.id == item.id, loader.item.type == item.type else { return }
                if let season = self.identity.season, let number = self.identity.episode,
                   let video = loader.item.videos?.first(where: { $0.season == season && $0.episode == number }) {
                    self.loadedEpisodeTitle = video.title
                    self.loadedOverview = video.overview
                }
                self.metadata = loader.item
            }
        }
    }

    private func showGuideIfNeeded() {
        guard !guideChecked, prefs.showParentalGuide, !IsolatedRun.isActive, !SnapshotHarness.isActive,
              !identity.itemID.isEmpty, current else { return }
        guideChecked = true
        let code = identity.itemID
        guideTask = Task { [weak self] in
            let rows = await NuvioWarning.load(id: code)
            guard let self, !Task.isCancelled, self.current, !rows.isEmpty, !self.paused else { return }
            self.warnings = rows
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            self.warnings = []
        }
    }

    func teardown() {
        stopped = true
        if Self.menuOwner === self { Self.menuOwner = nil }
        menuAction = nil
        skip.reset()
        clearFeedback()
        clearPause()
        guideTask?.cancel()
        guideTask = nil
        onClose = {}
        hitAreas.removeAll()
    }
}
