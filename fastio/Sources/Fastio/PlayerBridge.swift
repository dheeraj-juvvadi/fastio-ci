import Foundation
import Combine
import Darwin
import AppKit
import os

// MARK: - Playback state
//
// One enum the UI can switch on: `launching` while nvp/mpv start, `buffering`
// once the IPC socket is up but the first `playback-time` has not landed,
// `playing` after it has, `failed` with a human-readable reason otherwise.

enum PlaybackState: Equatable {
    case idle
    case launching
    case buffering
    case playing
    case switchingServer
    case failed(String)

    var isActive: Bool {
        switch self {
        case .idle, .failed: return false
        default: return true
        }
    }

    var label: String {
        switch self {
        case .idle: return "Idle"
        case .launching: return "Starting playback\u{2026}"
        case .buffering: return "Buffering\u{2026}"
        case .playing: return "Playing"
        case .switchingServer: return "Switching server\u{2026}"
        case .failed(let message): return message.isEmpty ? "Playback failed" : message
        }
    }
}

/// Shared telemetry for progress recording and (future) scrobble consumers.
struct PlaybackTelemetry: Equatable, Sendable {
    var sessionID: UUID
    var itemID: String
    var mediaType: String
    var title: String
    var poster: String?
    var season: Int?
    var episode: Int?
    var position: Double
    var duration: Double
    var paused: Bool
    var buffering: Bool
    var readySource: PlaybackSourceAttempt? = nil
}

/// One small mailbox per proxied playback. The session's startup task
/// constructs the mpv adapter, which captures this binding once. Retired
/// event threads can only update their own mailbox, even on a same-key replay.
final class PlaybackBoundaries: Sendable {
    // Socket readers can outlive the session that started them. Only the
    // session and its player own the data, never an inherited task binding.
    private struct Binding: Sendable { weak var source: PlaybackBoundaries? }
    @TaskLocal private static var binding: Binding?
    static var current: PlaybackBoundaries? { binding?.source }

    static func withCurrent<Result>(_ source: PlaybackBoundaries?, _ operation: () -> Result) -> Result {
        $binding.withValue(Binding(source: source), operation: operation)
    }

    private struct State: Sendable {
        var skipEnds: [Double] = []
        var chapterSkipEnds: [Double] = []
        var chapters: [NuvioPlayerChapter] = []
        var packets = PlaybackReserveReport()
        var sentMilliseconds: Set<Double> = []

        func upcoming(position: Double, duration: Double) -> [Double] {
            guard position.isFinite, position >= 0, packets.seconds != nil, !packets.seeking else { return [] }
            let skip = [skipEnds.first { $0 > position }, chapterSkipEnds.first { $0 > position }]
                .compactMap { $0 }.min()
            let index = (NuvioPlayerChapter.index(in: chapters, position: position) ?? -1) + 1
            let chapter = chapters.indices.contains(index) ? chapters[index].time : nil
            // Select the immediate boundaries *before* excluding sent ones.
            // Otherwise a stationary player would walk the whole chapter list.
            return [skip, chapter].compactMap { $0 }.filter {
                (duration <= 0 || $0 < duration) && !sentMilliseconds.contains(($0 * 1000).rounded())
            }
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Reuse the already merged online/local segment message sent to the
    /// OSC. No second IntroDB, AnimeSkip or media request.
    func setSkipSegments(_ body: String) {
        let ends = body.split(separator: "\n").compactMap { line -> Double? in
            let fields = line.split(separator: "|", omittingEmptySubsequences: false)
            guard fields.count == 3, fields[2] == "Intro" || fields[2] == "Recap",
                  let start = Double(fields[0]), let end = Double(fields[1]),
                  start.isFinite, end.isFinite, start >= 0, end > start else { return nil }
            return end
        }.sorted()
        state.withLock { $0.skipEnds = ends }
    }

    func setChapters(_ input: [NuvioPlayerChapter]) {
        let chapters = input.filter { $0.time.isFinite && $0.time >= 0 }.sorted { $0.time < $1.time }
        // The OSC also derives skip segments from container chapter labels.
        let ends = zip(chapters, chapters.dropFirst()).compactMap { chapter, next -> Double? in
            guard let title = chapter.title?.lowercased(), next.time > chapter.time,
                  title.contains("intro") || title.contains("opening") || title.contains("recap")
                    || title == "op" || title.contains("mixed op") else { return nil }
            return next.time
        }
        state.withLock { $0.chapters = chapters; $0.chapterSkipEnds = ends }
    }

    func observePackets(_ seconds: Double?) { state.withLock { $0.packets.observe(seconds) } }
    func seeking(_ value: Bool) { state.withLock { $0.packets.seek(value) } }

    func hasPending(position: Double, duration: Double) -> Bool {
        state.withLock { !$0.upcoming(position: position, duration: duration).isEmpty }
    }

    /// Claim before suspending for IPC. A negative acknowledgement still
    /// counts as a send and a seek back must not trigger another attempt.
    func claim(position: Double, duration: Double, nvpAhead: Double) -> [Double] {
        state.withLock { state in
            guard nvpAhead.isFinite, nvpAhead >= 0, let packets = state.packets.seconds,
                  packets + nvpAhead >= 15 else { return [] }
            let targets = state.upcoming(position: position, duration: duration)
            return targets.filter { state.sentMilliseconds.insert(($0 * 1000).rounded()).inserted }
        }
    }
}

/// Identity captured once at launch, so every later sample is keyed to the
/// session's own title rather than whatever the log line last said.
struct PlaybackIdentity: Equatable, Sendable, Identifiable {
    var itemID: String
    var mediaType: MediaType
    var title: String
    var poster: String?
    var season: Int?
    var episode: Int?
    var resumeSeconds: Double
    var cacheKey: String?
    var nextEpisode: NextEpisodePlan?
    var releaseGroup: EpisodeReleaseGroup? = nil
    var sizeBytes: Int64? = nil
    var durationSeconds: Double? = nil
    var partyRelease: PartyReleaseHint? = nil
    var addonEventID: String? = nil
    var sourceAttempt: PlaybackSourceAttempt? = nil
    var cloudCaptions: CloudCaptionSource?
    var captionRequest: AddonCaptionRequest?
    var sourceCaptions: [AddonCaption] = []
    var scenePreview: ScenePreviewSheet? = nil
    var originalLanguage: String? = nil
    var displayDetails: NuvioPlaybackDetails? = nil
    /// The `DebridLinkCache` key this playback resolved through, so a mid-play
    /// link refresh stores under the same key (season packs: by episode).
    var debridLinkKey: String? = nil
    /// The provider's byte size of the resolved file, kept on every link a
    /// renewal or recovery stores for it. Never the addon's advertised size.
    var debridFileBytes: Int64? = nil
    /// A manual source choice can align a different copy to the saved scene.
    /// Startup retries, quick starts and party playback carry no permission.
    var resumeMatchProfile: UUID? = nil

    var key: String { WatchHistory.key(itemID: itemID, season: season, episode: episode) }
    var id: String { key }
}

@MainActor
final class PlayerBridge: ObservableObject, PlaybackControlling {
    static let shared = PlayerBridge()

    /// Everything needed to mint a fresh link for the same stream once the
    /// signed URL expires mid-playback. The addon endpoint is the general
    /// case; TorBox ids are the direct case.
    struct PlaybackSource: Sendable {
        var addonBase: String?
        var type: String
        var id: String
        var season: Int?
        var episode: Int?
        var matchToken: String?
        var matchName: String?
        var infoHash: String? = nil
        var fileIdx: Int? = nil
        var sizeBytes: Int64? = nil
        var originalVideoID: String? = nil
        var providerID: String? = nil
        var nextEpisode: NextEpisodePlan? = nil
        var durationSeconds: Double? = nil
        /// Details can warm a debrid file before a session exists. This key
        /// names the exact resolved file even when the addon gave no index.
        var preparedCacheKey: String? = nil
        var preparedWarm: PlaybackWarmTarget? = nil
        /// Up next builds its direct-link key before handing the stream to play.
        var directLinkDigest: String? = nil
    }

    /// Progress is never auto-resumed past this fraction of the runtime; a
    /// title this close to the end is treated as "start over".
    nonisolated static let resumeProgressCeiling = 0.85

    @Published private(set) var isRunning = false
    @Published private(set) var state: PlaybackState = .idle
    @Published private(set) var nowPlaying: PlaybackIdentity?
    /// Captured at session creation. A later switch cannot transfer a
    /// resume-on-launch prompt to the newly selected profile.
    var playingProfileID: UUID? { isRunning ? daemonSession?.profileID : nil }
    /// Not @Published: a sample lands every second while a title plays, and
    /// publishing it redrew every view watching the player, the whole app
    /// shell included. Consumers subscribe to `telemetryPublisher` instead.
    private let telemetrySubject = CurrentValueSubject<PlaybackTelemetry?, Never>(nil)
    private(set) var telemetry: PlaybackTelemetry? {
        get { telemetrySubject.value }
        set { telemetrySubject.send(newValue) }
    }
    var telemetryPublisher: AnyPublisher<PlaybackTelemetry?, Never> { telemetrySubject.eraseToAnyPublisher() }
    @Published private(set) var failedIdentity: PlaybackIdentity?
    @Published private(set) var sourceRequestID: UUID?

    private let engine = PlayerEngine()
    struct StartupFallback {
        var alternatives: [(stream: Stream, source: PlaybackSource?)]
        let timeout: Int
        let profile: UUID
    }
    private let automaticStartup = AutomaticSourceStartup()
    private var sourceConfirmation: SourcePlaybackConfirmation?
    private let openingWarm = PlaybackWarmSlot()
    private var trackPrime: Task<Void, Never>?

    /// A one-shot transfer from Resume or a verified season pack. The key
    /// identifies the actual file, including the episode and resolver account.
    struct PreparedLink: Sendable {
        let resolveKey: String
        let playbackKey: String
        let scope: PlaybackSourceAttempt.Scope
        let generation: UInt64
        let entry: DebridLinkEntry
        var byteKeys: ResolvedPlaybackFile.KeySpace = DebridLinkCache.shared.byteKeys

        func matches(resolveKey: String, playbackKey: String, scope: PlaybackSourceAttempt.Scope,
                     generation: UInt64) -> Bool {
            self.generation == generation && self.scope == scope && self.resolveKey == resolveKey
                && self.playbackKey == playbackKey && ResumePlaybackCoordinator.canReuse(entry, for: playbackKey)
        }
    }
    private var preparedLink: PreparedLink?

    /// Only the synchronous play call made by this closure may consume the
    /// link. A retry or unrelated play can never inherit a previous response.
    func withPreparedLink(_ link: PreparedLink?, start: () -> Void) {
        if let link, link.generation != playGeneration || link.scope != .current { return }
        preparedLink = link
        defer { preparedLink = nil }
        start()
    }

