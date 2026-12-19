import Foundation
import Combine
import Darwin
import AppKit
import CryptoKit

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
    }

    /// Progress is never auto-resumed past this fraction of the runtime; a
    /// title this close to the end is treated as "start over".
    nonisolated static let resumeProgressCeiling = 0.85

    @Published private(set) var isRunning = false
    @Published private(set) var state: PlaybackState = .idle
    @Published private(set) var nowPlaying: PlaybackIdentity?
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
    private var nextAdvanceGate = NextEpisodeAdvanceGate()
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
    private var timelineKey: String?

    private let sessionHooks: PlaybackTestHooks

    init(sessionHooks: PlaybackTestHooks = PlaybackTestHooks(), seasonPack: SeasonPackAdvance? = nil) {
        self.sessionHooks = sessionHooks
        self.seasonPack = seasonPack ?? SeasonPackAdvance()
        nextProfileObserver = Settings.shared.$activeProfileID.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.cancelUpNext()
            if self?.resumeRepair != nil || self?.resumePicker != nil { self?.stop() }
        }
    }

    var playbackControlSample: PlaybackControlSample? { daemonSession?.playbackControlSample }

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
        let activityID = videoID ?? (episode == nil && source?.episode == nil ? itemID : nil)
        func configureCaptions(_ identity: inout PlaybackIdentity, for stream: Stream, releaseHints: Bool = true) {
            identity.resumeMatchProfile = resumeMatchProfile
            identity.sourceAttempt = PlaybackSourceAttempt(stream, scope: .current)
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
        if localURL == nil && stream.siloSelection == nil && directTorrent == nil { WarmPlayer.shared.touch() }
        let generation = beginPlayGeneration()
        self.resumeRepair = resumeRepair
        if let onSourceConfirmed, let itemID {
            let key = WatchHistory.key(itemID: itemID, season: season, episode: episode)
            let attempt = PlaybackSourceAttempt(stream, scope: .current)
            sourceConfirmation = SourcePlaybackConfirmation(generation: generation, playbackKey: key, attempt: attempt) {
                RejectedPlaybackSources.shared.confirmed(attempt)
                onSourceConfirmed(stream)
            }
        }
        if var plan = startupFallback, plan.profile == Settings.shared.activeProfileID,
           !Settings.shared.playback.externalPlayerEnabled, localURL == nil {
            var retry: (() -> Bool)?
            let policy = Settings.shared.streamSelection
            if !plan.alternatives.isEmpty {
                let scope = PlaybackSourceAttempt.Scope.current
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
                         originalLanguage: originalLanguage, startFromBeginning: startFromBeginning,
                         resumeOverride: resumeOverride, replacementPosition: replacementPosition, startupFallback: plan, onSourceConfirmed: onSourceConfirmed)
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
        let key = WatchHistory.key(itemID: itemID ?? source?.id ?? "", season: season, episode: episode)
        if let timeline { activeTimeline = timeline; timelineKey = key }
        else if timelineKey != key || activeTimeline == nil { _ = beginTimeline(playbackKey: key) }
        activeTimeline?.record("source selected id=\(SHA256.hash(data: Data((stream.url ?? stream.infoHash ?? "unknown").utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()) size=\(stream.exactSizeBytes ?? 0) quick=\(quickStart != nil)")
        // Local files have one policy regardless of remote-player preferences:
        // in-app decoding, no provider resolution, warming or source upgrade.
        if let localURL {
            var identity = makeIdentity(itemID: itemID, mediaType: mediaType, poster: poster,
                season: season, episode: episode, title: title, source: source,
                startFromBeginning: startFromBeginning, resumeOverride: resumeOverride, originalLanguage: originalLanguage, replacementPosition: replacementPosition)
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
                          let token = SourceCredentialVault.read(conn.id.uuidString) else { throw SourceServiceError.authentication }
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
            resolved?.fileIdx = stream.fileIdx
            resolved?.sizeBytes = stream.exactSizeBytes
            var identity = makeIdentity(
                itemID: itemID, mediaType: mediaType, poster: poster,
                season: season, episode: episode, title: title,
                source: resolved, startFromBeginning: startFromBeginning, resumeOverride: resumeOverride, originalLanguage: originalLanguage, replacementPosition: replacementPosition
            )
            identity.addonEventID = activityID
            configureCaptions(&identity, for: stream)
            identity.partyRelease = PartyReleaseHint(hash: stream.infoHash, file: stream.fileIdx, bytes: stream.exactSizeBytes)
            identity.sizeBytes = stream.exactSizeBytes
            if let quickStart, Settings.shared.playback.embeddedPlayerEnabled,
               let pickKey = identity.cacheKey, QuickStart.isLinkStream(stream),
               let quickURL = quickStart.stream.url?.trimmingCharacters(in: .whitespacesAndNewlines) {
                var quickSource = quickStart.source ?? fallbackSource(stream: quickStart.stream, url: quickURL)
                quickSource?.infoHash = quickStart.stream.infoHash
                quickSource?.fileIdx = quickStart.stream.fileIdx
                quickSource?.sizeBytes = quickStart.stream.exactSizeBytes
                var quickIdentity = makeIdentity(
                    itemID: itemID, mediaType: mediaType, poster: poster,
                    season: season, episode: episode, title: title,
                    source: quickSource, startFromBeginning: startFromBeginning, resumeOverride: resumeOverride, originalLanguage: originalLanguage, replacementPosition: replacementPosition
                )
                quickIdentity.addonEventID = activityID
                configureCaptions(&quickIdentity, for: quickStart.stream, releaseHints: false)
                quickIdentity.partyRelease = nil // The automatic upgrade can change the cut during playback.
                quickIdentity.sizeBytes = quickStart.stream.exactSizeBytes
                if let quickKey = quickIdentity.cacheKey, quickKey != pickKey {
                    activeTimeline?.record("quick start; upgrade to \(stream.quality ?? "pick")")
                    let upgrade = UpgradeTarget(url: url, cacheKey: pickKey,
                                                sizeBytes: stream.exactSizeBytes, sourceAttempt: identity.sourceAttempt,
                                                scenePreview: identity.scenePreview,
                                                label: stream.quality == "2160p" ? "4K" : (stream.quality ?? "your pick"),
                                                resolveKey: UpgradeTarget.resolveKey(for: stream, season: identity.season,
                                                                                     episode: identity.episode,
                                                                                     torboxKey: torboxAPIKey()))
                    beginPlayback(identity: quickIdentity)
                    startDaemon(
                        url: quickURL, identity: quickIdentity, source: quickSource,
                        torrentID: nil, fileID: nil,
                        torboxKey: torboxAPIKey(), originProxy: originProxy(),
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
        if let hash = stream.infoHash?.trimmingCharacters(in: .whitespacesAndNewlines), !hash.isEmpty {
            var identity = makeIdentity(
                itemID: itemID, mediaType: mediaType, poster: poster,
                season: season, episode: episode, title: title,
                source: source, startFromBeginning: startFromBeginning, resumeOverride: resumeOverride, originalLanguage: originalLanguage, replacementPosition: replacementPosition
            )
            identity.addonEventID = activityID
            configureCaptions(&identity, for: stream)
            identity.partyRelease = PartyReleaseHint(hash: stream.infoHash, file: stream.fileIdx, bytes: stream.exactSizeBytes)
            identity.sizeBytes = stream.exactSizeBytes
            identity.cacheKey = NvpDaemonClient.cacheKey(hash: hash, fileIdx: stream.debridFileIdx, size: stream.exactSizeBytes)
            beginPlayback(identity: identity)
            resolveTorrent(
                hash: hash, title: title, identity: identity, previewSource: source,
                fileIdx: stream.debridFileIdx, filename: stream.behaviorHints?.filename,
                torboxKey: torboxAPIKey(), originProxy: originProxy(),
                sourceHint: colorHint(for: stream), generation: generation
            )
            return
        }
        fail("This stream has neither a playable URL nor a torrent hash.")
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
        guard !RejectedPlaybackSources.shared.excludes(stream, scope: scope),
              !isRunning, !Settings.shared.playback.externalPlayerEnabled,
              !(Settings.shared.playback.torrent.enabled && TorrentSource.identity(stream) != nil),
              (stream.behaviorHints?.proxyHeaders?.request ?? [:]).isEmpty,
              let url = stream.url?.trimmingCharacters(in: .whitespacesAndNewlines),
              !url.isEmpty, URL(string: url) != nil else { return }
        var resolved = source ?? fallbackSource(stream: stream, url: url)
        resolved?.infoHash = stream.infoHash
        resolved?.fileIdx = stream.fileIdx
        resolved?.sizeBytes = stream.exactSizeBytes
        let identity = makeIdentity(
            itemID: itemID, mediaType: mediaType, poster: nil,
            season: season, episode: episode, title: "",
            source: resolved, startFromBeginning: startFromBeginning,
            resumeOverride: startFromBeginning ? nil : true
        )
        guard let key = identity.cacheKey, nowPlaying?.cacheKey != key else { return }
        let at = identity.resumeSeconds
        let duration = identity.durationSeconds
        let size = stream.exactSizeBytes
        Task {
            let daemon = NvpDaemonClient.shared
            guard await daemon.isAvailable(), PlaybackSourceAttempt.Scope.current == scope,
                  !RejectedPlaybackSources.shared.excludes(stream, scope: scope) else { return }
            await daemon.warm(key: key, url: url, at: at, durationSeconds: duration, sizeBytes: size)
        }
    }

    private func cancelUpNext() {
        continuingFromEOF = false
        nextTask?.cancel()
        nextTask = nil
        seasonPack.reset()
        if nextEpisodeReason != nil { nextEpisodeReason = nil }
        nextSources.reset()
        nextAdvanceGate = NextEpisodeAdvanceGate()
        nextPicker = nil
    }

    /// A clicked Next still resolving survives the natural end that follows.
    /// Nothing is started here: without a pending Next the end stays a plain
    /// finish, and a close or quit still cancels everything.
    private func keepClickedNextAcrossEnd() {
        if nextTask != nil { continuingFromEOF = true }
    }

    private func playNextEpisode(identity: PlaybackIdentity, generation: UInt64) {
        guard let plan = identity.nextEpisode, nextAdvanceGate.allow(plan, now: Date()) else { return }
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
            guard let self else { return }
            // Season pack first: the next file of the torrent already playing.
            if let choice = await seasonPack.awaitChoice(for: plan, scope: scope) {
                guard !Task.isCancelled, isCurrentPlay(generation), PlaybackSourceAttempt.Scope.current == scope else { return }
                if await playFromSeasonPack(choice, prior: identity.releaseGroup, originalLanguage: identity.originalLanguage,
                                            generation: generation, scope: scope) {
                    return
                }
            }
            await playNextDiscoveredSource(plan, prior: identity.releaseGroup, generation: generation, scope: scope)
        }
    }

    private func playNextDiscoveredSource(_ plan: NextEpisodePlan, prior: EpisodeReleaseGroup?, generation: UInt64,
                                          scope: PlaybackSourceAttempt.Scope) async {
        guard !Task.isCancelled, isCurrentPlay(generation), PlaybackSourceAttempt.Scope.current == scope else { return }
        let choice = await nextSources.choice(plan, prior: prior)
        guard !Task.isCancelled, isCurrentPlay(generation), PlaybackSourceAttempt.Scope.current == scope else { return }
        guard let row = choice?.row else {
            stop()
            if nextPicker != plan { nextPicker = plan }
            return
        }
        var source = PlaybackSource(addonBase: row.addonBase, type: plan.mediaType, id: plan.itemID,
            season: plan.season, episode: plan.episode, matchToken: nil, matchName: row.stream.name,
            infoHash: row.stream.infoHash, fileIdx: row.stream.debridFileIdx, sizeBytes: row.stream.exactSizeBytes)
        source.originalVideoID = plan.videoID
        source.providerID = row.providerID
        source.nextEpisode = plan.following
        let video = plan.video
        let item = plan.item
        play(stream: row.stream, title: plan.title, source: source, itemID: plan.itemID, mediaType: .series,
             poster: plan.poster, season: plan.season, episode: plan.episode, videoID: plan.videoID,
             startFromBeginning: true, onSourceConfirmed: { _ in
                 guard let profile = scope.profile, PlaybackSourceAttempt.Scope.current == scope else { return }
                 Task { await StreamSourceMemory.shared.remember(row, item: item, video: video, profileID: profile) }
             })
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
        do {
            _ = try await seasonPack.link(for: choice)
        } catch {
            return false
        }
        guard !Task.isCancelled, isCurrentPlay(generation), PlaybackSourceAttempt.Scope.current == scope,
              seasonPack.ready(for: plan, scope: scope) != nil else { return false }
        var source = PlaybackSource(addonBase: nil, type: plan.mediaType, id: plan.itemID,
            season: plan.season, episode: plan.episode, matchToken: nil, matchName: file.name,
            infoHash: pack.hash, fileIdx: nil, sizeBytes: stream.exactSizeBytes)
        source.originalVideoID = plan.videoID
        source.providerID = prior?.provider
        source.nextEpisode = plan.following
        activeTimeline?.record("season pack next")
        play(stream: stream, title: plan.title, source: source, itemID: plan.itemID, mediaType: .series,
             poster: plan.poster, season: plan.season, episode: plan.episode, videoID: plan.videoID,
             originalLanguage: originalLanguage, startFromBeginning: true)
        // After `play`: its new generation resets the advance state. A play
        // that already failed synchronously had its chance at the fallback;
        // arming now would hand this plan to some later failure.
        if state.isActive { seasonPack.armFallback(plan: plan, prior: prior, scope: scope) }
        return true
    }

    func stop() {
        resumePicker = nil
        resumeRepair = nil
        resumeRefreshInFlight = false
        cancelUpNext()
        automaticStartup.cancel()
        playGeneration &+= 1
        resolveTask?.cancel()
        resolveTask = nil
        daemonSession?.stop()
        daemonSession = nil
        failedIdentity = nil
        engine.stop(reason: "stop requested")
        apply(state: .idle)
    }

    /// Synchronous last-chance write for `NSApplication.willTerminate`, before
    /// `Settings.flushPersistence` snapshots the in-memory history.
    func flushProgress() {
        daemonSession?.flushProgress()
    }

    private func beginPlayGeneration() -> UInt64 {
        resumePicker = nil
        resumeRepair = nil
        resumeRefreshInFlight = false
        cancelUpNext()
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
        failedIdentity = nil
        return playGeneration
    }

    private func isCurrentPlay(_ generation: UInt64) -> Bool {
        generation == playGeneration
    }

    private func beginPlayback(identity: PlaybackIdentity) {
        nowPlaying = identity
        apply(state: .launching)
    }

    private func fail(_ message: String) {
        engine.stop(reason: "failed: \(message)")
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
        if newState == .playing { resumeRepair = nil; resumeRefreshInFlight = false; seasonPack.clearFallback() }
        // A pack file that fails to start hands over to discovery once.
        if case .failed = newState, let fallback = seasonPack.takeFallback(scope: .current) {
            let generation = playGeneration
            nextTask?.cancel()
            nextTask = Task { [weak self] in
                await self?.playNextDiscoveredSource(fallback.plan, prior: fallback.prior, generation: generation,
                                                     scope: fallback.scope)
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
            if newState != .idle || !continuingFromEOF { cancelUpNext() }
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
            isRunning = false
            telemetry = nil
            if case .failed = newState { failedIdentity = nowPlaying }
            nowPlaying = nil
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
        resumeOverride: Bool?, originalLanguage: String? = nil, replacementPosition: Double? = nil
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
        var cacheKey = NvpDaemonClient.cacheKey(
            hash: source?.infoHash,
            fileIdx: source?.fileIdx,
            size: source?.sizeBytes
        )
        if cacheKey.isEmpty {
            let fileIdentity = [resolvedItemID, source?.addonBase ?? "", source?.matchName ?? "",
                source?.matchToken ?? "", source?.fileIdx.map(String.init) ?? "-",
                source?.sizeBytes.map(String.init) ?? "-"].joined(separator: "|")
            let digest = SHA256.hash(data: Data(fileIdentity.utf8)).map { String(format: "%02x", $0) }.joined()
            cacheKey = NvpDaemonClient.cacheKey(hash: digest, fileIdx: source?.fileIdx, size: source?.sizeBytes)
        }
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
            sizeBytes: source?.sizeBytes,
            durationSeconds: source?.durationSeconds, originalLanguage: originalLanguage
        )
    }

    private func resumeSeconds(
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
        hash: String,
        title: String,
        identity: PlaybackIdentity,
        previewSource: PlaybackSource?,
        fileIdx: Int?,
        filename: String? = nil,
        torboxKey: String,
        originProxy: String?,
        sourceHint: String?,
        generation: UInt64
    ) {
        guard let provider = Settings.shared.makeDebridProvider() else {
            fail("Torrent \(hash) has no playable URL and no debrid provider is configured.")
            return
        }
        log("resolving torrent \(hash) via \(provider.displayName)")
        let cacheKey = DebridResolveKey.make(
            hash: hash,
            fileIdx: fileIdx,
            season: identity.season,
            episode: identity.episode, account: (provider as? TorBoxClient)?.cacheAccount
        )
        let scope = PlaybackSourceAttempt.Scope.current
        let isEpisode = identity.season != nil && identity.episode != nil
        resolveTask = Task { [weak self] in
            guard let self else { return }
            do {
                self.activeTimeline?.record("resolve begin")
                await SpeculativeResolver.shared.finishPreparation(for: cacheKey)
                guard self.isCurrentPlay(generation), !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope else { return }
                let cached = await DebridLinkCache.shared.entry(for: cacheKey, playbackKey: identity.key)
                guard self.isCurrentPlay(generation), !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope else { return }
                if let entry = cached,
                   let url = URL(string: entry.url),
                   Date().timeIntervalSince(entry.mintedAt) < DebridLinkCache.linkLifetime {
                    self.activeTimeline?.record("link cached")
                    self.startResolved(
                        url: url.absoluteString, identity: identity, previewSource: previewSource,
                        torrentID: entry.torrentID, fileID: entry.fileID,
                        torboxKey: torboxKey, originProxy: originProxy,
                        sourceHint: sourceHint, hash: hash, linkKey: cacheKey, sizeBytes: entry.sizeBytes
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
                    guard let file = await DebridFilePicker.resolve(
                        files: torrent.files, fileIdx: fileIdx,
                        season: identity.season, episode: identity.episode,
                        sizeBytes: identity.sizeBytes, filename: filename
                    ) else {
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
                await DebridLinkCache.shared.store(
                    DebridLinkEntry(
                        torrentID: torrentID, fileID: fileID,
                        url: resolved.absoluteString, mintedAt: Date(),
                        playbackKey: identity.key, sizeBytes: fileSize
                    ),
                    for: cacheKey
                )
                guard self.isCurrentPlay(generation), !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope else { return }
                self.startResolved(
                    url: resolved.absoluteString, identity: identity, previewSource: previewSource,
                    torrentID: torrentID, fileID: fileID,
                    torboxKey: torboxKey, originProxy: originProxy,
                    sourceHint: sourceHint, hash: hash, linkKey: cacheKey, packFiles: packFiles, sizeBytes: fileSize
                )
            } catch {
                guard self.isCurrentPlay(generation), !Task.isCancelled, PlaybackSourceAttempt.Scope.current == scope else { return }
                self.fail("Could not resolve \(hash): \(error.localizedDescription)")
            }
        }
    }

    private func startResolved(
        url: String,
        identity: PlaybackIdentity,
        previewSource: PlaybackSource?,
        torrentID: String,
        fileID: Int?,
        torboxKey: String,
        originProxy: String?,
        sourceHint: String?,
        hash: String,
        linkKey: String,
        packFiles: [DebridFile]? = nil,
        sizeBytes: Int64? = nil
    ) {
        if Settings.shared.playback.externalPlayerEnabled, let link = URL(string: url) {
            ExternalPlayerLauncher.shared.open(link)
            apply(state: .idle)
            return
        }
        var identity = identity
        identity.debridLinkKey = linkKey
        identity.debridFileBytes = sizeBytes.flatMap { $0 > 0 ? $0 : nil }
        if let fileID, identity.season != nil, identity.episode != nil {
            // `hash/-/-` would be one nvp cache entry for every episode of a
            // pack. Name the resolved file instead (exact size, else digest).
            if SeasonPackKeys.isFileAgnostic(identity.cacheKey) {
                identity.cacheKey = SeasonPackKeys.byteCacheKey(hash: hash, torrentID: torrentID, fileID: fileID,
                    sizeBytes: sizeBytes, account: DebridResolveKey.account(torboxKey))
                if identity.sizeBytes == nil, let sizeBytes, sizeBytes > 0 { identity.sizeBytes = sizeBytes }
                if nowPlaying?.cacheKey != identity.cacheKey || nowPlaying?.sizeBytes != identity.sizeBytes {
                    nowPlaying = identity
                }
            }
            seasonPack.prepare(identity: identity, hash: hash, torrentID: torrentID, fileID: fileID,
                               files: packFiles, scope: .current)
        }
        startDaemon(
            url: url,
            identity: identity,
            source: Settings.shared.playback.embeddedPlayerEnabled ? previewSource : nil,
            torrentID: torrentID,
            fileID: fileID,
            torboxKey: torboxKey,
            originProxy: originProxy,
            sourceHint: sourceHint
        )
    }

    private func startDaemon(url: String, identity: PlaybackIdentity, source: PlaybackSource?,
                             torrentID: String?, fileID: Int?, torboxKey: String,
                             originProxy: String?, sourceHint: String?, requestHeaders: [String: String] = [:],
                             upgrade: UpgradeTarget? = nil) {
        guard let target = URL(string: url) else { fail("The stream link is invalid."); return }
        let configuration = engine.playbackConfiguration(title: identity.title, originalLanguage: identity.originalLanguage)
        let generation = playGeneration
        let onStartupPlaceholder: @MainActor () -> Bool = { [weak self] in
            self?.handleStartupPlaceholder(generation: generation) ?? false
        }
        let onState: @MainActor (PlaybackState) -> Void = { [weak self] state in
            guard let self, self.isCurrentPlay(generation) else { return }
            if state == .playing, requestHeaders.isEmpty {
                SubtitleSyncController.shared.attach(mediaURL: target, session: generation,
                    socketPath: target.isFileURL || Settings.shared.playback.embeddedPlayerEnabled
                        ? NvpDaemonClient.embeddedMpvSocketPath : NvpDaemonClient.mpvSocketPath)
            }
            self.apply(state: state)
        }
        let onTelemetry: @MainActor (PlaybackTelemetry) -> Void = { [weak self] sample in
            guard let self, self.isCurrentPlay(generation) else { return }
            if self.sourceConfirmation?.observe(sample, generation: generation, scope: .current) == true {
                self.sourceConfirmation = nil
            }
            self.telemetry = sample
            self.siloLease?.update(sample)
            if !target.isFileURL, self.playbackControlSample?.ready == true {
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
            if !target.isFileURL { self.playNextEpisode(identity: identity, generation: generation) }
        }
        let onNextAtEnd: @MainActor () -> Void = { [weak self] in
            guard let self, self.isCurrentPlay(generation), !target.isFileURL else { return }
            self.continuingFromEOF = true
            self.playNextEpisode(identity: identity, generation: generation)
        }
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
            daemonSession = session
            session.start()
            return
        }
        let session = DaemonPlaybackSession(url: target, identity: identity, source: source,
            torrentID: torrentID, fileID: fileID, torboxKey: torboxKey,
            properties: configuration.properties, script: configuration.script, timeline: activeTimeline,
            requestHeaders: requestHeaders, onState: onState, onTelemetry: onTelemetry,
            onNext: onNext, onNextAtEnd: onNextAtEnd, onStartupPlaceholder: onStartupPlaceholder, onAnotherSource: onAnotherSource)
        session.onNaturalEnd = onNaturalEnd
        daemonSession = session
        session.start()
    }

    func beginTimeline(playbackKey: String) -> PlaybackTimeline {
        let timeline = PlaybackTimeline { message in
            Task { @MainActor in PlayerBridge.shared.log(message) }
        }
        activeTimeline = timeline
        timelineKey = playbackKey
        return timeline
    }

    func streamsReady(playbackKey: String) {
        if timelineKey == playbackKey { activeTimeline?.record("streams ready") }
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
        engine.log(message)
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
// Owns the rotating log handle and resolves the mpv flags the daemon-backed
// session needs. Nothing here touches the main actor.
//
final class PlayerEngine {
    private let logQueue = DispatchQueue(label: "com.fastio.player.log")
    private var logHandle: FileHandle?
    private var logBytes: UInt64 = 0

    private static let logMaxBytes: UInt64 = 5 * 1024 * 1024
    private static let scriptPath = "/tmp/fastio/scripts/fastio_osc.lua"
    private static let fallbackBinPaths = "/opt/homebrew/bin:/usr/local/bin"
    private static let logFileName = "player.log"

    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    // MARK: Lifecycle

    /// Daemon-backed playback owns the live session; this only records the stop.
    func stop(reason: String) {
        log("stop requested (\(reason))")
    }

    private func resolveScriptPath() -> String? {
        var candidates: [String] = []
        if let resources = Bundle.main.resourceURL?.path {
            candidates.append(resources + "/fastio_osc.lua")
        }
        candidates.append(Self.scriptPath)
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    private func mpvExtraArguments(title: String, resumeSeconds: Double) -> String {
        let playback = Settings.shared.playback
        var parts = ["--force-media-title=\(singleToken(title))"]
        if resumeSeconds >= 1 {
            parts.append(String(format: "--start=%.3f", resumeSeconds))
        }
        let style = playback.subtitleStyle
        parts.append(String(format: "--sub-scale=%.2f", Double(style.fontSize) / 100))
        parts.append("--sub-color=\(Self.mpvColor(style.textColorHex, alpha: 1))")
        let backAlpha = style.backgroundEnabled ? style.backgroundOpacity : 0
        parts.append("--sub-back-color=\(Self.mpvColor("#000000", alpha: backAlpha))")
        parts.append(String(format: "--sub-border-size=%.2f", style.outlineEnabled ? style.outlineWidth : 0))
        parts.append("--sub-border-color=\(Self.mpvColor(style.outlineColorHex, alpha: 1))")
        let subPos = Int((100 - style.bottomOffset / 2).rounded())
        parts.append("--sub-pos=\(min(100, max(0, subPos)))")
        parts.append(String(format: "--sub-delay=%.2f", style.delaySeconds))
        if let script = resolveScriptPath() {
            parts.append("--script=\(script)")
            parts.append("--osc=no")
            // Our OSC shows seek progress; hide mpv's white OSD seek bar.
            parts.append("--osd-bar=no")
        } else {
            log("OSC script not found; keeping mpv's built-in controls")
        }
        return parts.joined(separator: " ")
    }

    func playbackConfiguration(title: String, originalLanguage: String? = nil) -> (properties: [String: String], script: String?) {
        var properties: [String: String] = [:]
        for argument in mpvExtraArguments(title: title, resumeSeconds: 0).split(separator: " ") {
            guard argument.hasPrefix("--"), let separator = argument.firstIndex(of: "=") else { continue }
            let name = String(argument[argument.index(argument.startIndex, offsetBy: 2)..<separator])
            let value = String(argument[argument.index(after: separator)...])
            if name != "script", name != "start" { properties[name] = value }
        }
        properties.merge(Settings.shared.playback.videoSizing.playerProperties) { _, sizing in sizing }
        properties.merge(PlaybackTrackPreferences.options(Settings.shared.playback, original: originalLanguage)) { _, preference in preference }
        return (properties, resolveScriptPath())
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
            let stamp = Self.timestampFormatter.string(from: Date())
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
            while !self.isStopped() && Date() < deadline {
                if let connected = MpvIPC.connectOnce(path: self.path) {
                    guard self.install(connected) else {
                        Darwin.close(connected)
                        return
                    }
                    if observePlayback { self.sendObserves() }
                    if !self.isStopped() { self.onReady?() }
                    self.readLoop()
                    return
                }
                usleep(120_000)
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
        command(["script-message", name, body])
    }

    func command(_ values: [Any]) {
        // mpv interprets anything other than a JSON object as a plain input
        // command. In particular a bare JSON array is treated as its name.
        guard let data = try? JSONSerialization.data(withJSONObject: ["command": values]) else { return }
        send(data)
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

    private func sendObserves() {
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
            ["observe_property", 13, "sid"]
        ]
        for observe in observes { command(observe) }
    }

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
            guard !lineData.isEmpty, let line = String(data: lineData, encoding: .utf8) else { continue }
            handle(line: line)
        }
    }

    private func handle(line: String) {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let event = object["event"] as? String, event == "end-file" || event == "playback-restart" {
            onEvent?(event, object["reason"] as? String)
            return
        }
        guard (object["event"] as? String) == "property-change",
              let name = object["name"] as? String else { return }
        let raw = object["data"]
        let value: Any? = raw is NSNull ? nil : raw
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
