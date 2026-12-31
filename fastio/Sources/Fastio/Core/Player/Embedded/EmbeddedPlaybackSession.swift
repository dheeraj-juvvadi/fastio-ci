import Combine
import Network
import AppKit
import Foundation

/// Neither branch can submit a file. The owning session does that once,
/// after both have succeeded and the owner is still current.
@MainActor
enum EmbeddedPlaybackOpen {
    enum Source: Equatable, Sendable {
        case direct
        case proxy(URL)
    }

    private enum Step: Sendable { case source(Source), renderer, failed }

    static func run(prepare: @escaping @MainActor @Sendable () async -> Source?,
                    renderer: @escaping @MainActor @Sendable () async -> Bool) async -> Source? {
        await withTaskGroup(of: Step.self) { group -> Source? in
            group.addTask {
                guard !Task.isCancelled, let source = await prepare() else { return .failed }
                return .source(source)
            }
            group.addTask {
                guard !Task.isCancelled, await renderer() else { return .failed }
                return .renderer
            }
            var source: Source?
            for await step in group {
                switch step {
                case .failed:
                    group.cancelAll()
                    return nil
                case .source(let prepared): source = prepared
                case .renderer: break
                }
            }
            return Task.isCancelled ? nil : source
        }
    }
}

/// Playback backed by the app's own libmpv. nvp still prepares and serves the
/// local proxy; this class only drives the in-process player and the window.
@MainActor
final class EmbeddedPlaybackSession: PlaybackSessionControlling {
    let identity: PlaybackIdentity
    private let source: PlayerBridge.PlaybackSource?
    private var outputDelay: AnyCancellable?
    private var shortcutChanges: AnyCancellable?
    private var profileChanges: AnyCancellable?
    private let properties: [String: String]
    private let script: String?
    private let timeline: PlaybackTimeline?
    private let requestHeaders: [String: String]
    private let onState: @MainActor (PlaybackState) -> Void
    private let onTelemetry: @MainActor (PlaybackTelemetry) -> Void
    private let onStartupPlaceholder: @MainActor () -> Bool
    private let onNextAtEnd: @MainActor () -> Void
    private let onNext: @MainActor () -> Void
    private let onAnotherSource: @MainActor () -> Void
    private let hooks: PlaybackTestHooks

    private var currentURL: URL
    private var mpv: EmbeddedMPV?
    private var startupTask: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var startupDeadline: Task<Void, Never>?
    private var skipTask: Task<Void, Never>?
    private var localSkip: LocalSkipCoordinator?
    private var durationKnown = false
    private var started = false
    private var stopped = false
    private var terminalFailure = false
    private var explainingFailure = false
    private var opened = false
    private var nextAction = UpNextAction()
    private let nextCard = UpNextStill.Card()
    private var firstFrame = false
    private var startupProgress = PlaybackStartupProgress()
    private var truncatedEnd = false
    /// The first picture of this load waits for a small reserve.
    private var startingReserve = false
    /// The picture is up and mpv is still filling that first reserve.
    private var openingReserve = false
    private var playbackRate = 1.0
    private var paused = false
    private var buffering = false
    private var seeking = false
    private var seekSerial: UInt64 = 0
    private var seekRecovery = EmbeddedSeekRecovery()
    private var seekRetry: Task<Void, Never>?
    private var recovery = EmbeddedBufferRecovery()
    private var publishedRecovery = EmbeddedBufferRecovery.Status.clear
    private var recoveryGeneration = 0
    private var lastRecoveryPoll = -Double.infinity
    private var position: Double
    private var duration: Double
    private var walkAway: WalkAwayPause?
    private var playbackSpeed: PlaybackSpeedSession?
    private lazy var resumeMatch = ResumeMatchSession(
        identity: identity, profileID: profileID,
        source: hooks.events == nil && upgrade == nil
            ? SeekAudioInput(url: currentURL, cacheKey: usesDirectPlayer ? nil : cacheKey) : nil
    )
    private lazy var scrobble = PlaybackScrobbleSession(
        identity: identity, profileID: profileID, sendToTrackers: hooks.events == nil
    )
    private var reserveReport = PlaybackReserveReport()
    private var packetBudget: EmbeddedPacketBudget?
    private var packetCalibration: EmbeddedPacketBudget.Calibration?
    private var packetRevision: UInt64 = 0
    private var scenePreview = ScenePreview()
    private var replacingSceneSource = false
    private var previewClock = PreviewPlaybackClock()
    private var sceneHover = SceneHover()
    private var sceneReads = SceneReadScheduler()
    private var sceneDeadline: Task<Void, Never>?
    private var sceneIndexTask: Task<Void, Never>?
    private var nextSceneIndex = -Double.infinity
    private var sceneWarm = SceneWarmDwell()
    private var sceneWarmTimer: (key: SceneReadScheduler.Key, task: Task<Void, Never>)?
    private var sceneWarmRead: Task<Void, Never>?
    private var scenePressure: DispatchSourceMemoryPressure?
    private var sceneRequest: ScenePreviewRequest? { sceneHover.request }
    private var sceneArchiveSetup: Task<Void, Never>?
    private var previewSetup: Task<Void, Never>?
    private var sceneStartup: Task<Void, Never>?
    private var timelineBuilder: Task<Void, Never>?
    private var previewPath: NWPathMonitor?
    private var previewBuildPaused = true
    private var lastCoverage: String?
    private var nextPreparation = -Double.infinity
    private var firstSceneTime: Double?
    private var connectionPrepared = false
    private var archiveConfigured = false
    private var previewConfigured = false
    private var checkedListing = false
    private var requestedListing = false
    private var sceneAwaitingReserve: Bool { sceneHover.phase == .reserve }
    private var sceneProbe: Task<Void, Never>?
    private var helperReserve: (seconds: Double, at: Double)?
    private var lastSceneProbe = -Double.infinity
    private var lastSceneReport = -Double.infinity
    private let sessionID = UUID()
    private lazy var forYou = ForYouPlayback(identity: identity, session: sessionID, profileID: profileID)
    let profileID: UUID?
    private var addonActivity = AddonPlayerActivity()
    private let torrentToken: UUID?
    private let usesDirectPlayer: Bool
    /// Quick start: the picked source this session switches to once warm.
    private let upgrade: UpgradeTarget?
    private let startURL: URL
    private var upgradeTask: Task<Void, Never>?
    private var upgradePositions: AsyncStream<Double>.Continuation?
    /// Set while mpv replaces the start source with the pick; its end-file
    /// "stop" for the start source is part of the switch, not a close.
    private var switching = false
    private var upgraded = false
    private var artworkTask: Task<Void, Never>?
    /// Language-smart audio/subtitle choice and per-show memory (Wave C lang).
    private var trackSelector: TrackAutoSelector?
    /// Quiet renewal of the playing TorBox link (Wave A connection health).
    /// Only for a non-quick-start TorBox file whose torrent, file and account
    /// are known without doubt; nil otherwise.
    private var linkRenewer: PlaybackLinkRenewer?
    private var renewalStarted = false
    private let renewalTarget: LinkRenewalTarget?
    /// `DebridResolveKey.account` of the key that minted the start link (never the key itself).
    private let linkCacheAccount: String
    /// `DownloadItem.identity` of that key: what a renewal target is bound to.
    private let torboxIdentity: String?
    /// The renewer runs for the upgraded pick, not the start link.
    private var renewingUpgrade = false
    /// Set by the player: the media really ended (EOF at the end), as opposed
    /// to a close, quit or failure.
    var onNaturalEnd: (@MainActor () -> Void)?
    /// Consecutive automatic advances that led to this episode (PlayerBridge).
    var autoplayStreak = 0
    /// The Up next card's own countdown advanced. Nil falls back to `onNext`.
    var onAutoNext: (@MainActor () -> Void)?
    /// The viewer answered "still watching?" by staying, or it exited.
    /// Nil closes the player itself on exit.
    var onStillWatching: (@MainActor (StillWatching.Outcome) -> Void)?
    /// Countdown length; a test seam, Nuvio uses 60 s.
    var stillWatchingSeconds = StillWatching.countdownSeconds
    private var stillPrompt = StillWatchingPrompt()
    private var stillDeadline: Task<Void, Never>?
    /// The start source's current link. Renewal moves it on; `startURL` keeps
    /// the resolved identity used for rejections.
    private var startLink: URL
    private let createdAt = Date()

    init(url: URL, identity: PlaybackIdentity, source: PlayerBridge.PlaybackSource?,
         torrentID: String?, fileID: Int?, torboxKey: String,
         properties: [String: String], script: String?, timeline: PlaybackTimeline?,
         requestHeaders: [String: String] = [:], torrentToken: UUID? = nil,
         onState: @escaping @MainActor (PlaybackState) -> Void,
         onTelemetry: @escaping @MainActor (PlaybackTelemetry) -> Void,
         onNext: @escaping @MainActor () -> Void,
         onNextAtEnd: (@MainActor () -> Void)? = nil,
         onStartupPlaceholder: @escaping @MainActor () -> Bool = { false },
         onAnotherSource: @escaping @MainActor () -> Void,
         upgrade: UpgradeTarget? = nil,
         hooks: PlaybackTestHooks = PlaybackTestHooks()) {
        currentURL = url
        startURL = url
        startLink = url
        self.upgrade = upgrade
        linkCacheAccount = DebridResolveKey.account(torboxKey)
        torboxIdentity = DownloadItem.identity(for: torboxKey)
        var selection = identity
        if selection.cloudCaptions == nil, let torrentID, let fileID, !torboxKey.isEmpty,
           Settings.shared.debrid.providerID.lowercased() == "torbox", let account = DownloadItem.identity(for: torboxKey) {
            selection.cloudCaptions = CloudCaptionSource(torrentID: torrentID, videoID: fileID, account: account, knownFiles: nil)
        }
        self.identity = selection
        self.source = source
        self.properties = properties
        self.script = script
        self.timeline = timeline
        self.torrentToken = torrentToken
        self.requestHeaders = requestHeaders
        self.onState = onState
        self.onTelemetry = onTelemetry
        self.onStartupPlaceholder = onStartupPlaceholder
        self.onNextAtEnd = onNextAtEnd ?? onNext
        self.onNext = onNext
        self.onAnotherSource = onAnotherSource
        self.hooks = hooks
        usesDirectPlayer = torrentToken != nil || url.isFileURL || !requestHeaders.isEmpty
        position = identity.resumeSeconds
        duration = identity.durationSeconds ?? 0
        profileID = Settings.shared.activeProfileID
        renewalTarget = EmbeddedPlaybackSession.renewalTarget(identity: selection, cacheKey: selection.cacheKey, url: url,
            torrentID: torrentID, fileID: fileID, torboxKey: torboxKey, profile: profileID,
            direct: usesDirectPlayer, quickStart: upgrade != nil)
    }

    /// The renewable file, or nil whenever anything is ambiguous: a quick-start
    /// source (its pick replaces it, and it carries no file identity), a
    /// direct/authenticated/local stream, a caller-supplied cloud file that
    /// disagrees with the resolved torrent file, or an account that is not the
    /// one whose key minted this link.
    nonisolated static func renewalTarget(identity: PlaybackIdentity, cacheKey: String?, url: URL,
                                          torrentID: String?, fileID: Int?, torboxKey: String, profile: UUID?,
                                          direct: Bool, quickStart: Bool) -> LinkRenewalTarget? {
        guard !direct, !quickStart, let cacheKey, let file = identity.cloudCaptions else { return nil }
        if let torrentID, torrentID != file.torrentID || fileID != file.videoID { return nil }
        if !torboxKey.isEmpty, DownloadItem.identity(for: torboxKey) != file.account { return nil }
        // The resolved key is remembered only under the account that minted
        // this link, and the provider size only for the file it resolved.
        let account = DebridResolveKey.account(torboxKey)
        let resolveKey = identity.debridLinkKey.flatMap { $0.hasPrefix(account + "/") ? $0 : nil }
        let resolvedFile = torrentID != nil && torrentID == file.torrentID && fileID == file.videoID
        return LinkRenewalTarget.make(identity: identity, cacheKey: cacheKey, url: url, profile: profile,
                                      resolveKey: resolveKey,
                                      sizeBytes: resolvedFile && resolveKey != nil ? identity.debridFileBytes : nil)
    }