    private(set) var playGeneration: UInt64 = 0
    private var resumeRepair: ResumeRepairAttempt?
    private var resumeRefreshInFlight = false
    @Published var resumePicker: ResumeRepairAttempt?
    private var resolveTask: Task<Void, Never>?
    private var siloLease: SiloPlaybackLease?
    private var torrentToken: UUID?

    private func closeTorrent() {
        guard let token = torrentToken else { return }
        torrentToken = nil
        Task { await TorrentEngine.shared.close(token: token) }
    }

    private var daemonSession: (any PlaybackSessionControlling)?
    private var preheatTask: Task<Void, Never>?
    private var nextAdvanceGate = NextEpisodeAdvanceGate()
    /// Consecutive automatic Up next advances ("Are you still watching?").
    private(set) var stillWatching = StillWatchingStreak()
    private let nextSources = NextEpisodePrefetcher()
    private var nextTask: Task<Void, Never>?
    private let seasonPack: SeasonPackAdvance
    /// Why Up next will play what it plays. Internal state only: by the
    /// viewer's choice the Up next card never shows a match reason. Not
    /// published, so it never redraws a view.
    private(set) var nextEpisodeReason: NextEpisodeReason?
    private var continuingFromEOF = false
    @Published var nextPicker: NextEpisodePlan?
    private var nextProfileObserver: AnyCancellable?
    private var activeTimeline: PlaybackTimeline?
    private var pendingTimeline: (key: String, timeline: PlaybackTimeline)?

    private let sessionHooks: PlaybackTestHooks
    private let warmPlayer: WarmPlayer?

    init(sessionHooks: PlaybackTestHooks = PlaybackTestHooks(), seasonPack: SeasonPackAdvance? = nil,
         warmPlayer: WarmPlayer? = nil) {
        self.sessionHooks = sessionHooks
        self.warmPlayer = warmPlayer ?? (sessionHooks.events == nil ? WarmPlayer.shared : nil)
        self.seasonPack = seasonPack ?? SeasonPackAdvance()
        nextProfileObserver = PlaybackSourceAttempt.Scope.observeChanges { [weak self] in
            guard let self else { return }
            pendingTimeline = nil
            cancelUpNext()
            stillWatching.reset()
            if self.sessionHooks.events == nil {
                PlaybackWarmer.shared.stopBrowsing()
                ContinueWatchingPrefetcher.shared.cancel()
                Task { await SpeculativeResolver.shared.cancelPending() }
            }
            if resumeRepair != nil || resumePicker != nil || (state == .launching && resolveTask != nil) { stop() }
        }
    }

    var playbackControlSample: PlaybackControlSample? { daemonSession?.playbackControlSample }

    var agentSession: (any PlaybackSessionControlling)? { daemonSession }

    /// Test seam: fixture sessions (`PlaybackTestHooks.events`) are driven
    /// with mpv events through the active session.
    var activeSessionForTesting: (any PlaybackSessionControlling)? { daemonSession }

    @discardableResult
    func applyPlaybackControl(_ command: PlaybackControlCommand, sessionID: UUID) -> Bool {
        guard command.isValid else { return false }
        return daemonSession?.applyPlaybackControl(command, sessionID: sessionID) ?? false
    }

    // MARK: Playback entry