    /// The upgraded quick-start pick is renewable only when the link cache
    /// proves exactly which TorBox file it is: an entry under the pick's
    /// episode key, minted for this playback with the account that started
    /// this session, holding this very link, while that account is still the
    /// one configured. Anything else (an addon redirect, another episode, a
    /// changed or removed key, another provider) keeps the pick unrenewed.
    nonisolated static func upgradeRenewalTarget(upgrade: UpgradeTarget, entry: DebridLinkEntry?, linkAccount: String,
                                                 torboxIdentity: String?, currentIdentity: String?,
                                                 providerID: String, profile: UUID?,
                                                 playbackKey: String) -> LinkRenewalTarget? {
        guard providerID.lowercased() == "torbox", let resolveKey = upgrade.resolveKey,
              !linkAccount.isEmpty, resolveKey.hasPrefix(linkAccount + "/"),
              let account = torboxIdentity, !account.isEmpty, currentIdentity == account,
              let entry, entry.url == upgrade.url, entry.playbackKey == playbackKey,
              !entry.torrentID.isEmpty, let fileID = entry.fileID, fileID >= 0,
              !upgrade.cacheKey.isEmpty, let url = URL(string: upgrade.url),
              url.scheme == "https" || url.scheme == "http", CDNRegion.isTorBoxMediaHost(url.host) else { return nil }
        return LinkRenewalTarget(cacheKey: upgrade.cacheKey, torrentID: entry.torrentID, fileID: fileID,
                                 account: account, profile: profile, resolveKey: resolveKey,
                                 playbackKey: playbackKey, sizeBytes: entry.sizeBytes)
    }

    func start() {
        guard !started, !stopped else { return }
        started = true
        guard hooks.events == nil else {
            opened = true
            onState(.buffering)
            return
        }
        walkAway = WalkAwayPause(player: self, sessionID: sessionID, profileID: profileID,
                                  preference: \.pauseOnLockOrDisplaySleep)
        profileChanges = Settings.shared.$activeProfileID.removeDuplicates().dropFirst().sink { [weak self] next in
            guard let self, next != self.profileID else { return }
            if !self.opened { self.finishCleanlyFromPlayer(); return }
            self.releaseScenePreviews()
            SubtitleSyncController.shared.detach(owner: self.sessionID)
        }
        if !usesDirectPlayer && !startLink.isFileURL { playbackSpeed = PlaybackSpeedSession(profileID: profileID) }
        startupTask = Task { [weak self] in
            guard let self, self.canContinueStartup() else { return }
            let player = EmbeddedMPV()
            // Keep cancellation armed through the hop back to AppKit. A new
            // episode can be requested while this task awaits initialization.
            await withTaskCancellationHandler {
                guard let source = await EmbeddedPlaybackOpen.run(
                    prepare: { await self.prepareSource() },
                    renderer: { await self.prepareRenderer(player) }
                ) else { return }
                await self.load(source, into: player)
            } onCancel: {
                player.stop()
            }
        }
    }

    private func canContinueStartup() -> Bool {
        guard !opened, !stopped, !terminalFailure, !Task.isCancelled else { return false }
        guard Settings.shared.activeProfileID == profileID else {
            finishCleanlyFromPlayer()
            return false
        }
        return true
    }

    private func prepareSource() async -> EmbeddedPlaybackOpen.Source? {
        guard canContinueStartup() else { return nil }
        guard !usesDirectPlayer else {
            timeline?.record("embedded direct")
            return .direct
        }
        let daemon = NvpDaemonClient.shared
        timeline?.record("nvp open")
        let enabled = await daemon.setEmbedded(true)
        guard canContinueStartup() else { return nil }
        guard enabled else { fail("The cache could not enable embedded playback."); return nil }
        timeline?.record("daemon embedded acknowledged")
        let accepted = await daemon.open(
            key: cacheKey, url: startURL.absoluteString, start: position, windowID: nil,
            sizeBytes: identity.sizeBytes, durationSeconds: identity.durationSeconds, owner: sessionID)
        guard canContinueStartup() else { return nil }
        let result: NvpProxyResult
        if accepted {
            timeline?.record("daemon open acknowledged")
            result = await daemon.waitForProxy(key: cacheKey, owner: sessionID)
        } else {
            result = await daemon.embeddedProxyStatus(key: cacheKey, owner: sessionID) ?? .unavailable
        }
        guard canContinueStartup(), let proxy = resolveProxy(result) else { return nil }
        timeline?.record("proxy URL ready (not media bytes)")
        return .proxy(proxy)
    }

    private func resolveProxy(_ result: NvpProxyResult) -> URL? {
        switch result {
        case .ready(let url): return url
        case .failed(let issue): failSource(issue, key: cacheKey)
        case .cancelled: finishCleanlyFromPlayer()
        case .timedOut: fail("The cache did not finish preparing this source.")
        case .unavailable: fail("The player could not open this source.")
        }
        return nil
    }

    private func preparePlayer(_ player: EmbeddedMPV) async {
        guard !stopped, !Task.isCancelled else { return }
        timeline?.record("mpv initialize begin")
        let result = await player.start(ipcPath: NvpDaemonClient.embeddedMpvSocketPath,
                                        authenticated: requestHeaders["X-Profile-Id"] != nil)
        guard !stopped, !terminalFailure, !Task.isCancelled else {
            player.stop()
            return
        }
        guard Settings.shared.activeProfileID == profileID else {
            player.stop()
            finishCleanlyFromPlayer()
            return
        }
        switch result {
        case .unavailable:
            fail("This build could not load libmpv. Install mpv with Homebrew or use the external player.")
            return
        case .failed:
            fail("The embedded player could not start.")
            return
        case .cancelled:
            finishCleanlyFromPlayer()
            return
        case .started:
            mpv = player
        }
        timeline?.record("mpv initialized")
        player.onEvent = { [weak self] event in
            self?.handle(event.name, event.value, atEOF: event.atEOF)
        }
        player.onPreviewInvalidated = { [weak self] reason in self?.cancelHover(reason) }
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.mpv?.invalidateHover(.memoryPressure)
            }
        }
        pressure.activate()
        scenePressure = pressure
        player.onShutdown = { [weak self] in
            Task { @MainActor in self?.finishCleanlyFromPlayer() }
        }
        let captions = PlayerCaptionChoices(identity: identity, settings: Settings.shared)
        EmbeddedPlayerWindowController.shared.present(mpv: player, title: identity.title, captions: captions,
                                                       sessionID: sessionID, profileID: profileID, identity: identity)
        EmbeddedPlayerWindowController.shared.onClose = { [weak self] in
            Task { @MainActor in self?.finishCleanlyFromPlayer() }
        }
        player.startEvents()
        timeline?.record("player window presented")
        // Synthetic players must never advertise a fixture to Control
        // Center or take a play/pause command meant for the viewer.
        if !IsolatedRun.isActive, !SnapshotHarness.isActive,
           !OfflinePlaybackHarness.isActive, !StartupPlaybackHarness.isActive {
            NowPlayingBridge.shared.attach(owner: sessionID, client: self)
            loadNowPlayingArtwork()
        }
        startHeartbeat()
        startupDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            guard let self, !self.stopped, !self.firstFrame else { return }
            self.fail("This source did not start playing. Try another source or play from the beginning.")
        }
    }

    /// Check the saved scene only for the user's explicit replacement before
    /// starting the player. Never issue a late seek to correct a live stream.
    private func alignInitialPosition() async {
        guard let profile = identity.resumeMatchProfile, let resumeMatch else { return }
        let aligned = await resumeMatch.adjusted(position, explicitlySelectedBy: profile,
                                                  excluding: localSkip?.segments ?? [])
        guard !stopped, !terminalFailure, !Task.isCancelled, !opened, profile == Settings.shared.activeProfileID else { return }
        position = aligned
    }

    private func prepareRenderer(_ player: EmbeddedMPV) async -> Bool {
        await preparePlayer(player)
        guard canContinueStartup(), mpv === player else { return false }
        outputDelay = PlaybackTrackPreferences.observeDelay { [weak player] seconds in
            player?.setProperty("audio-delay", String(seconds))
        }
        for (name, value) in properties { player.setProperty(name, value) }
        attachTrackSelector()
        if !requestHeaders.isEmpty {
            let fields = requestHeaders.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
            player.setProperty("http-header-fields", fields.joined(separator: ","))
        }
        player.setProperty("keep-open", "yes")
        player.scriptMessage("fastio-meta", identity.title)
        if let script { player.command(["load-script", script]) }
        player.scriptMessage("fastio-reset", "")
        shortcutChanges = PlaybackStore.shared.$settings.map(\.playerShortcuts).removeDuplicates().sink { [weak player] keys in
            player?.setProperty("user-data/fastio-shortcuts", keys.payload)
        }
        loadSkipSegments()
        let ready = await player.waitForRenderer()
        guard canContinueStartup(), mpv === player else { return false }
        guard ready else {
            fail("The video display could not start. Reopen the player and try again.")
            return false
        }
        timeline?.record("renderer ready")
        return true
    }

    private func load(_ source: EmbeddedPlaybackOpen.Source, into player: EmbeddedMPV) async {
        guard canContinueStartup(), mpv === player else { return }
        await alignInitialPosition()
        guard canContinueStartup(), mpv === player, player.rendererReady else { return }
        switch source {
        case .direct:
            opened = true
            timeline?.record("loadfile submitted direct")
            player.loadFile(url: currentURL.absoluteString, start: position)
        case .proxy(let proxy):
            let daemon = NvpDaemonClient.shared
            let health = position >= 1 ? await daemon.startupHealth() : nil
            let supply = health?.key == cacheKey ? health?.recentSupplyBps : nil
            let status = await daemon.confirmEmbeddedProxy(key: cacheKey, owner: sessionID)
            guard canContinueStartup(), mpv === player, player.rendererReady,
                  let confirmed = resolveProxy(status) else { return }
            guard proxy == confirmed else { finishCleanlyFromPlayer(); return }
            let memory = EmbeddedPlaybackMemory(sizeBytes: identity.sizeBytes, durationSeconds: identity.durationSeconds)
            startingReserve = memory.needsStartingReserve(start: position, supplyBps: supply)
            if startingReserve { timeline?.record("collecting 2 s before playback (slow supply measured)") }
            opened = true
            currentURL = proxy
            configurePacketBudget(size: identity.sizeBytes, proxy: proxy)
            timeline?.record("loadfile submitted proxy")
            player.loadFile(url: proxy.absoluteString, start: position, proxyMemory: memory, supplyBps: supply)
        }
    }

    func rejectPlaceholderSource(cacheKey observed: String?) {
        guard !stopped, let observed else { return }
        if let upgrade, observed == upgrade.cacheKey {
            RejectedPlaybackSources.shared.reject(upgrade.sourceAttempt, resolvedURL: upgrade.url, scope: .current, cacheKey: observed)
        } else if observed == cacheKey {
            RejectedPlaybackSources.shared.reject(identity.sourceAttempt, resolvedURL: startURL.absoluteString, scope: .current, cacheKey: observed)
        }
    }

    private var cacheKey: String {
        identity.cacheKey ?? "-/-/\(identity.sizeBytes.map(String.init) ?? "-")"
    }

    private func loadSkipSegments() {
        guard let player = mpv else { return }
        let playback = Settings.shared.playback
        let options = [playback.skipSegmentsEnabled, playback.skipIntroEnabled, playback.skipRecap,
                       playback.skipOutro, playback.autoplayNextEpisode, playback.showLoadingOverlay]
        player.scriptMessage("fastio-options", options.map { $0 ? "1" : "0" }.joined(separator: "|"))
        player.scriptMessage("fastio-sub-profiles", SubtitleRendering.profiles(playback))
        player.scriptMessage("fastio-skip", "")
        guard !startURL.isFileURL, playback.skipSegmentsEnabled else { return }
        let settings = SkipSourceStore.shared.settings
        let enrichment = EnrichmentStore.shared.settings
        let simklID = TrackingCredentialStore.shared.credentials.simklClientID
        localSkip?.stop()
        localSkip = LocalSkipCoordinator(identity: identity, settings: settings) { [weak self] segments in
            self?.mpv?.scriptMessage("fastio-skip", segments.map(\.payload).joined(separator: "\n"))
        }
        skipTask = Task { [weak self] in
            guard let self else { return }
            let segments = await SkipSegmentRepository.shared.intervals(identity: identity,
                settings: settings, enrichment: enrichment, simklClientID: simklID)
            guard !stopped, !Task.isCancelled else { return }
            if let localSkip { localSkip.setOnline(segments); return }
            mpv?.scriptMessage("fastio-skip", segments.map(\.payload).joined(separator: "\n"))
        }
    }

    /// On-device detection waits whenever the player does.
    private func observeLocalSkip() {
        guard durationKnown else { return }
        localSkip?.observe(position: position, duration: duration,
                           stalled: buffering || seeking || !firstFrame)
    }

    func handle(_ name: String, _ value: Any?, atEOF: Bool = false) {
        guard !stopped else { return }
        if name == "user-data/fastio-source", let action = value as? String {
            guard Settings.shared.activeProfileID == profileID else { return }
            if action == "another" { flushProgress(); onAnotherSource() }
            if action.hasPrefix("retry-"), eligibleForRecovery, !seeking,
               recovery.requestRetry(now: ProcessInfo.processInfo.systemUptime) {
                retryAtPlayhead()
                presentRecovery()
            }
            return
        }
        if name == "user-data/fastio-fullscreen", value as? String == "toggle" {
            EmbeddedPlayerWindowController.shared.toggleFullscreen()
            return
        }
        if name == "user-data/fastio-sub-style", let text = value as? String {
            if opened && !terminalFailure { SubtitleRendering.persistSize(text, profileID: profileID) }
            return
        }
        guard !terminalFailure else { return }
        // This playback is over and only its reason is still being looked up.
        // A late seek or restart must not revive it. Quitting still works.
        if explainingFailure {
            guard name == "end-file", let reason = value as? String, reason == "quit" || reason == "stop" else { return }
        }
        defer { if Self.nowPlayingEvents.contains(name) || (name == "time-pos" && (paused || seeking)) { publishNowPlaying() } }
        switch name {
        case "time-pos":
            guard opened, let number = value as? Double, number.isFinite, number >= 0,
                  seekRecovery.acceptsPosition(number) else { return }
            position = number
            upgradePositions?.yield(number)
            if !switching { scrobble.observePosition(position) }
            if firstFrame && !paused && !buffering && !seeking && !switching {
                previewClock.observe(number)
                if sceneAwaitingReserve { updateSceneAdmission() }
            }
            observeLocalSkip()
            if startupProgress.observe(position: number, playing: firstFrame && !paused && !buffering) {
                timeline?.record("playback clock advancing (not display proof)")
                if hooks.events == nil, !switching, !seeking, mpv != nil {
                    EmbeddedPlayerWindowController.shared.theater?.playbackBegan(sessionID: sessionID)
                }
            }
        case "demuxer-cache-duration":
            let playing = opened && firstFrame && !paused && !seeking && !switching && !usesDirectPlayer
            if reserveReport.observe(value as? Double, playing: playing) {
                forwardState(force: true)
            }
            updateSceneAdmission()
        case "duration":
            guard opened, let number = value as? Double, number.isFinite, number > 0 else { return }
            duration = number
            durationKnown = true
            if firstFrame && !archiveConfigured { prepareFirstHover() }
            pushMetadata()
        case "file-loaded":
            if opened { timeline?.record("mpv file loaded (demux ready)") }
        case "playback-restart":
            guard opened, seekRecovery.restart(at: value as? Double, atEOF: atEOF) else { return }
            // Before the first frame there is no seek attempt to catch an empty
            // restart. mpv may already report its keep-open jump to the last frame.
            if !firstFrame, atEOF, !usesDirectPlayer, EmbeddedMPV.proxyPort(currentURL.absoluteString) != nil {
                failEarlyEnd()
                return
            }
            cancelSeekRetry()
            if let landed = value as? Double, landed.isFinite, landed >= 0 {
                position = landed
                upgradePositions?.yield(landed)
            }
            markFirstFrame()
        case "eof-reached":
            // keep-open=yes can reach the final frame without end-file.
            // This includes an HTTP/range failure that mpv reports as EOF.
            if opened, value as? Bool == true { handleEOF(keepOpen: true) }
        case "speed":
            if let rate = value as? Double, rate.isFinite, rate > 0 {
                playbackRate = rate
                if rate != 1 { restorePacketBudget() }
                updateSceneAdmission()
            }
        case "pause":
            guard let next = value as? Bool, next != paused else { return }
            paused = next
            if paused { recovery.observePlayback(clean: false, at: ProcessInfo.processInfo.systemUptime) }
            previewClock = PreviewPlaybackClock()
            updateSceneAdmission()
            forwardState(force: true)
            if paused { clearRecovery() }
            scrobble.pauseChanged(paused, duration: duration)
            resumeMatch?.checkpoint(position: position, duration: duration,
                ready: paused && firstFrame && durationKnown && !switching && !buffering && !seeking && !terminalFailure,
                excluding: localSkip?.segments ?? [])
            if firstFrame && !switching { reportAddonPlaying(!paused) }
            syncLinkRenewal()
            if stillPrompt.pauseChanged(paused) { keepWatching() }
        case "paused-for-cache":
            buffering = value as? Bool ?? false
            if buffering {
                recovery.observePlayback(clean: false, at: ProcessInfo.processInfo.systemUptime)
                restorePacketBudget()
                previewClock = PreviewPlaybackClock()
            }
            forYou?.bufferingChanged(buffering && !paused)
            updateSceneAdmission()
            forwardState(force: true)
            if !buffering, openingReserve {
                // Later stalls resume after mpv's usual second.
                openingReserve = false
                mpv?.setProperty("cache-pause-wait", "1")
            }
            if !buffering { clearRecovery() }
            if buffering, !firstFrame { onState(.buffering) }
            syncLinkRenewal()
        case "seek":
            recovery.observePlayback(clean: false, at: ProcessInfo.processInfo.systemUptime)
            mpv?.invalidateHover(.seek)
            // mpv's seeking property can also describe startup buffering.
            // Forward only the discrete seek event on an already playing file.
            guard let port = playingProxyPort else { return }
            // The seek event carries mpv's new absolute target. The last
            // observed playhead can still describe the file before the seek.
            let target = (value as? Double).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            guard seekRecovery.seek(to: target, duration: durationKnown ? duration : 0,
                                    atEOF: atEOF, now: ProcessInfo.processInfo.systemUptime) else { return }
            cancelSeekRetry()
            // The observed seeking flag can be coalesced away on a fast
            // failure. Only a real restart may confirm the new history row.
            if seekRecovery.awaitingLanding { scrobble.beginSeek() }
            guard hooks.events == nil else { return }
            let key = upgraded ? (upgrade?.cacheKey ?? cacheKey) : cacheKey
            seekSerial &+= 1
            Task { [sessionID, seekSerial] in
                await NvpDaemonClient.shared.commitSeek(key: key, owner: sessionID, port: port,
                                                       serial: seekSerial, targetSeconds: target)
            }
        case "seeking":
            let next = value as? Bool ?? false
            if next != seeking {
                let eligible = !switching && !buffering && hooks.events == nil && Settings.shared.activeProfileID == profileID
                let key = upgraded ? upgrade?.cacheKey : cacheKey
                forYou?.seeking(next, position: position, duration: duration,
                                source: eligible ? SeekAudioInput(url: currentURL, cacheKey: usesDirectPlayer ? nil : key) : nil)
                seeking = next
                if next && !switching { scrobble.beginSeek() }
                previewClock = PreviewPlaybackClock()
                reserveReport.seek(next)
                if next {
                    recovery.observePlayback(clean: false, at: ProcessInfo.processInfo.systemUptime)
                    mpv?.discardHover()
                    restorePacketBudget()
                }
                updateSceneAdmission()
                forwardState(force: true)
                clearRecovery()
                syncLinkRenewal()
            }
        // The selector tells deliberate changes from its own and mpv's picks;
        // raw values only keep the baseline while it classifies.
        case "aid": forYou?.tracks(.audio, value: value as? String, counts: trackSelector?.classifiesChanges != true)
        case "sid": forYou?.tracks(.subtitles, value: value as? String, counts: trackSelector?.classifiesChanges != true)
        case "user-data/fastio-party-input":
            if let payload = value as? String, let sample = playbackControlSample, sample.ready {
                PartySession.shared.playback.viewerInput(payload, sample: sample)
            }
        case "user-data/fastio-build-paused":
            previewBuildPaused = (value as? String) != "no"
            if previewBuildPaused {
                timelineBuilder?.cancel()
                timelineBuilder = nil
            }
        case "user-data/fastio-scene-preview":
            requestScenePreview(ScenePreviewRequest(value as? String))
        case "user-data/fastio-next-still":
            guard !nextAction.dismissed, Settings.shared.activeProfileID == profileID else { return }
            nextCard.request(value as? String, session: sessionID, plan: identity.nextEpisode) { [weak self] in
                guard let self, !self.stopped, !self.terminalFailure, !self.nextAction.dismissed,
                      Settings.shared.activeProfileID == self.profileID else { return }
                self.publishNextCard()
            }
        case "user-data/fastio-next":
            handleNextRequest(value as? String)
        case "end-file":
            cancelSeekRetry()
            let reason = value as? String
            if switching, reason == "stop" || reason == "redirect" {
                return
            } else if switching, reason == "error" {
                Task { await revertSwitch() }
            } else if reason == "error" {
                explainReadFailure()
            } else if reason == "quit" || reason == "stop" {
                finishCleanlyFromPlayer()
            } else if reason == "eof" {
                handleEOF()
            }
        default:
            break
        }
    }

    private func failSource(_ issue: ProviderSourceIssue, key: String?) {
        if issue == .placeholder {
            rejectPlaceholderSource(cacheKey: key)
            if !firstFrame, key == cacheKey, onStartupPlaceholder() { stop(); return }
        }
        fail(issue.message)
    }

    private func explainReadFailure(
        fallback: String = "Fastio couldn’t open this video. The file may be unavailable or in an unsupported format."
    ) {
        guard !usesDirectPlayer else { fail(fallback); return }
        guard !explainingFailure else { return }
        // Tests replay events without a helper to ask.
        guard hooks.events == nil || hooks.sourceIssue != nil else { fail(fallback); return }
        explainingFailure = true
        cancelHover()
        let key = upgraded ? upgrade?.cacheKey ?? cacheKey : cacheKey
        let lookup = hooks.sourceIssue
        Task { [weak self] in
            let issue: ProviderSourceIssue?
            if let lookup { issue = await lookup() } else { issue = await Self.sourceIssue(for: key) }
            guard let self, !self.stopped, !self.terminalFailure else { return }
            if let issue { self.failSource(issue, key: key) }
            else { self.fail(fallback) }
        }
    }

    private static func sourceIssue(for key: String) async -> ProviderSourceIssue? {
        let daemon = NvpDaemonClient.shared
        let known = await daemon.knownSourceIssue(for: key)
        if known == .placeholder { return known }
        let health = await daemon.playbackStats().health
        let latest = await daemon.knownSourceIssue(for: key)
        return .explaining(current: health?.key == key ? health?.sourceIssue : nil, remembered: latest ?? known)
    }

    private var playingProxyPort: Int? {
        guard opened, firstFrame, !usesDirectPlayer, !switching, !replacingSceneSource,
              Settings.shared.activeProfileID == profileID else { return nil }
        return EmbeddedMPV.proxyPort(currentURL.absoluteString)
    }

    private func handleEOF(keepOpen: Bool = false, canWait: Bool = true) {
        guard opened else { return }
        // A replacement's old file can report EOF while the new file loads.
        // Its end-file error is handled by the upgrade fallback separately.
        guard !switching else { return }
        switch seekRecovery.end(keepOpen: keepOpen, now: ProcessInfo.processInfo.systemUptime, canWait: canWait) {
        case .normal: break
        case .waitForJump:
            // Queued events usually precede observed properties. If EOF
            // wins, allow one short turn for the restart and internal seek.
            guard seekRetry == nil else { return }
            seekRetry = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, !Task.isCancelled, !stopped, !terminalFailure else { return }
                seekRetry = nil
                handleEOF(keepOpen: true, canWait: false)
            }
            return
        case .checking: return
        case .failed:
            failEarlyEnd()
            return
        case .retry(let target):
            cancelSeekRetry()
            retryFailedSeek(to: target)
            return
        }
        // A remembered resume position is not evidence of successful playback.
        // Unknown-length media can end normally once it has actually played.
        if firstFrame, duration <= 0 || position >= duration - 5 {
            forYou?.end(.completed, position: position, duration: duration)
            if identity.nextEpisode != nil, Settings.shared.activeProfileID == profileID,
               nextAction.atEnd(enabled: Settings.shared.playback.autoplayNextEpisode && !holdsAutomaticAdvance,
                                ready: firstFrame, position: position, duration: duration) { onNextAtEnd() }
            if !stopped, !terminalFailure { onNaturalEnd?() }
            finishCleanlyFromPlayer()
        } else {
            failEarlyEnd()
        }
    }

    private func failEarlyEnd() {
        cancelSeekRetry()
        truncatedEnd = true
        explainReadFailure(fallback: firstFrame ? "The stream ended early. Try another source."
            : "This source returned no playable video. Try another source or play from the beginning.")
    }

    private func cancelSeekRetry() {
        seekRetry?.cancel()
        seekRetry = nil
    }

    private func supersedeSeek() {
        cancelSeekRetry()
        seekRecovery.supersede()
    }

    private func retryFailedSeek(to target: Double) {
        guard !paused, let port = playingProxyPort else { failEarlyEnd(); return }
        let key = upgraded ? (upgrade?.cacheKey ?? cacheKey) : cacheKey
        let proxy = currentURL
        let simulated = hooks.events != nil
        let lookup = hooks.sourceIssue
        seekRetry = Task { [weak self, sessionID] in
            guard !Task.isCancelled else { return }
            // Read only the connected helper. An outage, backoff, incomplete
            // file or replacement owner must never trigger another media GET.
            let allowed: Bool
            let issue: ProviderSourceIssue?
            if simulated {
                issue = await lookup?()
                allowed = true
            } else {
                let daemon = NvpDaemonClient.shared
                let health = await daemon.passivePlaybackHealth(key: key)
                let known = await daemon.knownSourceIssue(for: key)
                issue = .explaining(current: health?.key == key ? health?.sourceIssue : nil, remembered: known)
                let status = await daemon.embeddedProxyStatus(key: key, owner: sessionID)
                allowed = status == .ready(proxy) && EmbeddedSeekRecovery.canRetry(health, key: key)
            }
            guard !Task.isCancelled, let self, !stopped, !terminalFailure, !explainingFailure else { return }
            guard playingProxyPort == port else { finishCleanlyFromPlayer(); return }
            if let issue {
                truncatedEnd = true
                failSource(issue, key: key)
                return
            }
            guard allowed, !paused, mpv != nil || hooks.embeddedCommand != nil,
                  seekRecovery.beginRetry(now: ProcessInfo.processInfo.systemUptime) else {
                failEarlyEnd()
                return
            }
            seekExactly(to: target)
            onState(.buffering)
            // The failed seek may leave eof-reached true throughout the
            // retry. Bound that case even when no new notification arrives.
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            if !Task.isCancelled, !stopped, !terminalFailure { failEarlyEnd() }
        }
    }

    private func forwardState(force: Bool = false) {
        guard !usesDirectPlayer, opened, !stopped, !terminalFailure, !switching, Settings.shared.activeProfileID == profileID,
              let line = reserveReport.line(position: position, duration: duration, paused: paused, buffering: buffering,
                                            frame: firstFrame, force: force) else { return }
        if let report = hooks.reserveReport { report(line); return }
        guard hooks.events == nil else { return }
        let key = upgraded ? (upgrade?.cacheKey ?? cacheKey) : cacheKey
        let port = canReducePackets ? currentURL.port : nil
        let healthy = PlaybackDeviceHeadroom.shared.allowsExtraWork
        if !healthy, sceneRequest == nil, timelineBuilder != nil || sceneStartup != nil {
            cancelScenePreparation()
        }
        let message = line + (advancingHover ? " preview_progress=1" : "")
            + (healthy && port != nil ? " extra_fill=1" : "")
        let started = ProcessInfo.processInfo.systemUptime
        packetRevision &+= 1
        let revision = packetRevision
        Task { [weak self, sessionID] in
            let reserve = await NvpDaemonClient.shared.forwardMPVState(message, key: key, packetPort: port,
                                                                       owner: sessionID)
            guard let self, let port, self.currentURL.port == port, revision == self.packetRevision,
                  self.canReducePackets, Settings.shared.activeProfileID == self.profileID else { return }
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            let fresh = elapsed < 1 ? reserve : nil
            if let calibrated = self.packetCalibration?.receive(fresh) {
                self.packetBudget = calibrated
                self.mpv?.setProperty("demuxer-donate-buffer", "no")
            }
            if self.packetCalibration?.remaining == 0 { self.packetCalibration = nil }
            let next = self.packetBudget?.observe(fresh, packets: self.reserveReport.seconds,
                                                   now: started)
            self.applyPacketLimits(next)
        }
    }

    private var canReducePackets: Bool {
        (packetBudget != nil || packetCalibration != nil)
            && !stopped && !terminalFailure && firstFrame && playbackRate == 1
            && !paused && !buffering && !seeking && !switching && !usesDirectPlayer
    }

    private func configurePacketBudget(size: Int64?, proxy: URL) {
        cancelSeekRetry()
        seekRecovery = EmbeddedSeekRecovery()
        restorePacketBudget()
        packetBudget = nil
        packetCalibration = nil
        guard EmbeddedMPV.proxyPort(proxy.absoluteString) != nil else { return }
        packetBudget = EmbeddedPacketBudget(sizeBytes: size, duration: identity.durationSeconds)
        packetCalibration = .init(size: size, duration: identity.durationSeconds)
        // On a slow fill, mpv otherwise gives almost the entire forward
        // allowance to already-played packets. Reserve that RAM for new data.
        // This only affects the excess, never the configured rewind budget.
        mpv?.setProperty("demuxer-donate-buffer", packetBudget == nil ? "yes" : "no")
    }

    private func restorePacketBudget() {
        packetRevision &+= 1
        let limits = packetBudget?.restore(now: ProcessInfo.processInfo.systemUptime)
        applyPacketLimits(limits)
    }

    private func applyPacketLimits(_ limits: EmbeddedPacketBudget.Limits?) {
        guard let limits, let mpv, !stopped else { return }
        mpv.setProperty("demuxer-max-back-bytes", "\(limits.backMiB)MiB")
        mpv.setProperty("demuxer-max-bytes", "\(limits.forwardMiB)MiB")
        mpv.setProperty("cache-secs", String(limits.seconds))
    }

    private var previewSeconds: Double? {
        guard let packetBudget, let packets = reserveReport.seconds, packets >= 2 else { return reserveReport.seconds }
        return packetBudget.availableForPreviews(packets: packets, now: ProcessInfo.processInfo.systemUptime)
    }

    private var advancingHover: Bool {
        sceneRequest != nil && firstFrame && !paused && !buffering && !seeking
            && !switching && !stopped && !terminalFailure && previewClock.advancing()
    }

    private var sceneNetworkReady: Bool {
        !usesDirectPlayer && sceneReserveReady
    }

    private var sceneReserveReady: Bool {
        let helper = helperReserve.flatMap { ProcessInfo.processInfo.systemUptime - $0.at <= 2 ? $0.seconds : nil }
        return ScenePreview.mayFetch(paused: paused, buffering: buffering,
            seeking: seeking, ahead: previewSeconds, rate: playbackRate, growing: reserveReport.growing(),
            helperAhead: sceneRequest == nil ? nil : helper, advancing: advancingHover)
    }

    private func clearSceneProbe() {
        sceneProbe?.cancel()
        sceneProbe = nil
        helperReserve = nil
        lastSceneProbe = -.infinity
        lastSceneReport = -.infinity
    }

    // One outstanding local probe per session. Pointer movement shares it.
    // A held hover can retry on the existing playback heartbeat.
    private func checkSceneReserve() {
        let now = ProcessInfo.processInfo.systemUptime
        guard sceneProbe == nil, let target = sceneRequest, !sceneNetworkReady, now - lastSceneProbe >= 0.5,
              firstFrame, !usesDirectPlayer, !switching, !stopped, !terminalFailure, !seeking,
              !buffering, !paused, playbackRate <= 1, (reserveReport.seconds ?? 0) >= 0.75,
              let port = currentURL.port, Settings.shared.activeProfileID == profileID else { return }
        lastSceneProbe = now
        let key = upgraded ? upgrade?.cacheKey ?? cacheKey : cacheKey
        let worker = scenePreview, proxy = currentURL
        sceneProbe = Task { [weak self] in
            let seconds = await NvpDaemonClient.shared.previewReserve(key: key, port: port)
            guard let self, !Task.isCancelled else { return }
            sceneProbe = nil
            guard let seconds, ownsSceneSource(worker, url: proxy), let latest = sceneRequest,
                  latest.width == target.width, latest.height == target.height, !buffering else { return }
            helperReserve = (seconds, now)
            updateSceneAdmission()
        }
    }

    private func updateSceneAdmission() {
        if !paused && (previewSeconds ?? 0) < 8 * max(1, playbackRate), timelineBuilder != nil {
            timelineBuilder?.cancel()
            timelineBuilder = nil
        }
        if seeking || Settings.shared.activeProfileID != profileID {
            cancelHover(seeking ? .seek : .source)
            return
        }
        if buffering {
            cancelScenePreparation()
            clearSceneProbe()
        }
        guard let request = sceneRequest else { return }
        updateSceneWarm()
        guard sceneReserveReady else {
            // Reserve pressure cancels *all* reads, including passed cues.
            // Keep the visible surface and destination for a healthy wake.
            if sceneReads.count > 0 || sceneDeadline != nil || sceneIndexTask != nil {
                cancelSceneReads(.reserve)
            }
            if sceneHover.phase == .remote,
               !sceneHover.miss(request, reason: .busy, at: ProcessInfo.processInfo.systemUptime) {
                finishScene(request, frame: nil)
                return
            }
            if sceneHover.phase != .settled {
                _ = sceneHover.admit(request, ready: false, at: ProcessInfo.processInfo.systemUptime)
                checkSceneReserve()
            }
            return
        }
        if sceneAwaitingReserve {
            sceneHover.resumeLocalIfNeeded()
            pumpScene()
        }
    }

    // Reuse the heartbeat. No new timer, speculative movie reads, or
    // decoding while the player is seeking, starved or off the current file.
    private func prepareFirstHover() {
        guard firstFrame, opened, durationKnown, duration > 1, !stopped, !switching, !terminalFailure,
              mpv?.sceneVisible == true, !explainingFailure, !replacingSceneSource,
              !usesDirectPlayer, !seeking, !buffering, upgrade == nil, identity.scenePreview == nil,
              let profileID, Settings.shared.activeProfileID == profileID else { return }
        let worker = scenePreview, proxy = currentURL
        if !archiveConfigured {
            archiveConfigured = true
            let item = identity.itemID, key = identity.cacheKey, size = identity.sizeBytes, runtime = duration
            sceneArchiveSetup = Task { [weak self] in
                let status = await worker.configure(proxy: proxy, profile: profileID, item: item,
                                                    duration: runtime, size: size, key: key)
                guard let self, self.ownsSceneSource(worker, url: proxy) else { return }
                self.sceneArchiveSetup = nil
                self.mpv?.setProperty("user-data/fastio-preview-archive", status)
            }
        }
        guard sceneRequest == nil, PlaybackDeviceHeadroom.shared.allowsExtraWork, let start = firstSceneTime,
              ProcessInfo.processInfo.systemUptime - start >= 5,
              paused || (previewSeconds ?? 0) >= 8 * max(1, playbackRate) else { return }
        if !connectionPrepared && !previewConfigured && previewSetup == nil {
            connectionPrepared = true
            sceneStartup = Task(priority: .utility) { await worker.prime(proxy) }
        }
        startTimelinePreparation(worker: worker, proxy: proxy)
    }

    private func startTimelinePreparation(worker: ScenePreview, proxy: URL) {
        let now = ProcessInfo.processInfo.systemUptime
        let indexOnly = previewBuildPaused
        guard (!indexOnly || lastCoverage == nil), identity.mediaType == .movie, timelineBuilder == nil, now >= nextPreparation,
              let start = firstSceneTime, now - start >= 7, duration >= 60,
              PlaybackDeviceHeadroom.shared.allowsExtraWork,
              !paused || NSApp?.isActive == true else { return }
        if indexOnly {
            // Avoid repeated probes if this source does not offer cues.
            nextPreparation = now + 15
        } else if previewPath == nil {
            let path = NWPathMonitor()
            path.start(queue: DispatchQueue.global(qos: .utility))
            previewPath = path
            return
        }
        if !indexOnly {
            guard let path = previewPath?.currentPath, path.status == .satisfied,
                  !path.isExpensive, !path.isConstrained else { return }
        }
        let at = position, token = previewConfigured ? sessionID : nil
        timelineBuilder = Task(priority: .utility) { [weak self] in
            let coverage = await worker.prepareTimeline(proxy, position: at, token: token, indexOnly: indexOnly)
            guard let self, self.ownsSceneSource(worker, url: proxy) else { return }
            self.timelineBuilder = nil
            guard self.sceneRequest == nil, !self.buffering, let coverage, self.lastCoverage != coverage else { return }
            if indexOnly { self.nextPreparation = now }
            self.lastCoverage = coverage
            self.mpv?.setProperty("user-data/fastio-preview-coverage", coverage)
        }
    }

    private func cancelScenePreparation() {
        timelineBuilder?.cancel()
        timelineBuilder = nil
        nextPreparation = ProcessInfo.processInfo.systemUptime + 1.5
        sceneStartup?.cancel()
        sceneStartup = nil
    }

    // Existing movie results can warm the index after the first frame.
    // A cached resume may need one refresh after startup to locate 720p.
    private func preparePreviewIfReady() {
        let afterStartup = firstSceneTime.map { ProcessInfo.processInfo.systemUptime - $0 >= 5 } ?? false
        guard mpv?.sceneVisible == true, !explainingFailure, !replacingSceneSource, sceneHover.phase != .local,
              !previewConfigured, previewSetup == nil, !requestedListing,
              !checkedListing || sceneRequest != nil || afterStartup,
              firstFrame, durationKnown, duration > 1, !stopped, !terminalFailure, !switching,
              upgrade == nil, sceneNetworkReady,
              sceneRequest != nil || PlaybackDeviceHeadroom.shared.allowsExtraWork,
              sceneRequest != nil || paused || (previewSeconds ?? 0) >= 8 * max(1, playbackRate),
              identity.mediaType == .movie, identity.scenePreview == nil, let port = currentURL.port,
              let source, source.type == "movie", source.season == nil, source.episode == nil,
              let filename = source.matchName, let bytes = identity.sizeBytes, bytes >= 10_000_000_000,
              let base = source.addonBase, let profileID, Settings.shared.activeProfileID == profileID,
              let addon = Settings.shared.addons.first(where: { $0.enabled && $0.manifestURL == base }),
              let client = addon.makeClient() else { return }
        let demand = sceneRequest != nil || afterStartup
        checkedListing = true
        requestedListing = demand
        let scope = PlaybackSourceAttempt.Scope.current
        let worker = scenePreview, proxy = currentURL
        previewSetup = Task(priority: .utility) { [weak self] in
            let candidate = await PreviewRendition.candidate(client: client, id: source.id, filename: filename,
                                                            playingBytes: bytes, allowRefresh: demand)
            guard let self, self.ownsSceneSource(worker, url: proxy) else { return }
            defer { if !Task.isCancelled { self.previewSetup = nil } }
            guard let candidate, let url = candidate.url, let size = candidate.exactSizeBytes,
                  !stopped, !terminalFailure, !switching, sceneNetworkReady, currentURL.port == port,
                  Settings.shared.activeProfileID == profileID, PlaybackSourceAttempt.Scope.current == scope,
                  Settings.shared.addons.contains(where: { $0.enabled && $0.manifestURL == base }),
                  !RejectedPlaybackSources.shared.excludes(candidate, scope: scope) else { return }
            let prepared = await NvpDaemonClient.shared.preparePreview(key: cacheKey, port: port,
                token: sessionID, url: url, bytes: size, duration: duration)
            guard self.ownsSceneSource(worker, url: proxy), self.sceneNetworkReady,
                  PlaybackSourceAttempt.Scope.current == scope,
                  Settings.shared.addons.contains(where: { $0.enabled && $0.manifestURL == base }) else { return }
            self.previewConfigured = prepared
        }
    }

    private var sceneInput: ScenePreview.Input {
        if currentURL.isFileURL { return .file(currentURL) }
        return usesDirectPlayer ? .none : .proxy(currentURL)
    }

    private var sceneSheet: ScenePreviewSheet? {
        upgraded ? upgrade?.scenePreview : identity.scenePreview
    }

    /// The worker is private to one load, even if a replacement reuses the
    /// same loopback port. A request also owns its exact dimensions and ID.
    private func ownsSceneSource(_ worker: ScenePreview, url: URL) -> Bool {
        !Task.isCancelled && scenePreview === worker && currentURL == url && mpv != nil
            && opened && firstFrame && !stopped && !switching && !terminalFailure
            && !explainingFailure && !replacingSceneSource && !seeking && Settings.shared.activeProfileID == profileID
    }

    private func ownsScene(_ request: ScenePreviewRequest, worker: ScenePreview, url: URL) -> Bool {
        sceneRequest == request && ownsSceneSource(worker, url: url) && mpv?.isCurrentScene(request.id) == true
    }

    private func cancelSceneSetup() {
        clearSceneProbe()
        if sceneArchiveSetup != nil {
            sceneArchiveSetup?.cancel()
            sceneArchiveSetup = nil
            archiveConfigured = false
        }
        previewSetup?.cancel()
        previewSetup = nil
    }

    private func cancelSceneReads(_ reason: SceneInterruption) {
        sceneDeadline?.cancel()
        sceneDeadline = nil
        sceneIndexTask?.cancel()
        sceneIndexTask = nil
        sceneReads.cancelAll(reason)
    }

    private func cancelHover(_ reason: SceneInterruption = .leave) {
        let hadWork = sceneRequest != nil || sceneReads.count > 0 || timelineBuilder != nil
        let through = sceneRequest?.id ?? 0
        cancelSceneReads(reason)
        cancelSceneWarm(reason)
        mpv?.onScene?(nil, nil)
        sceneHover.cancel()
        cancelScenePreparation()
        cancelSceneSetup()
        if hadWork || reason == .memoryPressure {
            let worker = scenePreview
            Task {
                await worker.cancelOutstanding(through: through)
                if reason == .memoryPressure { await worker.releaseMemory() }
            }
        }
    }

    private func requestScenePreview(_ request: ScenePreviewRequest?) {
        guard let request, ownsSceneSource(scenePreview, url: currentURL),
              mpv?.sceneVisible == true else {
            cancelHover()
            return
        }
        let token = previewConfigured ? sessionID : nil
        let plan = sceneReads.plan
        let hit = sceneReads.images.lookup(at: request.time, rendition: token, plan: plan)
        let key = sceneReads.key(for: request, rendition: token, knownCue: hit?.cue)
        let same = key == sceneReads.desired
        let prior = sceneHover.phase
        let now = ProcessInfo.processInfo.systemUptime
        guard sceneHover.replace(with: request, at: now, sameCue: same) else { return }
        if prior == .idle { cancelScenePreparation() }
        // Keep a pending sweep deadline across movement. A per-cue retry,
        // however, must never block a new destination or a memory hit.
        if !same && prior == .delayed {
            sceneDeadline?.cancel()
            sceneDeadline = nil
        }
        sceneReads.select(key)
        if let hit {
            finishScene(request, frame: hit, report: !same || prior != .settled)
            return
        }
        mpv?.onScene?(request, nil)
        if let attempt = sceneReads.joinedAttempt, attempt > 0 { sceneHover.join(attempt: attempt) }
        pumpScene()
        updateSceneWarm()
    }

    // A small rendition's thumbnail says nothing about the playing file, but
    // its cue still names the place a click would seek to. Sheets have no cue.
    private func stepSceneWarm(ready: Bool, at now: Double) -> SceneWarmDwell.Step {
        guard let request = sceneRequest, let key = sceneReads.desired, sceneSheet == nil,
              case .proxy = sceneInput, ownsSceneSource(scenePreview, url: currentURL) else {
            sceneWarm.cancel()
            return .idle
        }
        let cue = ready ? sceneReads.resolved(key, at: request.time) : nil
        return sceneWarm.step(on: key, resolved: cue, reserve: sceneWarmReserve, seeking: seeking, at: now)
    }

    private var sceneWarmReserve: Double { buffering ? 0 : (previewSeconds ?? 0) / max(1, playbackRate) }

    /// One `warm=1` request after the pointer has rested on a cue, so that a
    /// click there starts from local bytes. The helper keeps its own limits
    /// and never uses the last free connection, so wait for every thumbnail
    /// read to end before spending a cue's only request.
    private func updateSceneWarm() {
        let now = ProcessInfo.processInfo.systemUptime
        if sceneWarmReserve < SceneWarmDwell.minimumReserve {
            sceneWarmRead?.cancel()
            sceneWarmRead = nil
        }
        let ready = sceneHover.phase == .settled && sceneReads.count == 0 && !sceneHover.coolingDown(at: now)
        switch stepSceneWarm(ready: ready, at: now) {
        case .wait(let seconds) where ready:
            // Movement inside the cue keeps the timer it already has.
            guard let key = sceneReads.desired, sceneWarmTimer?.key != key else { return }
            clearSceneWarmTimer()
            let task = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                sceneWarmTimer = nil
                updateSceneWarm()
            }
            sceneWarmTimer = (key, task)
        case .send:
            clearSceneWarmTimer()
            guard let time = sceneRequest?.time, case .proxy(let url) = sceneInput else { return }
            let worker = scenePreview
            sceneWarmRead?.cancel()
            sceneWarmRead = Task(priority: .utility) { _ = await worker.warm(url, at: time) }
        case .idle, .hold, .wait:
            // The read that is still running steps the dwell when it ends.
            clearSceneWarmTimer()
        }
    }

    /// True when the pointer had already rested here before its thumbnail
    /// could be requested. That one request then does both jobs.
    private func warmsWithThumbnail(_ key: SceneReadScheduler.Key, attempt: Int, at now: Double) -> Bool {
        guard attempt > 0, key.rendition == nil, sceneReads.count == 0,
              case .send = stepSceneWarm(ready: true, at: now) else { return false }
        clearSceneWarmTimer()
        return true
    }

    private func clearSceneWarmTimer() {
        sceneWarmTimer?.task.cancel()
        sceneWarmTimer = nil
    }

    // A request already on its way may finish after a leave or a click. It is
    // the only one its cue gets, and a click wants exactly those bytes.
    private func cancelSceneWarm(_ reason: SceneInterruption) {
        clearSceneWarmTimer()
        sceneWarm.cancel()
        guard reason == .source || reason == .memoryPressure else { return }
        sceneWarmRead?.cancel()
        sceneWarmRead = nil
        if reason == .source { sceneWarm = SceneWarmDwell() }
    }

    /// The timer owns no request or image. Movement only replaces the
    /// destination that will be sampled when this single deadline fires.
    private func waitForScene(_ seconds: Double) {
        guard sceneDeadline == nil else { return }
        sceneDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            sceneDeadline = nil
            pumpScene()
        }
    }

    private func fetchSceneIndexIfNeeded(_ token: UUID?, now: Double) {
        guard sceneIndexTask == nil, case .proxy(let url) = sceneInput, sceneSheet == nil,
              sceneReads.plan?.small != (token != nil), now >= nextSceneIndex else { return }
        let worker = scenePreview
        nextSceneIndex = now + 2
        sceneIndexTask = Task { [weak self] in
            let plan = await worker.hoverPlan(url, token: token)
            guard let self, !Task.isCancelled, self.ownsSceneSource(worker, url: url) else { return }
            sceneIndexTask = nil
            if let plan { sceneReads.plan = plan }
        }
    }

    private func pumpScene() {
        guard let request = sceneRequest, let key = sceneReads.desired,
              ownsScene(request, worker: scenePreview, url: currentURL) else { return }
        guard sceneReserveReady else { updateSceneAdmission(); return }
        guard sceneDeadline == nil, !sceneReads.full, sceneReads.joinedAttempt == nil else { return }
        switch sceneHover.phase {
        case .local:
            let now = ProcessInfo.processInfo.systemUptime
            let delay = sceneReads.probeDelay(at: now)
            if delay > 0 { waitForScene(delay); return }
            fetchSceneIndexIfNeeded(key.rendition, now: now)
            // Admit before the asynchronous archive lookup. Otherwise a
            // sequence of slow disk misses could starve the network while
            // hovering at 120 Hz, even though no task was explicitly cancelled.
            if (!usesDirectPlayer || sceneSheet != nil) && sceneHover.remoteDelay(at: now) == 0 {
                admitScene(request)
            } else {
                startSceneRead(request, key: key, attempt: 0, at: now)
            }
        case .reserve, .delayed:
            admitScene(request)
        default: break
        }
    }

    private func admitScene(_ request: ScenePreviewRequest) {
        guard let key = sceneReads.desired, !sceneReads.full, sceneReads.joinedAttempt == nil,
              ownsScene(request, worker: scenePreview, url: currentURL) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        switch sceneHover.admit(request, ready: sceneReserveReady, at: now) {
        case .ignore: return
        case .reserve:
            updateSceneAdmission()
            return
        case .delay(let seconds):
            waitForScene(seconds)
            return
        case .start: break
        }
        if !usesDirectPlayer, !paused, (reserveReport.seconds ?? 0) < 8 * max(1, playbackRate),
           now - lastSceneReport >= 0.5 {
            lastSceneReport = now
            forwardState(force: true)
        }
        preparePreviewIfReady()
        startSceneRead(request, key: key, attempt: sceneHover.attempts, at: now)
    }

    private func startSceneRead(_ sampled: ScenePreviewRequest, key: SceneReadScheduler.Key,
                                attempt: Int, at now: Double) {
        let worker = scenePreview, url = currentURL, input = sceneInput, sheet = sceneSheet
        let warm = warmsWithThumbnail(key, attempt: attempt, at: now)
        sceneReads.start(key, request: sampled, attempt: attempt, at: now) { [weak self] in
            let frame: ScenePreview.Picture?
            let miss: PreviewMiss
            do {
                frame = try await worker.picture(sampled, input: input, sheet: sheet, network: attempt != 0,
                                                 token: key.rendition, warm: warm) { [weak self] in
                    guard let self, attempt == 1, self.sceneReads.desired == key,
                          let current = self.sceneRequest else { return false }
                    return await self.renewPreviewLink(for: current, worker: worker, url: url)
                }
                miss = .unavailable
            } catch {
                frame = nil
                miss = error as? PreviewMiss ?? .unavailable
            }
            guard let self, !Task.isCancelled, self.ownsSceneSource(worker, url: url),
                  self.sceneReads.finish(key, request: sampled, picture: frame),
                  let current = self.sceneRequest else { return }
            if let frame {
                let matches = frame.cue == nil
                    ? sampled.time == current.time && sampled.width == current.width && sampled.height == current.height
                    : Self.covers(sampled, current: current, cue: frame.cue)
                if matches, key.rendition == self.sceneReads.desired?.rendition {
                    self.finishScene(current, frame: frame)
                    return
                }
            }
            guard self.sceneReads.desired == key, self.sceneHover.phase != .settled else {
                self.sceneHover.respectCooldown(miss, at: ProcessInfo.processInfo.systemUptime)
                self.pumpScene()
                self.updateSceneWarm()
                return
            }
            if attempt == 0, !self.usesDirectPlayer || sheet != nil {
                self.admitScene(current)
            } else if attempt > 0, self.sceneHover.miss(current, reason: miss, at: ProcessInfo.processInfo.systemUptime) {
                self.pumpScene()
            } else {
                self.finishScene(current, frame: nil)
            }
        }
    }

    private func finishScene(_ request: ScenePreviewRequest, frame: ScenePreview.Picture?, report: Bool = true) {
        guard sceneRequest == request, let mpv else { return }
        sceneDeadline?.cancel()
        sceneDeadline = nil
        let now = ProcessInfo.processInfo.systemUptime
        sceneHover.finish(request, at: now)
        updateSceneWarm()
        guard mpv.isCurrentScene(request.id) else { return }
        if let frame { mpv.onScene?(request, frame.image) }
        guard report else { return }
        let counts = mpv.pointerCounts
        let timing = sceneHover.timing(frame: frame, at: now, moves: counts.moves, activity: counts.activity)
        mpv.reportScene(id: request.id, timing: timing)
    }

    nonisolated static func covers(_ sampled: ScenePreviewRequest, current: ScenePreviewRequest,
                                   cue: Range<Double>?) -> Bool {
        guard sampled == current || sampled.id < current.id,
              sampled.width == current.width, sampled.height == current.height,
              let cue, cue.contains(sampled.time) else { return false }
        return SceneTimeline.interval(from: cue.lowerBound, to: cue.upperBound, containing: current.time) != nil
    }

    // Renew only a verified file on this profile. Do not reload mpv or
    // replace the playback stream just because a thumbnail URL expired.
    private func renewPreviewLink(for request: ScenePreviewRequest, worker: ScenePreview, url: URL) async -> Bool {
        guard ownsScene(request, worker: worker, url: url), !upgraded, sceneNetworkReady,
              let file = identity.cloudCaptions, let port = url.port,
              Settings.shared.debrid.providerID.lowercased() == "torbox" else { return false }
        let key = Settings.shared.debrid.torboxAPIKey
        guard !key.isEmpty, DownloadItem.identity(for: key) == file.account,
              let fresh = try? await TorBoxClient(apiKey: key).requestDownloadURL(
                  torrentID: file.torrentID, fileID: file.videoID, failedHost: nil, forceRefresh: true),
              ownsScene(request, worker: worker, url: url), !upgraded, sceneNetworkReady,
              fresh.scheme == "https", Settings.shared.debrid.torboxAPIKey == key,
              Settings.shared.debrid.providerID.lowercased() == "torbox" else { return false }
        let updated = await NvpDaemonClient.shared.updatePreviewURL(key: cacheKey, port: port, url: fresh.absoluteString)
        return updated && ownsScene(request, worker: worker, url: url) && sceneNetworkReady
            && !upgraded && Settings.shared.debrid.torboxAPIKey == key
    }

    private func releaseScenePreviews() {
        previewClock = PreviewPlaybackClock()
        mpv?.discardHover()
        cancelHover(.source)
        sceneHover.resetSource()
        nextSceneIndex = -.infinity
        previewConfigured = false
        checkedListing = false
        requestedListing = false
        firstSceneTime = nil
        connectionPrepared = false
        archiveConfigured = false
        previewPath?.cancel()
        previewPath = nil
        lastCoverage = nil
        previewBuildPaused = true
        let old = scenePreview
        scenePreview = ScenePreview()
        Task { await old.close() }
    }

    private func markFirstFrame() {
        guard !stopped, !terminalFailure else { return }
        scrobble.ready(position: position, duration: duration, paused: paused, reportSeek: !switching)
        if !firstFrame { timeline?.record("mpv playback restart (decoder ready)") }
        if switching { finishSwitch() }
        recovery.reset()
        recoveryGeneration &+= 1
        publishedRecovery = .clear
        firstFrame = true
        if firstSceneTime == nil { firstSceneTime = ProcessInfo.processInfo.systemUptime }
        forYou?.start(position: position, duration: duration)
        reportAddonPlaying(!paused)
        startupDeadline?.cancel()
        truncatedEnd = false
        if startingReserve {
            // mpv still holds this first picture until the reserve is there and
            // reports that itself. The option also applies to every seek, so
            // only the opening uses it.
            startingReserve = false
            openingReserve = true
            mpv?.setProperty("cache-pause-initial", "no")
        } else { buffering = false }
        if !archiveConfigured { prepareFirstHover() }
        forwardState(force: true)
        mpv?.scriptMessage("fastio-first-frame", "")
        mpv?.scriptMessage("fastio-status", "")
        pushMetadata()
        // PlayerBridge attaches ordinary streams. For header-authenticated
        // direct playback this is the owner of the actual media request.
        if !requestHeaders.isEmpty, mpv != nil, hooks.events == nil,
           Settings.shared.activeProfileID == profileID, PlayerBridge.shared.agentSession === self {
            SubtitleSyncController.shared.attach(mediaURL: currentURL, session: PlayerBridge.shared.playGeneration,
                socketPath: NvpDaemonClient.embeddedMpvSocketPath, requestHeaders: requestHeaders, owner: sessionID)
        }
        onState(.playing)
        if upgradeTask == nil, let upgrade, !usesDirectPlayer {
            upgradeTask = Task { [weak self] in await self?.runUpgrade(upgrade) }
        }
        startLinkRenewal()
        syncLinkRenewal()
    }

    // MARK: Link renewal (Wave A connection health)

    /// After the first frame, so startup owns the disk, the daemon and the
    /// network. The renewer only mints (TorBox API, not media bytes); it never
    /// touches mpv, the proxy URL, hover previews or PiP.
    private func startLinkRenewal() {
        guard !renewalStarted, linkRenewer == nil, !stopped, !terminalFailure, !switching, !upgraded,
              let target = renewalTarget, hooks.events == nil || hooks.renewal != nil else { return }
        renewalStarted = true
        let link = startLink, playbackKey = identity.key, account = linkCacheAccount
        let resolveKey = target.resolveKey, torrentID = target.torrentID, fileID = target.fileID
        let dated = hooks.renewal == nil
        let fallback = dated ? createdAt : (hooks.renewal?.now() ?? createdAt)
        let environment = hooks.renewal ?? .live(account: target.account)
        Task { [weak self] in
            // Undated links count from when this session received them: the
            // mint was earlier still, and nvp's own age notice backs this up.
            let minted = dated
                ? await LinkRenewalEnvironment.mintedAt(of: link, playbackKey: playbackKey, cacheAccount: account,
                                                        resolveKey: resolveKey, torrentID: torrentID, fileID: fileID)
                : nil
            guard let self, !self.stopped, !self.terminalFailure, !self.switching, !self.upgraded,
                  self.linkRenewer == nil, self.startLink == link else { return }
            let renewer = PlaybackLinkRenewer(target: target, url: link, mintedAt: minted ?? fallback,
                                              handlesOutage: true, environment: environment)
            renewer.onRenewed = { [weak self] fresh in
                // The source link only: mpv keeps reading the local proxy.
                guard let self, !self.stopped, !self.switching, !self.upgraded else { return }
                self.startLink = fresh
            }
            self.linkRenewer = renewer
            self.syncLinkRenewal()
            renewer.start()
        }
    }

    /// After the switch to the pick has finished. One cache read, no mint.
    private func startUpgradeRenewal() {
        guard upgraded, !renewingUpgrade, linkRenewer == nil, !stopped, !terminalFailure, !switching,
              let upgrade, let resolveKey = upgrade.resolveKey, !usesDirectPlayer,
              hooks.events == nil || hooks.renewal != nil else { return }
        renewingUpgrade = true
        let playbackKey = identity.key, account = linkCacheAccount, owner = torboxIdentity, profile = profileID
        let dated = hooks.renewal == nil
        Task { [weak self] in
            let entry = await DebridLinkCache.shared.entry(for: resolveKey, playbackKey: playbackKey)
            guard let self, !self.stopped, !self.terminalFailure, self.upgraded,
                  Settings.shared.activeProfileID == profile else { return }
            let current = DownloadItem.identity(
                for: Settings.shared.debrid.torboxAPIKey.trimmingCharacters(in: .whitespacesAndNewlines))
            guard let target = Self.upgradeRenewalTarget(upgrade: upgrade, entry: entry, linkAccount: account,
                                                         torboxIdentity: owner, currentIdentity: current,
                                                         providerID: Settings.shared.debrid.providerID,
                                                         profile: profile, playbackKey: playbackKey),
                  let entry, let url = URL(string: upgrade.url) else { return }
            let minted = dated
                ? await LinkRenewalEnvironment.mintedAt(of: url, playbackKey: playbackKey, cacheAccount: account,
                                                        resolveKey: target.resolveKey, torrentID: target.torrentID,
                                                        fileID: target.fileID)
                : nil
            guard !self.stopped, !self.terminalFailure, !self.switching, self.upgraded, self.linkRenewer == nil,
                  Settings.shared.activeProfileID == profile else { return }
            let renewer = PlaybackLinkRenewer(target: target, url: url,
                                              mintedAt: min(minted ?? entry.mintedAt, entry.mintedAt),
                                              handlesOutage: true,
                                              environment: self.hooks.renewal ?? .live(account: target.account))
            // mpv keeps reading the local proxy; nothing reopens the pick's link.
            self.linkRenewer = renewer
            self.syncLinkRenewal()
            renewer.start()
        }
    }

    private func syncLinkRenewal() {
        let canMeasure = opened && firstFrame && !switching && !terminalFailure && !stopped
        var state = LinkRenewalActivity(ready: canMeasure && upgraded == renewingUpgrade,
                                        paused: paused, seeking: seeking, buffering: buffering)
        linkRenewer?.update(state)
        state.ready = canMeasure
        playbackSpeed?.update(state, renewer: linkRenewer)
    }

    private func stopLinkRenewal() {
        linkRenewer?.stop()
        linkRenewer = nil
    }

    /// Test seam: the renewer this session runs, if its link qualifies.
    var linkRenewerForTests: PlaybackLinkRenewer? { linkRenewer }

    // MARK: Quick start upgrade (docs/plan/quickstart-upgrade.md)

    private enum WarmOutcome { case ready(Double), moved, timedOut }

    /// Warm the pick 20 s ahead of the playhead; switch when the playhead
    /// reaches that point and the pick holds it. A seek re-arms (3 tries).
    private func runUpgrade(_ target: UpgradeTarget) async {
        // Let the start source settle first: its first minute owns the budget.
        guard await pause(seconds: 8) else { return }
        let daemon = NvpDaemonClient.shared
        for _ in 0..<3 {
            guard !stopped, !terminalFailure else { return }
            let at = position + 20
            if duration > 0, at > duration - 60 { return }
            guard await daemon.warmUpgrade(key: target.cacheKey, url: target.url,
                                           at: at, sizeBytes: target.sizeBytes) else { return }
            timeline?.record("upgrade warming")
            switch await waitReady(target, at: at) {
            case .timedOut:
                timeline?.record("upgrade not ready in 90 s; staying on start source")
                return
            case .moved:
                continue
            case .ready(let fileDuration):
                // Another cut (different intro/credits) would land at the
                // wrong moment; stay on the start source.
                if duration > 0, fileDuration > 0, abs(fileDuration - duration) > 2 {
                    timeline?.record("upgrade skipped: durations differ")
                    return
                }
            }
            if position < at - 0.4, position >= at - 25 {
                // The existing time-pos observation is the readiness signal.
                // A parked or paused playhead requires no polling at all.
                let updates = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
                upgradePositions = updates.continuation
                for await latest in updates.stream {
                    if latest >= at - 0.4 || latest < at - 25 { break }
                }
                upgradePositions = nil
                guard !Task.isCancelled, !stopped, !terminalFailure else { return }
            }
            guard position >= at - 0.4, position <= at + 1 else { continue }
            await switchToUpgrade(target)
            return
        }
    }

    private func waitReady(_ target: UpgradeTarget, at: Double) async -> WarmOutcome {
        let deadline = Date().addingTimeInterval(90)
        while Date() < deadline {
            let hidden = mpv?.sceneVisible == false
            let interval: Double = paused ? 4 : (hidden && at - position > 5 * max(playbackRate, 1) ? 2 : 1)
            guard await pause(seconds: min(interval, max(0, deadline.timeIntervalSinceNow))) else { return .timedOut }
            if position > at || position < at - 25 { return .moved }
            if let status = await NvpDaemonClient.shared.warmStatus(key: target.cacheKey, at: at),
               status.ready { return .ready(status.duration) }
        }
        return .timedOut
    }

    /// false once the session stops or the task is cancelled.
    private func pause(seconds: Double) async -> Bool {
        do { try await Task.sleep(for: .seconds(seconds)) } catch { return false }
        return !stopped && !terminalFailure
    }

    /// Keep the short handoff budget for an already-warmed upgrade. Losing
    /// the owner must also suppress any attempt to reopen the previous file.
    private func replacementProxy(key: String, url: String, at: Double, size: Int64?) async -> NvpProxyResult {
        guard !stopped, !terminalFailure, !Task.isCancelled, Settings.shared.activeProfileID == profileID else {
            return .cancelled
        }
        let daemon = NvpDaemonClient.shared
        guard await daemon.open(key: key, url: url, start: at, windowID: nil, sizeBytes: size,
                                durationSeconds: identity.durationSeconds, owner: sessionID) else {
            return await daemon.embeddedProxyStatus(key: key, owner: sessionID) ?? .unavailable
        }
        let result = await daemon.waitForProxy(key: key, owner: sessionID, timeout: .milliseconds(200))
        guard case .ready = result else { return result }
        return await daemon.confirmEmbeddedProxy(key: key, owner: sessionID)
    }

    private func switchToUpgrade(_ target: UpgradeTarget) async {
        guard !stopped, let player = mpv else { return }
        replacingSceneSource = true
        defer { replacingSceneSource = false }
        releaseScenePreviews()
        let at = position
        let result = await replacementProxy(key: target.cacheKey, url: target.url, at: at, size: target.sizeBytes)
        guard !stopped, !Task.isCancelled, mpv === player, player.rendererReady, result != .cancelled,
              Settings.shared.activeProfileID == profileID else { return }
        guard case .ready(let proxy) = result else {
            timeline?.record("upgrade open failed; staying on start source")
            _ = await replacementProxy(key: cacheKey, url: startLink.absoluteString, at: position, size: identity.sizeBytes)
            return
        }
        clearRecovery()
        reserveReport = PlaybackReserveReport()
        // Never renew the pre-upgrade link once the pick takes over.
        stopLinkRenewal()
        switching = true
        currentURL = proxy
        timeline?.record("switching to upgrade")
        configurePacketBudget(size: target.sizeBytes, proxy: proxy)
        player.loadFile(url: proxy.absoluteString, start: at,
                        proxyMemory: .init(sizeBytes: target.sizeBytes, durationSeconds: identity.durationSeconds))
    }

    private func finishSwitch() {
        switching = false
        upgraded = true
        timeline?.record("upgrade complete")
        mpv?.scriptMessage("fastio-status", "")
        let startKey = cacheKey
        Task { await NvpDaemonClient.shared.forget(key: startKey) }
        startUpgradeRenewal()
    }

    /// The pick failed to decode at the switch: return to the start source.
    private func revertSwitch() async {
        switching = false
        guard !stopped, let player = mpv else { return }
        replacingSceneSource = true
        defer { replacingSceneSource = false }
        releaseScenePreviews()
        timeline?.record("upgrade failed to decode; back to start source")
        let result = await replacementProxy(key: cacheKey, url: startLink.absoluteString, at: position, size: identity.sizeBytes)
        guard !stopped, !Task.isCancelled, mpv === player, player.rendererReady, result != .cancelled,
              Settings.shared.activeProfileID == profileID else { return }
        guard case .ready(let proxy) = result else {
            fail("The embedded player could not decode this stream.")
            return
        }
        currentURL = proxy
        configurePacketBudget(size: identity.sizeBytes, proxy: proxy)
        player.loadFile(url: proxy.absoluteString, start: position,
                        proxyMemory: .init(sizeBytes: identity.sizeBytes, durationSeconds: identity.durationSeconds))
    }

    private func pushMetadata() {
        let subtitle = [identity.season.map { "Season \($0)" }, identity.episode.map { "Episode \($0)" }]
            .compactMap { $0 }.joined(separator: " · ")
        mpv?.scriptMessage("fastio-meta", identity.title + "\n" + subtitle)
        guard duration > 0 else { return }
        publishNextCard()
    }

    private func publishNextCard() {
        var metadata = identity.nextEpisode?.oscPayload(duration: duration,
            preferences: Settings.shared.playback.upNext, session: sessionID) ?? ""
        // The card asks before its countdown; the OSC sends `ask|session`.
        if !metadata.isEmpty, holdsAutomaticAdvance { metadata += "\nask" }
        mpv?.scriptMessage("fastio-next", nextCard.payload(metadata))
    }

    private func startHeartbeat() {
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !stopped else { return }
                if !paused, packetBudget?.expired(now: ProcessInfo.processInfo.systemUptime) == true {
                    restorePacketBudget()
                }
                forwardState()
                if sceneRequest != nil { updateSceneAdmission() }
                preparePreviewIfReady()
                prepareFirstHover()
                forYou?.sample(position: position, duration: duration, paused: paused, buffering: buffering,
                               ready: firstFrame && !switching && !terminalFailure)
                syncLinkRenewal()
                if linkRenewer == nil {
                    playbackSpeed?.sampleIfNeeded(cacheKey: upgraded ? (upgrade?.cacheKey ?? cacheKey) : cacheKey,
                                                  host: upgraded ? nil : startLink.host)
                }
                onTelemetry(PlaybackTelemetry(sessionID: sessionID, itemID: identity.itemID,
                    mediaType: identity.mediaType.rawValue, title: identity.title,
                    poster: identity.poster, season: identity.season, episode: identity.episode,
                    position: position, duration: duration, paused: paused, buffering: buffering,
                    readySource: firstFrame && !switching && !terminalFailure ? (upgraded ? upgrade?.sourceAttempt : identity.sourceAttempt) : nil))
                let now = ProcessInfo.processInfo.systemUptime
                recovery.observePlayback(clean: opened && firstFrame && !paused && !seeking && !buffering
                    && !switching && !terminalFailure, at: now)
                if eligibleForRecovery {
                    if now - lastRecoveryPoll >= recovery.sampleInterval {
                        lastRecoveryPoll = now
                        let generation = recoveryGeneration
                        let health = usesDirectPlayer ? nil : await NvpDaemonClient.shared.playbackStats().health
                        let receiving = await mpv?.isReceivingData() ?? false
                        if generation == recoveryGeneration, !Task.isCancelled {
                            sampleRecovery(now: ProcessInfo.processInfo.systemUptime, health: health, playerIsReceiving: receiving)
                        }
                    }
                } else if publishedRecovery != .clear {
                    clearRecovery()
                }
                if let torrentToken {
                    if !Settings.shared.playback.torrent.enabled || Settings.shared.activeProfileID != profileID {
                        finishCleanlyFromPlayer()
                        return
                    }
                    let hidden = Settings.shared.playback.torrent.hideStatistics
                    let stats = hidden ? nil : await TorrentEngine.shared.status(token: torrentToken)
                    mpv?.scriptMessage("fastio-peer-stats", stats ?? "")
                }
                if !switching, !buffering { scrobble.progress(duration: duration) }
                // Keep paused reserve reports inside nvp's five-second
                // validity window. Active recovery and hovers keep 1 Hz.
                let idle = paused && !buffering && !seeking && sceneRequest == nil
                    && previewBuildPaused && firstFrame && !switching
                do { try await Task.sleep(for: .seconds(idle ? 2 : 1)) } catch { return }
            }
        }
    }

    private var eligibleForRecovery: Bool {
        opened && firstFrame && buffering && !paused && !stopped && !terminalFailure
            && !switching && seekRetry == nil && !startURL.isFileURL && Settings.shared.activeProfileID == profileID
            && (duration <= 0 || position < duration - 5)
    }

    func sampleRecovery(now: TimeInterval, health: NvpOriginHealth?, playerIsReceiving: Bool = false) {
        guard eligibleForRecovery else { clearRecovery(); return }
        let activeKey = upgraded ? upgrade?.cacheKey : cacheKey
        let matching = !usesDirectPlayer && health?.key == activeKey ? health : nil
        if recovery.sample(now: now, position: position, seeking: seeking, health: matching, playerIsReceiving: playerIsReceiving) {
            retryAtPlayhead()
        }
        presentRecovery()
    }

    private func retryAtPlayhead() {
        seekExactly(to: position)
        timeline?.record("buffer recovery at current playhead")
    }

    private func seekExactly(to seconds: Double) {
        // Keep the loaded media, selected tracks, subtitle delay and decoder.
        // Replacing the file here would acquire another URL and discard them.
        let command = ["seek", String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), seconds), "absolute+exact"]
        if let perform = hooks.embeddedCommand { perform(command) }
        else { mpv?.command(command) }
    }

    private func clearRecovery() {
        recoveryGeneration &+= 1
        recovery.reset()
        lastRecoveryPoll = -.infinity
        presentRecovery()
    }

    private func presentRecovery() {
        let next = recovery.status
        guard publishedRecovery != next else { return }
        let wasClear = publishedRecovery == .clear
        publishedRecovery = next
        mpv?.scriptMessage("fastio-status", next.payload)
        if wasClear { onState(.buffering) }
        else if next == .clear, !stopped, !terminalFailure, Settings.shared.activeProfileID == profileID { onState(.playing) }
    }

    var automationTracks: TrackAutoSelector? { trackSelector }
    func advanceFromAgent() -> Bool { perform(.next) }

    var playbackControlSample: PlaybackControlSample? {
        guard !stopped, !terminalFailure, Settings.shared.activeProfileID == profileID else { return nil }
        let key = [identity.mediaType.rawValue.lowercased(), identity.itemID,
                   identity.season.map(String.init) ?? "", identity.episode.map(String.init) ?? ""].joined(separator: "|")
        return PlaybackControlSample(sessionID: sessionID, mediaKey: key, position: position,
            duration: duration, paused: paused, buffering: buffering, rate: playbackRate,
            ready: opened && firstFrame && !switching)
    }

    @discardableResult
    func applyPlaybackControl(_ command: PlaybackControlCommand, sessionID target: UUID) -> Bool {
        guard target == sessionID, command.isValid, playbackControlSample?.ready == true,
              let player = mpv else { return false }
        if command.position != nil { supersedeSeek() }
        for values in command.mpvCommands { player.command(values) }
        return true
    }

    func flushProgress() {
        guard !stopped else { return }
        persist()
    }

    private var reachedEnd: Bool { duration > 0 && !truncatedEnd && position >= duration - 5 }

    private func persist() {
        scrobble.flush(duration: duration, isEnded: reachedEnd)
    }

    private func finishTracking() {
        scrobble.stop(duration: duration, isEnded: reachedEnd)
    }

    private func reportAddonPlaying(_ playing: Bool?) {
        guard !startURL.isFileURL, hooks.events == nil else { return }
        addonActivity.emit(playing, identity: identity, profile: profileID, position: position, duration: duration)
    }

    func stopForReplacement() {
        forYou?.end(.interrupted, position: position, duration: duration)
        stop()
    }

    private func stopPlaybackObservations() {
        walkAway?.stop()
        walkAway = nil
        playbackSpeed?.finish()
        playbackSpeed = nil
    }

    func stop() {
        shortcutChanges?.cancel(); shortcutChanges = nil
        profileChanges?.cancel(); profileChanges = nil
        guard !stopped else { return }
        stopPlaybackObservations()
        forYou?.end(.quit, position: position, duration: duration)
        outputDelay = nil
        nextCard.clear()
        stillDeadline?.cancel(); stillDeadline = nil
        stopped = true
        cancelSeekRetry()
        scenePressure?.cancel()
        scenePressure = nil
        releaseScenePreviews()
        if !requestHeaders.isEmpty { SubtitleSyncController.shared.detach(owner: sessionID) }
        reportAddonPlaying(nil)
        finishTracking()
        resumeMatch?.checkpoint(position: position, duration: duration,
            ready: firstFrame && durationKnown && !switching && !buffering && !seeking && !terminalFailure,
            stopping: true, excluding: localSkip?.segments ?? [])
        startupTask?.cancel()
        startupDeadline?.cancel()
        upgradePositions?.finish()
        upgradePositions = nil
        upgradeTask?.cancel()
        heartbeat?.cancel()
        skipTask?.cancel()
        localSkip?.stop(); localSkip = nil
        trackSelector?.detach(); trackSelector = nil
        stopLinkRenewal()
        artworkTask?.cancel()
        NowPlayingBridge.shared.detach(owner: sessionID)
        if mpv != nil {
            EmbeddedPlayerWindowController.shared.onClose = nil
            EmbeddedPlayerWindowController.shared.close()
        }
        mpv?.stop()
        mpv = nil
        if !usesDirectPlayer, hooks.events == nil {
            Task { [sessionID] in await NvpDaemonClient.shared.releaseEmbedded(owner: sessionID) }
        }
    }

    /// Owns its own IPC connection to this session's mpv; mpv already has
    /// alang/slang from `properties`, so it only writes when its pick differs.
    private func attachTrackSelector() {
        guard trackSelector == nil, !stopped, Settings.shared.activeProfileID == profileID else { return }
        let selector = TrackAutoSelector()
        selector.onUserChange = { [weak self] kind in
            guard let self, !self.stopped, Settings.shared.activeProfileID == self.profileID else { return }
            self.forYou?.userSwitchedTrack(audio: kind == .audio)
        }
        selector.attach(plan: TrackAutoSelector.plan(identity: identity, profileID: profileID, settings: Settings.shared.playback),
                        socketPath: NvpDaemonClient.embeddedMpvSocketPath)
        trackSelector = selector
    }

    private func finishCleanlyFromPlayer() {
        guard !stopped, !terminalFailure else { return }
        stop()
        onState(.idle)
    }

    private func fail(_ message: String) {
        guard !stopped, !terminalFailure else { return }
        forYou?.end(truncatedEnd ? .badCopy : .networkError, position: position, duration: duration)
        terminalFailure = true
        mpv?.scriptMessage("fastio-status", "failed\n" + message)
        stop()
        onState(.failed(message))
    }
}