    func play(
        stream: Stream,
        title: String,
        cloudCaptions: CloudCaptionSource? = nil,
        source: PlaybackSource? = nil,
        itemID: String? = nil,
        mediaType: MediaType? = nil,
        poster: String? = nil,
        season: Int? = nil,
        episode: Int? = nil,
        videoID: String? = nil,
        originalLanguage: String? = nil,
        displayDetails: NuvioPlaybackDetails? = nil,
        startFromBeginning: Bool = false,
        resumeOverride: Bool? = nil,
        replacementPosition: Double? = nil,
        resumeMatchProfile: UUID? = nil,
        timeline: PlaybackTimeline? = nil,
        quickStart: (stream: Stream, source: PlaybackSource?)? = nil,
        startupFallback: StartupFallback? = nil,
        resumeRepair: ResumeRepairAttempt? = nil,
        onSourceConfirmed: (@MainActor (Stream) -> Void)? = nil
    ) {
        let previousGeneration = playGeneration
        let handoff = preparedLink
        preparedLink = nil
        let scope = PlaybackSourceAttempt.Scope.current
        let selectedAttempt = PlaybackSourceAttempt(stream, scope: scope)
        let activityID = videoID ?? (episode == nil && source?.episode == nil ? itemID : nil)
        func configureCaptions(_ identity: inout PlaybackIdentity, for stream: Stream, releaseHints: Bool = true) {
            identity.displayDetails = displayDetails
            identity.resumeMatchProfile = resumeMatchProfile
            identity.sourceAttempt = releaseHints ? selectedAttempt : PlaybackSourceAttempt(stream, scope: scope)
            identity.releaseGroup = releaseHints ? EpisodeReleaseGroup(stream: stream, provider: source?.providerID) : nil
            identity.cloudCaptions = releaseHints ? cloudCaptions : nil
            identity.sourceCaptions = releaseHints ? stream.subtitles ?? [] : []
            identity.scenePreview = stream.scenePreview
            guard let id = activityID, !id.isEmpty else { return }
            let hints = releaseHints ? stream.behaviorHints : nil
            identity.captionRequest = AddonCaptionRequest(type: identity.mediaType.rawValue, videoID: id,
                videoHash: hints?.videoHash, videoSize: hints?.videoSize, filename: hints?.filename)
        }
        let localURL = stream.url.flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .flatMap { $0.isFileURL ? $0 : nil }
        let torrentSettings = Settings.shared.playback.torrent
        let directTorrent = torrentSettings.enabled ? TorrentSource.identity(stream) : nil
        let usesDaemon = localURL == nil && stream.siloSelection == nil && directTorrent == nil
            && !Settings.shared.playback.externalPlayerEnabled
            && (stream.behaviorHints?.proxyHeaders?.request?.isEmpty != false || !Settings.shared.playback.embeddedPlayerEnabled)
        if usesDaemon { warmPlayer?.touch() }
        // Before the new generation clears Up next: an automatic advance to
        // exactly this episode extends the streak, anything else starts over.
        stillWatching.began(StillWatchingStreak.key(itemID: itemID ?? source?.id,
            season: season ?? source?.season, episode: episode ?? source?.episode))
        let destination = WatchHistory.key(itemID: itemID ?? source?.id ?? "", season: season ?? source?.season,
                                           episode: episode ?? source?.episode)
        // Consume a picker intent once. An automatic retry carries its own
        // timeline, while an independent replay of the same row starts fresh.
        let pickerTimeline = pendingTimeline?.key == destination ? pendingTimeline?.timeline : nil
        pendingTimeline = nil
        let playTimeline = timeline ?? pickerTimeline ?? makeTimeline(playbackKey: destination)
        activeTimeline = playTimeline
        let generation = beginPlayGeneration(keeping: destination)
        if sessionHooks.events == nil {
            // TrackAutoSelector will still read the latest selection when it
            // attaches. Prime its profile file while resolving the source.
            if let profile = scope.profile, let id = itemID ?? source?.id,
               (mediaType == .series || source?.type == "series"), Settings.shared.playback.rememberTrackChoices,
               !Settings.shared.playback.externalPlayerEnabled {
                let selectedSeason = season ?? source?.season
                trackPrime = Task {
                    guard !Task.isCancelled else { return }
                    _ = await TrackChoiceMemory.shared.remembered(itemID: id, season: selectedSeason, profileID: profile)
                }
            }
            if !usesDaemon || stream.behaviorHints?.proxyHeaders?.request?.isEmpty == false {
                PlaybackWarmer.shared.stopBrowsing()
                ContinueWatchingPrefetcher.shared.cancel()
            } else {
                PlaybackWarmer.shared.selecting(destination)
                ContinueWatchingPrefetcher.shared.selecting(destination)
            }
            if stream.url != nil || !usesDaemon {
                Task { await SpeculativeResolver.shared.cancelPending() }
            }
        }
        self.resumeRepair = resumeRepair
        if let onSourceConfirmed, let itemID {
            let key = WatchHistory.key(itemID: itemID, season: season, episode: episode)
            sourceConfirmation = SourcePlaybackConfirmation(generation: generation, playbackKey: key, attempt: selectedAttempt) {
                RejectedPlaybackSources.shared.confirmed(selectedAttempt)
                onSourceConfirmed(stream)
            }
        }
        if var plan = startupFallback, plan.profile == Settings.shared.activeProfileID,
           !Settings.shared.playback.externalPlayerEnabled, localURL == nil {
            var retry: (() -> Bool)?
            let policy = Settings.shared.streamSelection
            if !plan.alternatives.isEmpty {
                retry = { [weak self] in
                    guard let self, isCurrentPlay(generation), PlaybackSourceAttempt.Scope.current == scope,
                          Settings.shared.streamSelection == policy, policy.retriesStartup else { return false }
                    guard let index = plan.alternatives.firstIndex(where: {
                        !RejectedPlaybackSources.shared.excludes($0.stream, scope: scope)
                    }) else { return false }
                    let next = plan.alternatives[index]
                    plan.alternatives.removeFirst(index + 1)
                    play(stream: next.stream, title: title, source: next.source, itemID: itemID,
                         mediaType: mediaType, poster: poster, season: season, episode: episode, videoID: videoID,
                         originalLanguage: originalLanguage, displayDetails: displayDetails, startFromBeginning: startFromBeginning,
                         resumeOverride: resumeOverride, replacementPosition: replacementPosition,
                         timeline: playTimeline, startupFallback: plan, onSourceConfirmed: onSourceConfirmed)
                    return true
                }
            }
            automaticStartup.arm(seconds: plan.timeout, retry: retry, success: {}) { [weak self] in
                guard let self, isCurrentPlay(generation) else { return }
                guard Settings.shared.activeProfileID == plan.profile else { stop(); return }
                _ = beginPlayGeneration()
                fail("No matching source started within the selected time.")
            }
        }
        playTimeline.record("source selected")
        // Local files have one policy regardless of remote-player preferences:
        // in-app decoding, no provider resolution, warming or source upgrade.
        if let localURL {
            var identity = makeIdentity(itemID: itemID, mediaType: mediaType, poster: poster,
                season: season, episode: episode, title: title, source: source,
                startFromBeginning: startFromBeginning, resumeOverride: resumeOverride, originalLanguage: originalLanguage, replacementPosition: replacementPosition)
            identity.displayDetails = displayDetails
            identity.resumeMatchProfile = resumeMatchProfile
            beginPlayback(identity: identity)
            startDaemon(url: localURL.absoluteString, identity: identity, source: nil,
                torrentID: nil, fileID: nil, torboxKey: "", originProxy: nil, sourceHint: nil)
            return
        }
        if let (hash, trackers) = directTorrent {
            guard let profile = Settings.shared.activeProfileID else { fail("Select a profile before using peer-to-peer playback."); return }
            let token = UUID()
            torrentToken = token
            var identity = makeIdentity(itemID: itemID, mediaType: mediaType, poster: poster, season: season,
                                        episode: episode, title: title, source: source,
                                        startFromBeginning: startFromBeginning, resumeOverride: resumeOverride, originalLanguage: originalLanguage, replacementPosition: replacementPosition)
            identity.addonEventID = activityID
            configureCaptions(&identity, for: stream)
            beginPlayback(identity: identity)
            resolveTask = Task {
                do {
                    let magnet = try TorrentSource.magnet(hash: hash, trackers: trackers)
                    let result = try await TorrentEngine.shared.prepare(token: token, source: .magnet(magnet),
                        fileIndex: stream.fileIdx, filename: stream.behaviorHints?.filename,
                        options: torrentSettings, root: TorrentEngine.cacheRoot(profile: profile))
                    guard !Task.isCancelled, isCurrentPlay(generation) else {
                        await TorrentEngine.shared.close(token: token)
                        return
                    }
                    guard Settings.shared.activeProfileID == profile, Settings.shared.playback.torrent.enabled else {
                        fail("Peer-to-peer playback was turned off or the profile changed.")
                        return
                    }
                    identity.sizeBytes = Int64(exactly: result.size)
                    identity.partyRelease = PartyReleaseHint(hash: hash, file: Int(result.fileIndex), bytes: identity.sizeBytes)
                    nowPlaying = identity
                    startDaemon(url: result.url.absoluteString, identity: identity, source: nil, torrentID: nil,
                                fileID: nil, torboxKey: "", originProxy: nil, sourceHint: colorHint(for: stream))
                } catch {
                    guard !Task.isCancelled, isCurrentPlay(generation) else { return }
                    fail((error as? TorrentPlaybackError)?.errorDescription ?? "Could not open the torrent stream.")
                }
            }
            return
        }
        if let selected = stream.siloSelection {
            let identity = makeIdentity(itemID: itemID, mediaType: mediaType, poster: poster, season: season,
                                        episode: episode, title: title, source: source,
                                        startFromBeginning: startFromBeginning, resumeOverride: resumeOverride, originalLanguage: originalLanguage, replacementPosition: replacementPosition)
            beginPlayback(identity: identity)
            let profile = Settings.shared.activeProfileID
            resolveTask = Task {
                do {
                    guard let conn = MediaServerStore.shared.connections.first(where: { $0.id == selected.connectionID && $0.enabled }),
                          let token = await Self.readServerToken(conn.id) else { throw SourceServiceError.authentication }
                    guard isCurrentPlay(generation), !Task.isCancelled else { return }
                    guard profile == Settings.shared.activeProfileID,
                          MediaServerStore.shared.connections.contains(where: { $0 == conn && $0.enabled })
                    else { throw SourceServiceError.authentication }
                    let lease = try await SiloAuthorization.shared.client(conn, token: token).prepare(selected)
                    guard isCurrentPlay(generation), !Task.isCancelled else { lease.stop(); return }
                    guard profile == Settings.shared.activeProfileID,
                          MediaServerStore.shared.connections.contains(where: { $0.id == conn.id && $0.enabled }),
                          let url = lease.url else {
                        lease.stop()
                        fail("The Silo connection changed before playback started.")
                        return
                    }
                    siloLease = lease
                    startDaemon(url: url.absoluteString, identity: identity, source: nil,
                                torrentID: nil, fileID: nil, torboxKey: "", originProxy: nil, sourceHint: nil,
                                requestHeaders: lease.client.credential.headers)
                } catch {
                    guard isCurrentPlay(generation), !Task.isCancelled else { return }
                    fail((error as? SourceServiceError)?.errorDescription ?? "Silo could not prepare the selected version.")
                }
            }
            return
        }
        let trimmedURL = stream.url?.trimmingCharacters(in: .whitespacesAndNewlines)
        if Settings.shared.playback.externalPlayerEnabled,
           let urlString = trimmedURL,
           !urlString.isEmpty,
           let target = URL(string: urlString) {
            ExternalPlayerLauncher.shared.open(target)
            apply(state: .idle)
            return
        }
        if let url = trimmedURL, !url.isEmpty {
            activeTimeline?.record("link cached / addon URL")
            var resolved = source ?? fallbackSource(stream: stream, url: url)
            resolved?.infoHash = stream.infoHash
            resolved?.fileIdx = stream.debridFileIdx
            resolved?.sizeBytes = stream.exactSizeBytes
            var identity = makeIdentity(
                itemID: itemID, mediaType: mediaType, poster: poster,
                season: season, episode: episode, title: title,
                source: resolved, startFromBeginning: startFromBeginning, resumeOverride: resumeOverride,
                originalLanguage: originalLanguage, replacementPosition: replacementPosition, linkStream: stream
            )
            identity.addonEventID = activityID
            configureCaptions(&identity, for: stream)
            identity.partyRelease = PartyReleaseHint(hash: stream.infoHash, file: stream.debridFileIdx, bytes: stream.exactSizeBytes)
            if let quickStart, Settings.shared.playback.embeddedPlayerEnabled,
               let pickKey = identity.cacheKey, QuickStart.isLinkStream(stream),
               quickStart.stream.availability.canStartAutomatically,
               !RejectedPlaybackSources.shared.excludes(quickStart.stream, scope: scope),
               let quickURL = QuickStart.linkURL(quickStart.stream), quickURL != url {
                var quickSource = quickStart.source ?? fallbackSource(stream: quickStart.stream, url: quickURL)
                quickSource?.infoHash = quickStart.stream.infoHash
                quickSource?.fileIdx = quickStart.stream.debridFileIdx
                quickSource?.sizeBytes = quickStart.stream.exactSizeBytes
                var quickIdentity = makeIdentity(
                    itemID: itemID, mediaType: mediaType, poster: poster,
                    season: season, episode: episode, title: title,
                    source: quickSource, startFromBeginning: startFromBeginning, resumeOverride: resumeOverride,
                    originalLanguage: originalLanguage, replacementPosition: identity.resumeSeconds, linkStream: quickStart.stream
                )
                quickIdentity.addonEventID = activityID
                configureCaptions(&quickIdentity, for: quickStart.stream, releaseHints: false)
                quickIdentity.partyRelease = nil // The automatic upgrade can change the cut during playback.
                if let quickKey = quickIdentity.cacheKey, quickKey != pickKey {
                    activeTimeline?.record("quick start; upgrade to \(stream.quality ?? "pick")")
                    let torboxKey = torboxAPIKey()
                    let quality = stream.quality
                    let upgrade = UpgradeTarget(url: url, cacheKey: pickKey,
                                                sizeBytes: identity.sizeBytes, sourceAttempt: identity.sourceAttempt,
                                                scenePreview: identity.scenePreview,
                                                label: quality == "2160p" ? "4K" : (quality ?? "your pick"),
                                                resolveKey: UpgradeTarget.resolveKey(for: stream, season: identity.season,
                                                                                     episode: identity.episode,
                                                                                     torboxKey: torboxKey))
                    beginPlayback(identity: quickIdentity)
                    startDaemon(
                        url: quickURL, identity: quickIdentity, source: quickSource,
                        torrentID: nil, fileID: nil,
                        torboxKey: torboxKey, originProxy: originProxy(),
                        sourceHint: colorHint(for: quickStart.stream), upgrade: upgrade
                    )
                    return
                }
            }
            beginPlayback(identity: identity)
            startDaemon(
                url: url, identity: identity, source: resolved,
                torrentID: nil, fileID: nil,
                torboxKey: torboxAPIKey(), originProxy: originProxy(),
                sourceHint: colorHint(for: stream), requestHeaders: stream.behaviorHints?.proxyHeaders?.request ?? [:]
            )
            return
        }
        if let selection = stream.debridSelection(season: season ?? source?.season, episode: episode ?? source?.episode) {
            var preview = source
            preview?.infoHash = selection.hash
            preview?.fileIdx = selection.fileIdx
            preview?.sizeBytes = selection.sizeBytes
            var identity = makeIdentity(
                itemID: itemID, mediaType: mediaType, poster: poster,
                season: season, episode: episode, title: title,
                source: source, startFromBeginning: startFromBeginning, resumeOverride: resumeOverride, originalLanguage: originalLanguage, replacementPosition: replacementPosition
            )
            identity.addonEventID = activityID
            configureCaptions(&identity, for: stream)
            identity.partyRelease = PartyReleaseHint(hash: selection.hash, file: selection.fileIdx, bytes: selection.sizeBytes)
            identity.sizeBytes = selection.sizeBytes
            // Until the provider confirms the file, an unindexed season pack
            // has no byte identity. Never publish a provisional hash/-/-.
            identity.cacheKey = nil
            beginPlayback(identity: identity)
            resolveTorrent(
                selection: selection, title: title, identity: identity, previewSource: preview,
                torboxKey: torboxAPIKey(), originProxy: originProxy(),
                sourceHint: colorHint(for: stream), generation: generation,
                handoff: handoff, previousGeneration: previousGeneration
            )
            return
        }
        fail("This stream has neither a playable URL nor a torrent hash.")
    }

    nonisolated private static func readServerToken(_ id: UUID) async -> String? {
        guard !Task.isCancelled else { return nil }
        return SourceCredentialVault.read(id.uuidString)
    }

    /// Warm a link the user is likely to play: nvp walks its redirect once,
    /// pins the CDN host, reads the head and Cues, and parks a connection at
    /// the resume point. Same identity as `play`, so the click finds it.
    /// Link streams only (no provider call is made here); never while playing.
    func warm(
        stream: Stream,
        source: PlaybackSource?,
        itemID: String?,
        mediaType: MediaType?,
        season: Int?,
        episode: Int?,
        startFromBeginning: Bool = false
    ) {
        let scope = PlaybackSourceAttempt.Scope.current
        guard stream.availability.canStartAutomatically, !RejectedPlaybackSources.shared.excludes(stream, scope: scope),
              !isRunning, !Settings.shared.playback.externalPlayerEnabled,
              !(Settings.shared.playback.torrent.enabled && TorrentSource.identity(stream) != nil),
              let url = QuickStart.linkURL(stream) else {
            PlaybackWarmer.shared.submit(nil)
            return
        }
        if var prepared = source?.preparedWarm {
            let row = WatchHistory.key(itemID: itemID ?? source?.id ?? "", season: season ?? source?.season,
                                       episode: episode ?? source?.episode)
            guard prepared.scope == scope, prepared.playbackKey == row, prepared.url == url,
                  prepared.key == source?.preparedCacheKey, nowPlaying?.cacheKey != prepared.key else {
                PlaybackWarmer.shared.submit(nil)
                return
            }
            if startFromBeginning { prepared.at = 0 }
            PlaybackWarmer.shared.submit(prepared)
            return
        }
        var resolved = source ?? fallbackSource(stream: stream, url: url)
        resolved?.infoHash = stream.infoHash
        resolved?.fileIdx = stream.debridFileIdx
        resolved?.sizeBytes = stream.exactSizeBytes
        let identity = makeIdentity(
            itemID: itemID, mediaType: mediaType, poster: nil,
            season: season, episode: episode, title: "",
            source: resolved, startFromBeginning: startFromBeginning,
            resumeOverride: startFromBeginning ? nil : true, linkStream: stream
        )
        guard let key = identity.cacheKey, nowPlaying?.cacheKey != key else {
            PlaybackWarmer.shared.submit(nil)
            return
        }
        PlaybackWarmer.shared.submit(.init(kind: .details, scope: scope, key: key, url: url,
            at: identity.resumeSeconds, durationSeconds: identity.durationSeconds, sizeBytes: identity.sizeBytes,
            playbackKey: identity.key))
    }

    private func cancelUpNext(keeping playbackKey: String? = nil) {
        continuingFromEOF = false
        nextTask?.cancel()
        nextTask = nil
        if sessionHooks.events == nil, let choice = seasonPack.choice,
           choice.plan.playbackKey != playbackKey, let key = seasonPack.issuedWarmKey {
            let cutoff = ContinuousClock.now
            Task { await NvpDaemonClient.shared.discardNext(key: key, issuedBefore: cutoff) }
        }
        seasonPack.reset()
        if nextEpisodeReason != nil { nextEpisodeReason = nil }
        nextSources.reset(keeping: playbackKey)
        nextAdvanceGate = NextEpisodeAdvanceGate()
        if nextPicker != nil { nextPicker = nil }
    }

    /// A clicked Next still resolving survives the natural end that follows.
    /// Nothing is started here: without a pending Next the end stays a plain
    /// finish, and a close or quit still cancels everything.
    private func keepClickedNextAcrossEnd() {
        if nextTask != nil { continuingFromEOF = true }
    }

    private func playNextEpisode(identity: PlaybackIdentity, generation: UInt64, automatic: Bool) {
        guard let plan = identity.nextEpisode, nextAdvanceGate.allow(plan, now: Date()) else { return }
        stillWatching.advancing(to: StillWatchingStreak.key(itemID: plan.itemID, season: plan.season,
                                                            episode: plan.episode), automatic: automatic)
        let scope = PlaybackSourceAttempt.Scope.current
        if let local = DownloadManager.shared.playableDownload(itemID: plan.itemID, mediaType: plan.mediaType,
                                                               season: plan.season, episode: plan.episode) {
            Task { [weak self] in
                guard self?.isCurrentPlay(generation) == true, PlaybackSourceAttempt.Scope.current == scope else { return }
                DownloadManager.shared.play(local.id, startFromBeginning: true)
            }
            return
        }
        nextTask = Task { [weak self] in
            guard let self, !Task.isCancelled, isCurrentPlay(generation), scope == .current else { return }
            // Season pack first: the next file of the torrent already playing.
            if let choice = await seasonPack.awaitChoice(for: plan, scope: scope) {
                guard !Task.isCancelled, isCurrentPlay(generation), PlaybackSourceAttempt.Scope.current == scope else { return }
                if await playFromSeasonPack(choice, prior: identity.releaseGroup, originalLanguage: identity.originalLanguage,
                                            generation: generation, scope: scope) {
                    return
                }
            }
            await playNextDiscoveredSource(plan, prior: identity.releaseGroup, generation: generation, scope: scope,
                                           originalLanguage: identity.originalLanguage)
        }
    }

    private func playNextDiscoveredSource(_ plan: NextEpisodePlan, prior: EpisodeReleaseGroup?, generation: UInt64,
                                          scope: PlaybackSourceAttempt.Scope, originalLanguage: String? = nil) async {
        guard !Task.isCancelled, isCurrentPlay(generation), PlaybackSourceAttempt.Scope.current == scope else { return }
        let choice = await nextSources.choice(plan, prior: prior)
        guard !Task.isCancelled, isCurrentPlay(generation), PlaybackSourceAttempt.Scope.current == scope else { return }
        guard let row = choice?.row else {
            stop()
            if nextPicker != plan { nextPicker = plan }
            return
        }
        var source = Self.nextSource(row, plan: plan)
        source.nextEpisode = plan.followingForPlayback(profileID: scope.profile)
        let video = plan.video
        let item = plan.item
        play(stream: row.stream, title: plan.title, source: source, itemID: plan.itemID, mediaType: .series,
             poster: plan.poster, season: plan.season, episode: plan.episode, videoID: plan.videoID,
             originalLanguage: originalLanguage, startFromBeginning: true, onSourceConfirmed: { _ in
                 guard let profile = scope.profile, PlaybackSourceAttempt.Scope.current == scope else { return }
                 Task { await StreamSourceMemory.shared.remember(row, item: item, video: video, profileID: profile) }
             })
    }

    nonisolated static func nextSource(_ row: ScoredStream, plan: NextEpisodePlan) -> PlaybackSource {
        PlaybackSource(addonBase: row.addonBase, type: plan.mediaType, id: plan.itemID,
            season: plan.season, episode: plan.episode, matchToken: nil, matchName: row.stream.name,
            infoHash: row.stream.infoHash, fileIdx: row.stream.debridFileIdx, sizeBytes: row.stream.exactSizeBytes,
            originalVideoID: plan.videoID, providerID: row.providerID,
            durationSeconds: plan.video.runtime.flatMap { $0 > 0 ? Double($0) * 60 : nil },
            directLinkDigest: ResolvedPlaybackFile.linkDigest(row.stream))
    }

    /// Plays the pack file through the ordinary torrent path: its link is in
    /// `DebridLinkCache` under the by-episode key, so `resolveTorrent` starts it
    /// with no TorBox call and keeps the torrent and file IDs. False leaves the
    /// caller on the discovery path.
    private func playFromSeasonPack(_ choice: SeasonPackAdvance.Choice, prior: EpisodeReleaseGroup?,
                                    originalLanguage: String?, generation: UInt64,
                                    scope: PlaybackSourceAttempt.Scope) async -> Bool {
        let (pack, file, plan) = (choice.pack, choice.file, choice.plan)
        let stream = pack.stream(for: file, bingeGroup: prior?.name)
        // Peer-to-peer mode would stream the hash itself instead of the pack file.
        guard !(Settings.shared.playback.torrent.enabled && TorrentSource.identity(stream) != nil) else { return false }
        var link: DebridLinkEntry
        do {
            let key = pack.linkKey(for: plan)
            let prepared = await SpeculativeResolver.shared.preparedLink(for: key, playbackKey: plan.playbackKey)
            guard !Task.isCancelled, isCurrentPlay(generation), PlaybackSourceAttempt.Scope.current == scope,
                  seasonPack.ready(for: plan, scope: scope) != nil else { return false }
            if let prepared, prepared.torrentID == pack.torrentID, prepared.fileID == file.id,
               ResumePlaybackCoordinator.canReuse(prepared, for: plan.playbackKey) {
                link = prepared
            } else {
                link = try await seasonPack.link(for: choice)
            }
        } catch {
            return false
        }
        guard !Task.isCancelled, isCurrentPlay(generation), PlaybackSourceAttempt.Scope.current == scope,
              seasonPack.ready(for: plan, scope: scope) != nil else { return false }
        // The verified pack and provider file prove the episode even for
        // older links written before the cache included a playback key.
        if link.playbackKey == nil { link.playbackKey = plan.playbackKey }
        if link.sizeBytes == nil { link.sizeBytes = file.sizeBytes }
        var source = PlaybackSource(addonBase: nil, type: plan.mediaType, id: plan.itemID,
            season: plan.season, episode: plan.episode, matchToken: nil, matchName: file.name,
            infoHash: pack.hash, fileIdx: nil, sizeBytes: stream.exactSizeBytes)
        source.originalVideoID = plan.videoID
        source.providerID = prior?.provider
        source.durationSeconds = plan.video.runtime.flatMap { $0 > 0 ? Double($0) * 60 : nil }
        source.nextEpisode = plan.followingForPlayback(profileID: scope.profile)
        activeTimeline?.record("season pack next")
        let prepared = PreparedLink(resolveKey: pack.linkKey(for: plan), playbackKey: plan.playbackKey,
                                    scope: scope, generation: generation, entry: link, byteKeys: seasonPack.byteKeys)
        withPreparedLink(prepared) {
            play(stream: stream, title: plan.title, source: source, itemID: plan.itemID, mediaType: .series,
                 poster: plan.poster, season: plan.season, episode: plan.episode, videoID: plan.videoID,
                 originalLanguage: originalLanguage, startFromBeginning: true)
        }
        // After `play`: its new generation resets the advance state. A play
        // that already failed synchronously had its chance at the fallback;
        // arming now would hand this plan to some later failure.
        if state.isActive { seasonPack.armFallback(plan: plan, prior: prior, scope: scope) }
        return true
    }

    func stop() {
        pendingTimeline = nil
        stopPreparation()
        if sessionHooks.events == nil, isRunning {
            PlaybackWarmer.shared.stopBrowsing()
            ContinueWatchingPrefetcher.shared.cancel()
            Task { await SpeculativeResolver.shared.cancelPending() }
        }
        if resumePicker != nil { resumePicker = nil }
        resumeRepair = nil
        resumeRefreshInFlight = false
        cancelUpNext()
        stillWatching.reset()
        automaticStartup.cancel()
        playGeneration &+= 1
        resolveTask?.cancel()
        resolveTask = nil
        daemonSession?.stop()
        daemonSession = nil
        if failedIdentity != nil { failedIdentity = nil }
        if sessionHooks.events == nil { engine.stop(reason: "stop requested") }
        apply(state: .idle)
    }

    /// Synchronous last-chance write for `NSApplication.willTerminate`, before
    /// `Settings.flushPersistence` snapshots the in-memory history.
    func flushProgress() {
        daemonSession?.flushProgress()
    }

    private func beginPlayGeneration(keeping playbackKey: String? = nil) -> UInt64 {
        cancelPreheat()
        stopPreparation()
        if resumePicker != nil { resumePicker = nil }
        resumeRepair = nil
        resumeRefreshInFlight = false
        cancelUpNext(keeping: playbackKey)
        sourceConfirmation = nil
        automaticStartup.cancel()
        closeTorrent()
        siloLease?.stop()
        siloLease = nil
        SubtitleSyncController.shared.detach()
        playGeneration &+= 1
        resolveTask?.cancel()
        resolveTask = nil
        daemonSession?.stopForReplacement()
        daemonSession = nil
        if failedIdentity != nil { failedIdentity = nil }
        return playGeneration
    }