@MainActor
protocol PlaybackSessionControlling: PlaybackControlling {
    var profileID: UUID? { get }
    var automationTracks: TrackAutoSelector? { get }
    func advanceFromAgent() -> Bool
    func stopForReplacement()
    func stop()
    func flushProgress()
}

extension PlaybackSessionControlling {
    var profileID: UUID? { nil }
    var automationTracks: TrackAutoSelector? { nil }
    func advanceFromAgent() -> Bool { false }
    func stopForReplacement() { stop() }
}

// MARK: Media keys, AirPods, Control Center (Now Playing)

extension EmbeddedPlaybackSession: NowPlayingClient {
    /// Events after which the Now Playing tile may be stale. Plain `time-pos`
    /// ticks are not here: MediaPlayer extrapolates elapsed time from the rate.
    static let nowPlayingEvents: Set<String> = ["pause", "speed", "seeking", "duration", "playback-restart",
                                                "user-data/fastio-next"]

    private var canPlayNext: Bool {
        firstFrame && identity.nextEpisode != nil && !nextAction.dismissed
            && Settings.shared.activeProfileID == profileID
    }

    var nowPlayingSnapshot: NowPlayingSnapshot {
        NowPlayingSnapshot(title: identity.title,
                           subtitle: NowPlayingSnapshot.subtitle(season: identity.season, episode: identity.episode),
                           duration: duration, elapsed: position, paused: paused,
                           rate: playbackRate, hasNext: canPlayNext)
    }