    private func isCurrentPlay(_ generation: UInt64) -> Bool {
        generation == playGeneration
    }

    private func stopPreparation() {
        openingWarm.cancel()
        trackPrime?.cancel()
        trackPrime = nil
    }

    private func beginPlayback(identity: PlaybackIdentity) {
        nowPlaying = identity
        apply(state: .launching)
    }

    private func fail(_ message: String) {
        if sessionHooks.events == nil { engine.stop(reason: "failed: \(message)") }
        log("playback failed: \(message)")
        failedIdentity = nowPlaying
        telemetry = nil
        apply(state: .failed(message))
    }

    func cancelPendingResume() {
        if resumeRepair != nil || resumePicker != nil { stop() }
    }

    func offerResumeSources(_ attempt: ResumeRepairAttempt) {
        guard PlaybackSourceAttempt.Scope.current == attempt.context.scope else { return }
        stop()
        resumePicker = attempt
    }

    @discardableResult
    func retryResumeRelease(_ id: UUID) -> Bool {
        guard let attempt = resumePicker, attempt.id == id, attempt.context.canRetry else { return false }
        // This is an explicit retry. Keep the negative measurement until nvp
        // rechecks it, and only clear the link rejection on confirmed playback.
        attempt.context.start(attempt.stream, mintedAt: attempt.mintedAt, repairUsed: true, player: self)
        return true
    }

    private func handleStartupPlaceholder(generation: UInt64) -> Bool {
        guard isCurrentPlay(generation), let attempt = resumeRepair else { return false }
        if resumeRefreshInFlight { return true }
        guard PlaybackSourceAttempt.Scope.current == attempt.context.scope else { stop(); return true }
        if attempt.repairUsed || !attempt.context.canRetry {
            offerResumeSources(attempt)
            return true
        }
        resumeRefreshInFlight = true
        apply(state: .launching)
        resolveTask?.cancel()
        resolveTask = Task { [weak self] in
            let fresh = await attempt.context.freshSource(replacing: attempt.stream)
            guard let self, !Task.isCancelled, isCurrentPlay(generation),
                  PlaybackSourceAttempt.Scope.current == attempt.context.scope else { return }
            if let fresh, attempt.context.canRetry {
                attempt.context.start(fresh, mintedAt: Date(), repairUsed: true, player: self)
            } else {
                offerResumeSources(attempt)
            }
        }
        return true
    }

    private func apply(state newState: PlaybackState) {
        if !newState.isActive { cancelPreheat() }
        if !newState.isActive || newState == .playing { stopPreparation() }
        if newState == .playing { resumeRepair = nil; resumeRefreshInFlight = false; seasonPack.clearFallback() }
        // A pack file that fails to start hands over to discovery once.
        if case .failed = newState, let fallback = seasonPack.takeFallback(scope: .current) {
            let generation = playGeneration
            let originalLanguage = nowPlaying?.originalLanguage
            nextTask?.cancel()
            nextTask = Task { [weak self] in
                await self?.playNextDiscoveredSource(fallback.plan, prior: fallback.prior, generation: generation,
                                                     scope: fallback.scope, originalLanguage: originalLanguage)
            }
            return
        }
        if case .failed = newState, let attempt = resumeRepair, attempt.repairUsed {
            offerResumeSources(attempt)
            return
        }
        if case .failed = newState, automaticStartup.failed() { return }
        if newState == .playing { automaticStartup.started() }
        if !newState.isActive {
            // A finish that hands over to the next episode keeps the streak;
            // any other end breaks the chain.
            if newState != .idle || !continuingFromEOF {
                cancelUpNext()
                stillWatching.reset()
                if sessionHooks.events == nil, isRunning {
                    PlaybackWarmer.shared.stopBrowsing()
                    ContinueWatchingPrefetcher.shared.cancel()
                }
            }
            automaticStartup.cancel()
            sourceConfirmation = nil
        }
        // Every write to a published value redraws each view watching the
        // player, so repeated reports of the same state change nothing.
        if state != newState { state = newState }
        if newState.isActive {
            if !isRunning { isRunning = true }
        } else {
            closeTorrent()
            siloLease?.stop()
            siloLease = nil
            SubtitleSyncController.shared.detach()
            if isRunning { isRunning = false }
            if telemetry != nil { telemetry = nil }
            if case .failed = newState { failedIdentity = nowPlaying }
            if nowPlaying != nil { nowPlaying = nil }
        }
    }

    /// Without caller context we can still re-query by UUID if the URL carries
    /// one, which is the common debrid-CDN shape.
    private func fallbackSource(stream: Stream, url: String) -> PlaybackSource? {
        guard let token = URL(string: url)?.lastPathComponent, token.count >= 16 else { return nil }
        return PlaybackSource(
            addonBase: nil,
            type: "movie",
            id: token,
            season: nil,
            episode: nil,
            matchToken: token,
            matchName: stream.name
        )
    }

    // MARK: Identity + resume

    private func makeIdentity(
        itemID: String?,
        mediaType: MediaType?,
        poster: String?,
        season: Int?,
        episode: Int?,
        title: String,
        source: PlaybackSource?,
        startFromBeginning: Bool,
        resumeOverride: Bool?, originalLanguage: String? = nil, replacementPosition: Double? = nil,
        linkStream: Stream? = nil
    ) -> PlaybackIdentity {
        let trimmedItemID = itemID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedItemID = (trimmedItemID?.isEmpty == false ? trimmedItemID : nil)
            ?? source?.id.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? ""
        let resolvedSeason = season ?? source?.season
        let resolvedEpisode = episode ?? source?.episode
        let resolvedType = mediaType
            ?? MediaType(rawValue: source?.type ?? "")
            ?? (resolvedSeason != nil ? .series : .movie)
        let resolvedPoster = poster
        let livePosition = replacementPosition.flatMap { $0.isFinite && $0 >= 0 && !startFromBeginning ? $0 : nil }
        let resume = livePosition ?? resumeSeconds(
            itemID: resolvedItemID,
            season: resolvedSeason,
            episode: resolvedEpisode,
            startFromBeginning: startFromBeginning,
            resumeOverride: resumeOverride
        )
        // Only direct links have a file identity before resolution. Local,
        // peer and leased transports bypass nvp's speculative byte cache.
        let cacheKey = linkStream.map {
            Self.byteCacheKey(itemID: resolvedItemID, season: resolvedSeason, episode: resolvedEpisode,
                              source: source, linkStream: $0)
        } ?? ""
        let prepared = source?.preparedWarm
        let sizeBytes = prepared?.key == cacheKey ? prepared?.sizeBytes : (linkStream?.exactSizeBytes ?? source?.sizeBytes)
        return PlaybackIdentity(
            itemID: resolvedItemID,
            mediaType: resolvedType,
            title: title,
            poster: resolvedPoster,
            season: resolvedSeason,
            episode: resolvedEpisode,
            resumeSeconds: resume,
            cacheKey: cacheKey.isEmpty ? nil : cacheKey,
            nextEpisode: source?.nextEpisode,
            sizeBytes: sizeBytes,
            durationSeconds: source?.durationSeconds, originalLanguage: originalLanguage
        )
    }

    /// Direct-link warms must agree with makeIdentity. An opaque show URL
    /// or an unindexed pack must never give every episode the same key.
    static func byteCacheKey(itemID: String, season: Int?, episode: Int?, source: PlaybackSource?,
                             linkStream: Stream? = nil) -> String {
        let playbackKey = WatchHistory.key(itemID: itemID, season: season, episode: episode)
        if let prepared = source?.preparedWarm, prepared.scope == .current,
           prepared.playbackKey == playbackKey, prepared.key == source?.preparedCacheKey,
           linkStream.map({ QuickStart.linkURL($0) == prepared.url }) != false {
            return prepared.key
        }
        let link = linkStream.flatMap(ResolvedPlaybackFile.linkDigest) ?? source?.directLinkDigest
        return ResolvedPlaybackFile.direct(scope: .current, playbackKey: playbackKey,
            hash: linkStream?.infoHash ?? source?.infoHash, fileIdx: linkStream?.debridFileIdx ?? source?.fileIdx,
            sizeBytes: linkStream?.exactSizeBytes ?? source?.sizeBytes, linkDigest: link)?.cacheKey ?? ""
    }

    func resumeSeconds(
        itemID: String,
        season: Int?,
        episode: Int?,
        startFromBeginning: Bool,
        resumeOverride: Bool?
    ) -> Double {
        guard !startFromBeginning, resumeOverride ?? Settings.shared.playback.alwaysResume, !itemID.isEmpty else { return 0 }
        guard let entry = WatchHistory.shared.entry(itemID: itemID, season: season, episode: episode),
              !entry.isEffectivelyCompleted,
              entry.positionSeconds.isFinite, entry.durationSeconds.isFinite,
              entry.durationSeconds > 0,
              entry.positionSeconds >= WatchHistory.progressStoreThresholdSeconds else { return 0 }
        if WatchHistory.isProgressComplete(
            positionSeconds: entry.positionSeconds,
            durationSeconds: entry.durationSeconds,
            isEnded: false
        ) { return 0 }
        let fraction = entry.positionSeconds / entry.durationSeconds
        guard fraction < Self.resumeProgressCeiling else { return 0 }
        return entry.positionSeconds
    }

    private func resolveTorrent(
        selection: ResolvedPlaybackFile.Selection,
        title: String,
        identity: PlaybackIdentity,
        previewSource: PlaybackSource?,
        torboxKey: String,
        originProxy: String?,
        sourceHint: String?,
        generation: UInt64,
        handoff: PreparedLink?,
        previousGeneration: UInt64
    ) {
        let hash = selection.hash
        guard let provider = Settings.shared.makeDebridProvider() else {
            fail("Torrent \(hash) has no playable URL and no debrid provider is configured.")
            return
        }
        log("resolving torrent \(hash) via \(provider.displayName)")
        let cacheKey = selection.resolveKey(account: (provider as? TorBoxClient)?.cacheAccount)
        let scope = PlaybackSourceAttempt.Scope.current
        let isEpisode = identity.season != nil && identity.episode != nil
        if let handoff, handoff.matches(resolveKey: cacheKey, playbackKey: identity.key, scope: scope,
                                         generation: previousGeneration), isCurrentPlay(generation) {
            activeTimeline?.record("resolved link handoff")
            startResolved(entry: handoff.entry, identity: identity, previewSource: previewSource,
                          torboxKey: torboxKey, originProxy: originProxy, sourceHint: sourceHint,
                          selection: selection, linkKey: cacheKey, byteKeys: handoff.byteKeys)
            return
        }
        resolveTask = Task { [weak self] in
            guard let self, isCurrentPlay(generation), !Task.isCancelled, scope == .current else { return }
            do {
                self.activeTimeline?.record("resolve begin")
                let cached = await SpeculativeResolver.shared.cachedOrPrepared(for: cacheKey, playbackKey: identity.key)
                guard self.isCurrentPlay(generation), !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope else { return }
                if let entry = cached, ResumePlaybackCoordinator.canReuse(entry, for: identity.key) {
                    self.activeTimeline?.record("link cached")
                    self.startResolved(
                        entry: entry, identity: identity, previewSource: previewSource,
                        torboxKey: torboxKey, originProxy: originProxy,
                        sourceHint: sourceHint, selection: selection, linkKey: cacheKey
                    )
                    return
                }

                var torrentID = cached?.torrentID
                var fileID = cached?.fileID
                var fileSize = cached?.sizeBytes
                var packFiles: [DebridFile]?
                if torrentID == nil {
                    // Uncached adds can't play now and count against TorBox's 60/h
                    // uncached-create budget, so refuse them up front. (The answer is
                    // usually already in ResponseCache from the stream list: no call.)
                    guard try await provider.checkCached(hash: hash) else {
                        throw DebridError.api(message: "This torrent isn't cached on \(provider.displayName) yet; pick a cached stream.")
                    }
                    guard self.isCurrentPlay(generation), !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope else { return }
                    var torrent = try await provider.addMagnet(
                        "magnet:?xt=urn:btih:\(hash)&dn=\(self.urlEncoded(title))",
                        name: title
                    )
                    guard !torrent.id.isEmpty else {
                        throw DebridError.unexpectedShape("createtorrent returned no torrent id")
                    }
                    if torrent.files.isEmpty, let fetched = try await provider.torrent(torrentID: torrent.id) {
                        torrent = fetched
                    }
                    if torrent.files.isEmpty {
                        throw DebridError.unexpectedShape("torrent has no file list yet")
                    }
                    torrentID = torrent.id
                    // An episode never falls back to "largest file": in a season
                    // pack that is some other episode.
                    guard let file = await selection.pick(in: torrent.files) else {
                        throw DebridError.unexpectedShape("torrent has no matching video file")
                    }
                    fileID = file.id
                    fileSize = file.sizeBytes
                    if isEpisode { packFiles = torrent.files }
                }
                guard let torrentID else {
                    throw DebridError.unexpectedShape("createtorrent returned no torrent id")
                }
                guard self.isCurrentPlay(generation), !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope else { return }
                let resolved = try await provider.requestDownloadURL(torrentID: torrentID, fileID: fileID)
                guard self.isCurrentPlay(generation), !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope else { return }
                self.activeTimeline?.record("link requestdl")
                let entry = DebridLinkEntry(torrentID: torrentID, fileID: fileID,
                    url: resolved.absoluteString, mintedAt: Date(), playbackKey: identity.key, sizeBytes: fileSize)
                // Publish before opening. Encoding and disk I/O run independently.
                await DebridLinkCache.shared.store(entry, for: cacheKey)
                guard self.isCurrentPlay(generation), !Task.isCancelled, scope == .current else { return }
                self.startResolved(
                    entry: entry, identity: identity, previewSource: previewSource,
                    torboxKey: torboxKey, originProxy: originProxy,
                    sourceHint: sourceHint, selection: selection, linkKey: cacheKey, packFiles: packFiles
                )
            } catch {
                guard self.isCurrentPlay(generation), !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope else { return }
                self.fail("Could not resolve \(hash): \(error.localizedDescription)")
            }
        }
    }

    private func startResolved(
        entry: DebridLinkEntry,
        identity: PlaybackIdentity,
        previewSource: PlaybackSource?,
        torboxKey: String,
        originProxy: String?,
        sourceHint: String?,
        selection: ResolvedPlaybackFile.Selection,
        linkKey: String,
        packFiles: [DebridFile]? = nil,
        byteKeys: ResolvedPlaybackFile.KeySpace = DebridLinkCache.shared.byteKeys
    ) {
        guard let url = QuickStart.linkURL(Stream(url: entry.url)) else {
            fail("The stream link is invalid.")
            return
        }
        if Settings.shared.playback.externalPlayerEnabled, let link = URL(string: url) {
            ExternalPlayerLauncher.shared.open(link)
            apply(state: .idle)
            return
        }
        var identity = identity
        let scope = identity.sourceAttempt?.scope ?? .current
        guard scope == .current else { return }
        let file = ResolvedPlaybackFile.provider(selection, scope: scope, playbackKey: identity.key,
            torrentID: entry.torrentID, fileID: entry.fileID, providerSize: entry.sizeBytes,
            entryPlaybackKey: entry.playbackKey, keys: byteKeys)
        // A legacy link without file proof may still be opened explicitly,
        // but must never adopt another episode's prepared torrent key.
        let bytes = file ?? ResolvedPlaybackFile.direct(scope: scope, playbackKey: identity.key,
            hash: selection.hash, fileIdx: selection.fileIdx, sizeBytes: entry.sizeBytes ?? selection.sizeBytes,
            linkDigest: ResolvedPlaybackFile.linkDigest(Stream(url: url)))
        identity.debridLinkKey = linkKey
        identity.debridFileBytes = entry.sizeBytes.flatMap { $0 > 0 ? $0 : nil }
        identity.cacheKey = bytes?.cacheKey
        identity.sizeBytes = bytes?.sizeBytes
        if nowPlaying != identity { nowPlaying = identity }
        if let fileID = entry.fileID, identity.season != nil, identity.episode != nil {
            seasonPack.prepare(identity: identity, hash: selection.hash, torrentID: entry.torrentID,
                               fileID: fileID, files: packFiles, scope: scope)
        }
        startDaemon(
            url: url,
            identity: identity,
            source: Settings.shared.playback.embeddedPlayerEnabled ? previewSource : nil,
            torrentID: entry.torrentID,
            fileID: entry.fileID,
            torboxKey: torboxKey,
            originProxy: originProxy,
            sourceHint: sourceHint
        )
    }

    nonisolated static func openingTarget(identity: PlaybackIdentity, url: URL,
                                          scope: PlaybackSourceAttempt.Scope) -> PlaybackWarmTarget? {
        guard identity.sourceAttempt.map({ $0.scope == scope }) != false,
              let key = identity.cacheKey, ResolvedPlaybackFile.isValidKey(key),
              identity.resumeSeconds.isFinite, identity.resumeSeconds >= 0,
              let link = QuickStart.linkURL(Stream(url: url.absoluteString)) else { return nil }
        return PlaybackWarmTarget(kind: .opening, scope: scope, key: key, url: link, at: identity.resumeSeconds,
            durationSeconds: identity.durationSeconds, sizeBytes: identity.sizeBytes, playbackKey: identity.key)
    }

    private func cancelPreheat() {
        preheatTask?.cancel()
        preheatTask = nil
    }

    private func preheatUpcoming(_ boundaries: PlaybackBoundaries, sample: PlaybackTelemetry, key: String) {
        guard preheatTask == nil, !sample.paused, !sample.buffering,
              boundaries.hasPending(position: sample.position, duration: sample.duration) else { return }
        let owner = daemonSession is EmbeddedPlaybackSession ? sample.sessionID : nil
        preheatTask = Task(priority: .utility) { [weak self] in
            defer { if !Task.isCancelled { self?.preheatTask = nil } }
            let daemon = NvpDaemonClient.shared
            guard let reserve = await daemon.preheatReserve(key: key, owner: owner),
                  !Task.isCancelled, let control = self?.playbackControlSample,
                  control.ready, control.sessionID == sample.sessionID, !control.buffering, !control.paused else { return }
            for time in boundaries.claim(position: control.position, duration: control.duration, nvpAhead: reserve.seconds) {
                guard !Task.isCancelled else { return }
                await daemon.preheatRange(key: reserve.key, atSeconds: time)
            }
        }
    }