    func publishNowPlaying() {
        guard opened, !stopped else { return }
        let snapshot = nowPlayingSnapshot
        NowPlayingBridge.shared.update(snapshot, owner: sessionID)
        EmbeddedPlayerWindowController.shared.playbackChanged(snapshot)
    }

    func perform(_ action: RemoteAction) -> Bool {
        guard !stopped, !terminalFailure, let player = mpv, Settings.shared.activeProfileID == profileID else { return false }
        if action == .next {
            guard canPlayNext, nextAction.clicked("play|" + sessionID.uuidString, session: sessionID) else { return false }
            closeStillWatching()
            flushProgress()
            onNext()
            return true
        }
        guard firstFrame, let command = action.mpvCommand else { return false }
        if command.first == "seek" { supersedeSeek() }
        player.command(command)
        return true
    }

    /// One poster fetch per session through the shared image cache; no retry.
    private func loadNowPlayingArtwork() {
        guard let poster = identity.poster, let url = URL(string: poster), url.scheme?.hasPrefix("http") == true else { return }
        let owner = sessionID
        artworkTask = Task { [weak self] in
            let box = await ImagePipeline.shared.imageBox(for: url, targetSize: CGSize(width: 400, height: 600), scale: 1)
            guard let self, !Task.isCancelled, !self.stopped, let image = box?.image else { return }
            NowPlayingBridge.shared.setArtwork(image, owner: owner)
        }
    }
}