    private func startDaemon(url: String, identity: PlaybackIdentity, source: PlaybackSource?,
                             torrentID: String?, fileID: Int?, torboxKey: String,
                             originProxy: String?, sourceHint: String?, requestHeaders: [String: String] = [:],
                             upgrade: UpgradeTarget? = nil) {
        guard let target = URL(string: url) else { fail("The stream link is invalid."); return }
        let proxied = sessionHooks.events == nil && !target.isFileURL && torrentToken == nil
            && siloLease == nil && requestHeaders.isEmpty
        let boundaries = proxied ? PlaybackBoundaries() : nil
        if proxied, let warm = Self.openingTarget(identity: identity, url: target, scope: .current) {
            PlaybackWarmer.shared.stopBrowsing(keeping: warm)
            ContinueWatchingPrefetcher.shared.cancel(keeping: warm)
            // Start the head/index request in parallel with mpv and its
            // renderer. A cache miss or a busy daemon never delays open.
            openingWarm.start(warm)
        }
        let configuration = engine.playbackConfiguration(title: identity.title, originalLanguage: identity.originalLanguage)
        let generation = playGeneration
        let onStartupPlaceholder: @MainActor () -> Bool = { [weak self] in
            self?.handleStartupPlaceholder(generation: generation) ?? false
        }
        let onState: @MainActor (PlaybackState) -> Void = { [weak self] state in
            guard let self, self.isCurrentPlay(generation) else { return }
            if state == .playing, requestHeaders.isEmpty, self.sessionHooks.events == nil {
                let standalone = self.daemonSession as? DaemonPlaybackSession
                SubtitleSyncController.shared.attach(mediaURL: target, session: generation,
                    socketPath: standalone?.playerSocketPath ?? NvpDaemonClient.embeddedMpvSocketPath)
            }
            self.apply(state: state)
        }
        let onTelemetry: @MainActor (PlaybackTelemetry) -> Void = { [weak self] sample in
            guard let self, self.isCurrentPlay(generation) else { return }
            if self.sourceConfirmation?.observe(sample, generation: generation, scope: .current) == true {
                self.sourceConfirmation = nil
                if let key = identity.debridLinkKey {
                    DebridLinkCache.shared.confirmed(key: key, playbackKey: identity.key, url: target.absoluteString)
                }
            }
            self.telemetry = sample
            self.siloLease?.update(sample)
            if !target.isFileURL, self.playbackControlSample?.ready == true {
                if let boundaries {
                    let key = identity.cacheKey ?? "-/-/\(identity.sizeBytes.map(String.init) ?? "-")"
                    self.preheatUpcoming(boundaries, sample: sample, key: key)
                }
                let reason: NextEpisodeReason?
                let scope = PlaybackSourceAttempt.Scope.current
                if let plan = identity.nextEpisode, self.seasonPack.ready(for: plan, scope: scope) != nil {
                    // The next file of this pack is known: no addon discovery.
                    // Inside the preload window, pre-mint it and warm nvp.
                    let playback = Settings.shared.playback
                    if playback.preloadNextEpisodeSources, !sample.paused, !sample.buffering,
                       playback.upNext.shouldPreload(position: sample.position, duration: sample.duration,
                                                     wait: Settings.shared.streamSelection.discoveryWait) {
                        self.seasonPack.prewarm(for: plan, scope: scope, durationSeconds: identity.durationSeconds)
                    }
                    reason = .samePack
                } else if self.seasonPack.isLookingUp {
                    reason = nil
                } else {
                    reason = self.nextSources.update(identity: identity, sample: sample)
                }
                if self.nextEpisodeReason != reason { self.nextEpisodeReason = reason }
            }
        }
        let onNext: @MainActor () -> Void = { [weak self] in
            guard let self, self.isCurrentPlay(generation) else { return }
            if !target.isFileURL { self.playNextEpisode(identity: identity, generation: generation, automatic: false) }
        }
        let onAutoNext: @MainActor () -> Void = { [weak self] in
            guard let self, self.isCurrentPlay(generation), !target.isFileURL else { return }
            self.playNextEpisode(identity: identity, generation: generation, automatic: true)
        }
        let onNextAtEnd: @MainActor () -> Void = { [weak self] in
            guard let self, self.isCurrentPlay(generation), !target.isFileURL else { return }
            self.continuingFromEOF = true
            self.playNextEpisode(identity: identity, generation: generation, automatic: true)
        }
        let onStillWatching: @MainActor (StillWatching.Outcome) -> Void = { [weak self] outcome in
            guard let self, self.isCurrentPlay(generation) else { return }
            switch outcome {
            case .kept: self.stillWatching.answered()
            case .exited: self.stop()
            }
        }
        let streak = stillWatching.count
        let onAnotherSource: @MainActor () -> Void = { [weak self] in
            guard let self, self.isCurrentPlay(generation) else { return }
            self.automaticStartup.cancel()
            self.sourceRequestID = UUID()
        }
        // The episode really ended (not a close or quit). A Next the viewer
        // already clicked may still be resolving: the end's `.idle` must not
        // cancel it. The click dismissed Up next, so `onNextAtEnd` never fires.
        let onNaturalEnd: @MainActor () -> Void = { [weak self] in
            guard let self, self.isCurrentPlay(generation), !target.isFileURL else { return }
            self.keepClickedNextAcrossEnd()
        }
        if torrentToken != nil || siloLease != nil || target.isFileURL || Settings.shared.playback.embeddedPlayerEnabled {
            let session = EmbeddedPlaybackSession(url: target, identity: identity, source: source,
                torrentID: torrentID, fileID: fileID, torboxKey: torboxKey,
                properties: configuration.properties, script: configuration.script, timeline: activeTimeline,
                requestHeaders: requestHeaders, torrentToken: torrentToken, onState: onState, onTelemetry: onTelemetry,
                onNext: onNext, onNextAtEnd: onNextAtEnd, onStartupPlaceholder: onStartupPlaceholder, onAnotherSource: onAnotherSource, upgrade: upgrade, hooks: sessionHooks)
            session.onNaturalEnd = onNaturalEnd
            session.onAutoNext = onAutoNext
            session.onStillWatching = onStillWatching
            session.autoplayStreak = streak
            daemonSession = session
            PlaybackBoundaries.withCurrent(boundaries) { session.start() }
            return
        }
        let session = DaemonPlaybackSession(url: target, identity: identity, source: source,
            torrentID: torrentID, fileID: fileID, torboxKey: torboxKey,
            properties: configuration.properties, script: configuration.script, timeline: activeTimeline,
            requestHeaders: requestHeaders, onState: onState, onTelemetry: onTelemetry,
            onNext: onNext, onNextAtEnd: onNextAtEnd, onStartupPlaceholder: onStartupPlaceholder, onAnotherSource: onAnotherSource,
            hooks: sessionHooks)
        session.onNaturalEnd = onNaturalEnd
        session.onAutoNext = onAutoNext
        session.onStillWatching = onStillWatching
        session.autoplayStreak = streak
        daemonSession = session
        PlaybackBoundaries.withCurrent(boundaries) { session.start() }
    }

    /// A failed remembered-source lookup may open the picker for the same tap.
    /// An already consumed or dismissed picker can never donate its clock.
    func beginPickerTimeline(playbackKey: String) -> UUID {
        let prior = pendingTimeline?.key == playbackKey ? pendingTimeline?.timeline : nil
        return beginTimeline(playbackKey: playbackKey, intentID: prior?.id ?? UUID(),
                             startedAt: prior?.startedAt ?? .now).id
    }

    func dismissPickerTimeline(_ id: UUID) {
        if pendingTimeline?.timeline.id == id { pendingTimeline = nil }
    }

    func beginTimeline(playbackKey: String, intentID: UUID = UUID(),
                       startedAt: ContinuousClock.Instant = .now) -> PlaybackTimeline {
        if !Settings.shared.playback.externalPlayerEnabled {
            warmPlayer?.prepare()
            engine.prepareConfiguration()
        }
        if sessionHooks.events == nil {
            PlaybackWarmer.shared.selecting(playbackKey)
            ContinueWatchingPrefetcher.shared.selecting(playbackKey)
        }
        let timeline = makeTimeline(playbackKey: playbackKey, intentID: intentID, startedAt: startedAt)
        pendingTimeline = (playbackKey, timeline)
        return timeline
    }

    private func makeTimeline(playbackKey: String, intentID: UUID = UUID(),
                              startedAt: ContinuousClock.Instant = .now) -> PlaybackTimeline {
        let logger = sessionHooks.events == nil ? engine : nil
        let previous = pendingTimeline?.key == playbackKey ? pendingTimeline?.timeline : activeTimeline
        return PlaybackTimeline(playbackKey: playbackKey, reusing: previous,
                                intentID: intentID, startedAt: startedAt) { message in logger?.log(message) }
    }

    func streamsReady(playbackKey: String) {
        if pendingTimeline?.key == playbackKey { pendingTimeline?.timeline.record("streams ready") }
    }

    private func colorHint(for stream: Stream) -> String? {
        let text = [stream.name, stream.title, stream.description]
            .compactMap { $0 }
            .joined(separator: " ")
            .lowercased()
        guard !text.isEmpty else { return nil }
        if hasTag(text, "hdr10+") || hasTag(text, "hdr10") || hasTag(text, "hdr") {
            return "pq:bt2020:10"
        }
        if hasTag(text, "hlg") { return "hlg:bt2020:10" }
        return nil
    }

    private func hasTag(_ text: String, _ tag: String) -> Bool {
        var start = text.startIndex
        while let range = text.range(of: tag, range: start..<text.endIndex) {
            let beforeOK = range.lowerBound == text.startIndex
                || !text[text.index(before: range.lowerBound)].isLetter
            let afterOK = range.upperBound == text.endIndex
                || !text[range.upperBound].isLetter
            if beforeOK && afterOK { return true }
            start = range.upperBound
        }
        return false
    }

    private func log(_ message: String) {
        if sessionHooks.events == nil { engine.log(message) }
    }

    private func urlEncoded(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
    }

    private func torboxAPIKey() -> String {
        Settings.shared.debrid.torboxAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func originProxy() -> String? {
        let extraKeys = Settings.shared.debrid.extraKeys
        for key in ["NVP_ORIGIN_PROXY", "origin_proxy", "originProxy"] {
            if let value = extraKeys[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        return nil
    }
}

// MARK: - Player engine
//
// Log state is confined to logQueue. Playback preferences are captured on
// the main actor and the configuration can be prepared on a worker thread.
final class PlayerEngine: @unchecked Sendable {
    private let logQueue = DispatchQueue(label: "com.fastio.player.log")
    private var logHandle: FileHandle?
    private var logBytes: UInt64 = 0

    private static let logMaxBytes: UInt64 = 5 * 1024 * 1024
    private static let scriptPath = "/tmp/fastio/scripts/fastio_osc.lua"
    private static let logFileName = "player.log"

    private lazy var timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    // MARK: Lifecycle

    /// Daemon-backed playback owns the live session; this only records the stop.
    func stop(reason: String) {
        log("stop requested (\(reason))")
    }

    // The app bundle and packaged fallback do not change between plays.
    // Share one lookup across preparation, language changes and cold starts.
    private static let resolvedScriptPath: String? = {
        var candidates: [String] = []
        if let resources = Bundle.main.resourceURL?.path {
            candidates.append(resources + "/fastio_osc.lua")
        }
        candidates.append(PlayerEngine.scriptPath)
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }()

    private struct Options: Equatable, Sendable {
        let playback: PlaybackSettings
        let device: [String]
        let original: String?
    }

    private struct Configuration: Sendable {
        let options: Options
        let properties: [String: String]
        let script: String?
    }

    @MainActor private var configuration: Configuration?
    @MainActor private var preparing: Options?

    @MainActor func prepareConfiguration() {
        let options = Options(playback: Settings.shared.playback, device: Locale.preferredLanguages, original: nil)
        guard configuration?.options != options, preparing != options else { return }
        preparing = options
        Task { [weak self] in
            let ready = await Task.detached(priority: .userInitiated) { Self.makeConfiguration(options) }.value
            guard let self, preparing == options else { return }
            configuration = ready
            preparing = nil
        }
    }

    @MainActor func playbackConfiguration(title: String, originalLanguage: String? = nil) -> (properties: [String: String], script: String?) {
        let options = Options(playback: Settings.shared.playback, device: Locale.preferredLanguages, original: originalLanguage)
        let ready: Configuration
        if let configuration, configuration.options == options {
            ready = configuration
        } else {
            preparing = nil
            ready = Self.makeConfiguration(options)
            configuration = ready
            if ready.script == nil { log("OSC script not found; keeping mpv's built-in controls") }
        }
        var properties = ready.properties
        properties["force-media-title"] = singleToken(title)
        return (properties, ready.script)
    }

    private static func makeConfiguration(_ options: Options) -> Configuration {
        let playback = options.playback
        let style = playback.subtitleStyle
        let backAlpha = style.backgroundEnabled ? style.backgroundOpacity : 0
        let shadow = SubtitleRendering.shadow(for: style)
        let subPos = Int((100 - style.bottomOffset / 2).rounded())
        var properties: [String: String] = [
            "sub-scale": String(format: "%.2f", Double(style.fontSize) / 100),
            "sub-color": mpvColor(style.textColorHex, alpha: 1),
            "sub-back-color": shadow?.color ?? mpvColor("#000000", alpha: backAlpha),
            "sub-border-size": String(format: "%.2f", shadow?.outlineSize ?? (style.outlineEnabled ? style.outlineWidth : 0)),
            "sub-border-color": shadow?.outlineColor ?? mpvColor(style.outlineColorHex, alpha: 1),
            "sub-pos": String(min(100, max(0, subPos))),
            "sub-delay": String(format: "%.2f", style.delaySeconds)
        ]
        if let shadow {
            properties["sub-shadow-offset"] = String(format: "%.2f", shadow.offset)
            properties["sub-blur"] = String(format: "%.2f", shadow.blur)
        }
        properties["sub-ass-override"] = SubtitleRendering.assOverride(for: playback.effectiveASSStyle)
        let script = resolvedScriptPath
        if script != nil {
            properties["osc"] = "no"
            properties["osd-bar"] = "no"
        }
        properties.merge(playback.videoSizing.playerProperties) { _, sizing in sizing }
        properties.merge(PlaybackTrackPreferences.options(playback, device: options.device,
                                                           original: options.original)) { _, preference in preference }
        return Configuration(options: options, properties: properties, script: script)
    }

    private static func mpvColor(_ hex: String, alpha: Double) -> String {
        let clean = hex.replacingOccurrences(of: "#", with: "")
            .uppercased()
            .padding(toLength: 6, withPad: "0", startingAt: 0)
        let value = min(255, max(0, Int((alpha * 255).rounded())))
        return String(format: "#%02X%@", value, String(clean.prefix(6)))
    }

    private func singleToken(_ title: String) -> String {
        let collapsed = title.split(whereSeparator: { $0.isWhitespace }).joined(separator: "\u{00A0}")
        return collapsed.isEmpty ? "fastio" : collapsed
    }

    // MARK: Bounded, rotating log

    func log(_ message: String) {
        logQueue.async { [weak self] in
            guard let self else { return }
            let stamp = self.timestampFormatter.string(from: Date())
            self.writeLogOnQueue("[\(stamp)] \(message)\n")
        }
    }

    /// Must be called on `logQueue`.
    private func writeLogOnQueue(_ text: String) {
        let data = Data(text.utf8)
        if logHandle == nil { openLogHandle() }
        if logBytes + UInt64(data.count) > Self.logMaxBytes {
            rotateLog()
        }
        guard let active = logHandle else { return }
        do {
            try active.write(contentsOf: data)
            logBytes += UInt64(data.count)
        } catch {
            logHandle = nil
        }
    }

    private func openLogHandle() {
        let fm = FileManager.default
        try? fm.createDirectory(at: StoreLocation.directory, withIntermediateDirectories: true)
        let url = StoreLocation.directory.appendingPathComponent(Self.logFileName)
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        let end = (try? handle.seekToEnd()) ?? 0
        logBytes = UInt64(end)
        logHandle = handle
    }

    /// Keeps one backup (`player.log.1`) and restarts the active file, so the
    /// on-disk log can never exceed ~2x the limit and never needs a full-file
    /// scan from the UI.
    private func rotateLog() {
        let fm = FileManager.default
        try? logHandle?.close()
        logHandle = nil
        let url = StoreLocation.directory.appendingPathComponent(Self.logFileName)
        let backup = url.appendingPathExtension("1")
        try? fm.removeItem(at: backup)
        try? fm.moveItem(at: url, to: backup)
        fm.createFile(atPath: url.path, contents: nil)
        openLogHandle()
    }
}

// MARK: - mpv JSON IPC
//
// One persistent connection per session. `observe_property` commands push
// `playback-time`/`duration`/`pause`/`paused-for-cache` changes; the read loop
// parses one JSON object per line. This replaces the one-shot query client in
// the byte path and the per-poll socket churn it caused.

final class MpvIPC: @unchecked Sendable {
    private let path: String
    private let boundaries = PlaybackBoundaries.current
    private let queue = DispatchQueue(label: "com.fastio.mpv-ipc")
    private let lock = NSLock()
    private let writeLock = NSLock()

    private var fd: Int32 = -1
    private var stopped = false
    private var buffer = Data()

    var onReady: (() -> Void)?
    var onEvent: ((_ name: String, _ value: Any?) -> Void)?
    var onClose: (() -> Void)?

    init(path: String) {
        self.path = path
    }

    /// Only the playback owner subscribes to the transport. The track and
    /// caption clients register their own properties when the socket opens.
    func start(deadline: Date, observePlayback: Bool = false) {
        queue.async { [weak self] in
            guard let self else { return }
            var retryMicros: useconds_t = 5_000
            while !self.isStopped() && Date() < deadline {
                if let connected = MpvIPC.connectOnce(path: self.path) {
                    guard self.install(connected) else {
                        Darwin.close(connected)
                        return
                    }
                    if observePlayback { self.send(Self.playbackObserves) }
                    if !self.isStopped() { self.onReady?() }
                    self.readLoop()
                    return
                }
                // A just-spawned player usually binds during the first few
                // milliseconds. Back off to the old cadence for a slow one.
                usleep(retryMicros)
                retryMicros = min(120_000, retryMicros * 2)
            }
            if !self.isStopped() { self.onClose?() }
        }
    }

    func quit() {
        command(["quit"])
    }

    /// X2: hand the seek grid to the OSC once per file. Lua keeps it in memory,
    /// so far seeks need no socket round-trip (and cannot block the player).
    func scriptMessage(_ name: String, _ body: String) {
        if name == "fastio-skip" { boundaries?.setSkipSegments(body) }
        command(["script-message", name, body])
    }

    func command(_ values: [Any]) {
        // mpv interprets anything other than a JSON object as a plain input
        // command. In particular a bare JSON array is treated as its name.
        guard let data = try? JSONSerialization.data(withJSONObject: ["command": values]) else { return }
        send(data)
    }

    struct Setup: Sendable {
        let payload: Data
    }

    /// Encode off the main actor while the daemon starts mpv. Every line is
    /// still a separate JSON command, and the IPC writer sends one batch.
    static func prepareSetup(properties: [String: String], headers: [String: String],
                             title: String, hasNext: Bool) async -> Setup {
        var commands: [[Any]] = properties.map { ["set_property", $0.key, $0.value] }
        commands.append(["observe_property", 8104, "user-data/fastio-sub-style"])
        if hasNext { commands.append(["observe_property", 8103, "user-data/fastio-next-still"]) }
        let fields = headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
        commands.append(["set_property", "http-header-fields", fields])
        // Create the window while the stream opens so the OSC can show the
        // loading state before the first frame.
        commands.append(["set_property", "force-window", "immediate"])
        commands.append(["set_property", "keep-open", "yes"])
        commands.append(["script-message", "fastio-meta", title])
        return Setup(payload: encode(commands))
    }

    func configure(_ setup: Setup) {
        if !setup.payload.isEmpty { send(setup.payload) }
    }

    private static func encode(_ batch: [[Any]]) -> Data {
        var result = Data()
        for values in batch {
            guard let data = try? JSONSerialization.data(withJSONObject: ["command": values]) else { continue }
            if !result.isEmpty { result.append(0x0A) }
            result.append(data)
        }
        return result
    }

    func close() {
        // Interrupt the reader without waiting for a writer on the main
        // thread. The reader owns final close after both sides have drained.
        lock.withLock {
            guard !stopped else { return }
            stopped = true
            if fd >= 0 { shutdown(fd, Int32(SHUT_RDWR)) }
        }
    }

    // MARK: Plumbing

    private func isStopped() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    private func install(_ value: Int32) -> Bool {
        lock.withLock {
            guard !stopped, fd < 0 else { return false }
            fd = value
            return true
        }
    }

    private func currentFD() -> Int32 {
        lock.lock(); defer { lock.unlock() }
        return stopped ? -1 : fd
    }

    private static let playbackObserves: Data = {
        let observes: [[Any]] = [
            ["observe_property", 1, "playback-time"],
            ["observe_property", 2, "duration"],
            ["observe_property", 3, "pause"],
            ["observe_property", 4, "paused-for-cache"],
            ["observe_property", 5, "user-data/fastio-next"],
            ["observe_property", 6, "user-data/fastio-osc-visible"],
            ["observe_property", 7, "user-data/fastio-source"],
            ["observe_property", 8, "speed"],
            ["observe_property", 9, "eof-reached"],
            ["observe_property", 10, "demuxer-cache-duration"],
            ["observe_property", 11, "seeking"],
            ["observe_property", 12, "aid"],
            ["observe_property", 13, "sid"],
            ["observe_property", 14, "chapter-list"]
        ]
        return encode(observes)
    }()

    private func send(_ payload: Data) {
        writeLock.lock()
        defer { writeLock.unlock() }
        let target = currentFD()
        guard target >= 0 else { return }
        var data = payload
        data.append(0x0A)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let written = write(target, base + offset, data.count - offset)
                if written < 0, errno == EINTR { continue }
                if written <= 0 { return }
                offset += written
            }
        }
    }

    private func readLoop() {
        var chunk = [UInt8](repeating: 0, count: 4096)
        while !isStopped() {
            let target = currentFD()
            if target < 0 { break }
            let count = read(target, &chunk, chunk.count)
            if count == 0 { break }
            if count < 0 {
                let code = errno
                if code == EAGAIN || code == EWOULDBLOCK || code == EINTR { continue }
                break
            }
            buffer.append(contentsOf: chunk[0..<count])
            drain()
        }
        lock.lock()
        let existing = fd
        fd = -1
        lock.unlock()
        if existing >= 0 {
            _ = writeLock.withLock { Darwin.close(existing) }
        }
        if !isStopped() { onClose?() }
    }

    private func drain() {
        while let newline = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.subdata(in: buffer.startIndex..<newline)
            buffer.removeSubrange(buffer.startIndex..<buffer.index(after: newline))
            if !lineData.isEmpty { handle(data: lineData) }
        }
    }

    private func handle(data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let event = object["event"] as? String, event == "end-file" || event == "playback-restart" {
            onEvent?(event, object["reason"] as? String)
            return
        }
        guard (object["event"] as? String) == "property-change",
              let name = object["name"] as? String else { return }
        let raw = object["data"]
        let value: Any? = raw is NSNull ? nil : raw
        if let boundaries {
            switch name {
            case "demuxer-cache-duration": boundaries.observePackets(value as? Double)
            case "seeking": boundaries.seeking(value as? Bool ?? false)
            case "chapter-list":
                let chapters = value as? [[String: Any]] ?? []
                boundaries.setChapters(chapters.prefix(4096).compactMap {
                    guard let time = $0["time"] as? Double else { return nil }
                    return NuvioPlayerChapter(time: time, title: $0["title"] as? String)
                })
                return
            default: break
            }
        }
        onEvent?(name, value)
    }

    private static func connectOnce(path: String) -> Int32? {
        let socketFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard socketFD >= 0 else { return nil }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else { Darwin.close(socketFD); return nil }
        _ = path.withCString { source in
            withUnsafeMutablePointer(to: &address.sun_path) { rawPointer in
                rawPointer.withMemoryRebound(to: CChar.self, capacity: capacity) { destination in
                    strlcpy(destination, source, capacity)
                }
            }
        }

        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(socketFD, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            Darwin.close(socketFD)
            return nil
        }
        // A session can end between a property change and its reply.
        var one: Int32 = 1
        guard setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            Darwin.close(socketFD)
            return nil
        }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(socketFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(socketFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return socketFD
    }
}