// MARK: Are you still watching?

extension EmbeddedPlaybackSession {
    /// The next automatic advance must ask first (Nuvio `shouldEnterStillWatchingPrompt`),
    /// or the question is already on screen.
    private var holdsAutomaticAdvance: Bool {
        stillPrompt.isOpen || (!stillPrompt.resolved && StillWatching.shouldPrompt(Settings.shared.playback,
            hasNext: identity.nextEpisode != nil, consecutiveAutoPlays: autoplayStreak))
    }

    private func handleNextRequest(_ payload: String?) {
        guard firstFrame, identity.nextEpisode != nil, !stopped, !terminalFailure,
              Settings.shared.activeProfileID == profileID else { return }
        switch nextAction.request(payload, session: sessionID, holdAutomatic: holdsAutomaticAdvance) {
        case .play?:
            closeStillWatching()
            onNext()
        case .automatic?:
            (onAutoNext ?? onNext)()
        case .ask?:
            openStillWatching()
        case .exit?, .dismiss?:
            // The prompt's Exit, or a dismissal while it is up (Nuvio `onDismiss`).
            if stillPrompt.isOpen { exitStillWatching() }
        case nil:
            break
        }
    }

    private func openStillWatching() {
        let now = ProcessInfo.processInfo.systemUptime
        guard holdsAutomaticAdvance, !stillPrompt.isOpen else {
            // Settings changed since the card was published: count down as usual.
            if !stillPrompt.isOpen { mpv?.scriptMessage("fastio-still", "clear|" + sessionID.uuidString) }
            return
        }
        guard stillPrompt.open(now: now, paused: paused, seconds: stillWatchingSeconds) else { return }
        mpv?.setProperty("pause", "yes")
        mpv?.scriptMessage("fastio-still", "open|\(stillWatchingSeconds)|" + sessionID.uuidString)
        scheduleStillDeadline(after: Double(max(1, stillWatchingSeconds)))
    }

    /// One wakeup for the whole minute; the OSC draws the seconds itself.
    private func scheduleStillDeadline(after seconds: Double) {
        stillDeadline?.cancel()
        stillDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.expireStillWatching()
        }
    }

    private func expireStillWatching() {
        stillDeadline = nil
        guard !stopped, let deadline = stillPrompt.deadline else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // Uptime stops while the Mac sleeps but the task's clock does not:
        // an early wake waits out the rest instead of leaving no timer.
        guard stillPrompt.expired(now: now) else {
            scheduleStillDeadline(after: max(0.05, deadline - now))
            return
        }
        exitStillWatching()
    }

    /// Resume while asked: keep watching this episode, no autoplay at its end.
    private func keepWatching() {
        stillDeadline?.cancel(); stillDeadline = nil
        nextAction.dismiss()
        mpv?.scriptMessage("fastio-still", "done|" + sessionID.uuidString)
        if Settings.shared.activeProfileID == profileID { onStillWatching?(.kept) }
    }

    private func exitStillWatching() {
        guard !stopped else { return }
        stillPrompt.close()
        stillDeadline?.cancel(); stillDeadline = nil
        nextAction.dismiss()
        mpv?.scriptMessage("fastio-still", "done|" + sessionID.uuidString)
        flushProgress()
        if let onStillWatching { onStillWatching(.exited) } else { finishCleanlyFromPlayer() }
    }

    /// Continue (or any explicit Next) answers the prompt without exiting.
    private func closeStillWatching() {
        guard stillPrompt.isOpen else { return }
        stillPrompt.close()
        stillDeadline?.cancel(); stillDeadline = nil
    }
}
