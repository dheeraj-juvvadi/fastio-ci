import Combine
import Network
import AppKit
import Foundation

/// Playback backed by the app's own libmpv. nvp still prepares and serves the
/// local proxy; this class only drives the in-process player and the window.
@MainActor
final class EmbeddedPlaybackSession: PlaybackSessionControlling {
    let identity: PlaybackIdentity
    private let source: PlayerBridge.PlaybackSource?
    private var outputDelay: AnyCancellable?
    private var shortcutChanges: AnyCancellable?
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
    private var playbackRate = 1.0
    private var paused = false
    private var buffering = false
    private var seeking = false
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
    private var scenePreview = ScenePreview()
    private var previewClock = PreviewPlaybackClock()
    private var sceneTasks: [Int: Task<Void, Never>] = [:]
    private var sceneWindow = PreviewReadWindow()
    private var sceneRetarget: Task<Void, Never>?
    private var sceneRequest: ScenePreviewRequest?
    private var sceneNetwork = false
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
    private var sceneAwaitingReserve = false
    private var sceneProbe: Task<Void, Never>?
    private var helperReserve: (seconds: Double, at: Double)?
    private var lastSceneProbe = -Double.infinity
    private var lastSceneReport = -Double.infinity
    private let sessionID = UUID()
    private lazy var forYou = ForYouPlayback(identity: identity, session: sessionID, profileID: profileID)
    private let profileID: UUID?
    private var addonActivity = AddonPlayerActivity()
    private let torrentToken: UUID?
    private let usesDirectPlayer: Bool
    /// Quick start: the picked source this session switches to once warm.
    private let upgrade: UpgradeTarget?
    private let startURL: URL
    private var upgradeTask: Task<Void, Never>?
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
        if !usesDirectPlayer && !startLink.isFileURL { playbackSpeed = PlaybackSpeedSession(profileID: profileID) }
        startupTask = Task { [weak self] in
            guard let self, !self.stopped, !Task.isCancelled else { return }
            let player = EmbeddedMPV()
            // Keep cancellation armed through the hop back to AppKit. A new
            // episode can be requested while this task awaits initialization.
            await withTaskCancellationHandler {
                await self.preparePlayer(player)
            } onCancel: {
                player.stop()
            }
            guard !self.stopped, !Task.isCancelled, self.mpv === player else { return }
            await self.load()
        }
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
            Task { @MainActor in self?.handle(event.name, event.value) }
        }
        player.onShutdown = { [weak self] in
            Task { @MainActor in self?.finishCleanlyFromPlayer() }
        }
        let captions = PlayerCaptionChoices(identity: identity, settings: Settings.shared)
        EmbeddedPlayerWindowController.shared.present(mpv: player, title: identity.title, captions: captions,
                                                       sessionID: sessionID, profileID: profileID)
        EmbeddedPlayerWindowController.shared.onClose = { [weak self] in
            Task { @MainActor in self?.finishCleanlyFromPlayer() }
        }
        player.startEvents()
        timeline?.record("player window presented")
        NowPlayingBridge.shared.attach(owner: sessionID, client: self)
        loadNowPlayingArtwork()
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

    private func load() async {
        guard !stopped, let player = mpv else { return }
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
        // On a Mac where CGL is supplied by Core Animation on first draw,
        // yield to the window instead of submitting a file to a missing VO.
        if !player.rendererReady {
            let deadline = ContinuousClock.now + .seconds(3)
            while !player.rendererReady && ContinuousClock.now < deadline {
                guard await pause(seconds: 0.016) else { return }
            }
            guard player.rendererReady else {
                fail("The video display could not start. Reopen the player and try again.")
                return
            }
        }
        timeline?.record("renderer ready")
        timeline?.record(usesDirectPlayer ? "embedded direct" : "nvp open")
        if usesDirectPlayer {
            await alignInitialPosition()
            guard !stopped, !terminalFailure, !Task.isCancelled else { return }
            opened = true
            timeline?.record("loadfile submitted direct")
            player.loadFile(url: currentURL.absoluteString, start: position)
            return
        }
        let daemon = NvpDaemonClient.shared
        guard await daemon.setEmbedded(true) else {
            guard !stopped, !Task.isCancelled else { return }
            fail("The cache could not enable embedded playback.")
            return
        }
        guard !stopped, !Task.isCancelled else { return }
        timeline?.record("daemon embedded acknowledged")
        let open = await daemon.open(
            key: cacheKey, url: currentURL.absoluteString, start: position, windowID: nil,
            sizeBytes: identity.sizeBytes, durationSeconds: identity.durationSeconds)
        guard !stopped, !Task.isCancelled else { return }
        guard open else { fail("The player could not open this source."); return }
        timeline?.record("daemon open acknowledged")
        var proxy: URL?
        for _ in 0..<75 {
            if let value = await daemon.proxyURL() { proxy = value; break }
            if await daemon.knownSourceIssue(for: cacheKey) == .placeholder {
                guard !stopped, !Task.isCancelled else { return }
                failSource(.placeholder, key: cacheKey)
                return
            }
            if stopped || Task.isCancelled { return }
            do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
        }
        guard !stopped, !Task.isCancelled else { return }
        guard let proxy else { fail("The cache did not finish preparing this source."); return }
        await alignInitialPosition()
        guard !stopped, !terminalFailure, !Task.isCancelled else { return }
        opened = true
        currentURL = proxy
        timeline?.record("proxy URL ready (not media bytes)")
        timeline?.record("loadfile submitted proxy")
        player.loadFile(url: proxy.absoluteString, start: position,
                        proxyMemory: .init(sizeBytes: identity.sizeBytes, durationSeconds: identity.durationSeconds))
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

    /// The player's subtitle menu reports "scale|box|delay"; the size is kept
    /// for next time. Box and sync stay with this session (sync differs per file).
    private func saveSubtitleSize(_ payload: String) {
        guard let scale = payload.split(separator: "|").first.flatMap({ Double($0) }),
              scale.isFinite, scale > 0 else { return }
        let size = Int((scale * 100).rounded())
        if Settings.shared.playback.subtitleStyle.fontSize != size {
            Settings.shared.playback.subtitleStyle.fontSize = size
        }
    }

    func handle(_ name: String, _ value: Any?) {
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
            saveSubtitleSize(text)
            return
        }
        guard !terminalFailure else { return }
        defer { if Self.nowPlayingEvents.contains(name) || (name == "time-pos" && (paused || seeking)) { publishNowPlaying() } }
        switch name {
        case "time-pos":
            guard opened, let number = value as? Double, number.isFinite, number >= 0 else { return }
            position = number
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
            reserveReport.observe(value as? Double)
            updateSceneAdmission()
        case "duration":
            guard opened, let number = value as? Double, number.isFinite, number > 0 else { return }
            duration = number
            durationKnown = true
            pushMetadata()
        case "file-loaded":
            if opened { timeline?.record("mpv file loaded (demux ready)") }
        case "playback-restart":
            guard opened else { return }
            if let landed = value as? Double, landed.isFinite, landed >= 0 { position = landed }
            markFirstFrame()
        case "eof-reached":
            // keep-open=yes pauses on the final frame without end-file.
            // This includes an HTTP/range failure that mpv reports as EOF.
            if opened, value as? Bool == true { handleEOF() }
        case "speed":
            if let rate = value as? Double, rate.isFinite, rate > 0 {
                playbackRate = rate
                updateSceneAdmission()
            }
        case "pause":
            guard let next = value as? Bool, next != paused else { return }
            paused = next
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
        case "paused-for-cache":
            buffering = value as? Bool ?? false
            if buffering { previewClock = PreviewPlaybackClock() }
            forYou?.bufferingChanged(buffering && !paused)
            updateSceneAdmission()
            forwardState(force: true)
            if !buffering { clearRecovery() }
            if buffering, !firstFrame { onState(.buffering) }
            syncLinkRenewal()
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
            if firstFrame, identity.nextEpisode != nil, Settings.shared.activeProfileID == profileID,
               nextAction.clicked(value as? String, session: sessionID) { onNext() }
        case "end-file":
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

    private func explainReadFailure() {
        let fallback = "Fastio couldn’t open this video. The file may be unavailable or in an unsupported format."
        guard !usesDirectPlayer else { fail(fallback); return }
        guard !explainingFailure else { return }
        explainingFailure = true
        let key = upgraded ? upgrade?.cacheKey ?? cacheKey : cacheKey
        Task { [weak self] in
            let daemon = NvpDaemonClient.shared
            var issue = await daemon.knownSourceIssue(for: key)
            if issue != .placeholder {
                let health = await daemon.playbackStats().health
                if health?.key == key, let observed = health?.sourceIssue { issue = observed }
                if let latest = await daemon.knownSourceIssue(for: key) { issue = latest }
            }
            guard let self, !self.stopped, !self.terminalFailure else { return }
            if let issue { self.failSource(issue, key: key) }
            else { self.fail(fallback) }
        }
    }

    private func handleEOF() {
        guard opened else { return }
        // A replacement's old file can report EOF while the new file loads.
        // Its end-file error is handled by the upgrade fallback separately.
        guard !switching else { return }
        // A remembered resume position is not evidence of successful playback.
        // Unknown-length media can end normally once it has actually played.
        if firstFrame, duration <= 0 || position >= duration - 5 {
            forYou?.end(.completed, position: position, duration: duration)
            if identity.nextEpisode != nil, Settings.shared.activeProfileID == profileID,
               nextAction.atEnd(enabled: Settings.shared.playback.autoplayNextEpisode, ready: firstFrame,
                                position: position, duration: duration) { onNextAtEnd() }
            if !stopped, !terminalFailure { onNaturalEnd?() }
            finishCleanlyFromPlayer()
        } else {
            truncatedEnd = true
            fail(firstFrame ? "The stream ended early. Try another source."
                 : "This source returned no playable video. Try another source or play from the beginning.")
        }
    }

    private func forwardState(force: Bool = false) {
        guard !usesDirectPlayer, opened, !stopped, !terminalFailure, !switching, Settings.shared.activeProfileID == profileID,
              let line = reserveReport.line(position: position, duration: duration, paused: paused, buffering: buffering,
                                            frame: firstFrame, force: force) else { return }
        if let report = hooks.reserveReport { report(line); return }
        guard hooks.events == nil else { return }
        let key = upgraded ? (upgrade?.cacheKey ?? cacheKey) : cacheKey
        let message = advancingHover ? line + " preview_progress=1" : line
        Task { await NvpDaemonClient.shared.forwardMPVState(message, key: key) }
    }

    private var advancingHover: Bool {
        sceneRequest != nil && firstFrame && !paused && !buffering && !seeking
            && !switching && !stopped && !terminalFailure && previewClock.advancing()
    }

    private var sceneNetworkReady: Bool {
        let helper = helperReserve.flatMap { ProcessInfo.processInfo.systemUptime - $0.at <= 2 ? $0.seconds : nil }
        return !usesDirectPlayer && ScenePreview.mayFetch(paused: paused, buffering: buffering,
            seeking: seeking, ahead: reserveReport.seconds, rate: playbackRate, growing: reserveReport.growing(),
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
        guard sceneProbe == nil, sceneRequest != nil, !sceneNetworkReady, now - lastSceneProbe >= 0.5,
              firstFrame, !usesDirectPlayer, !switching, !stopped, !terminalFailure, !seeking,
              !buffering, !paused, playbackRate <= 1, (reserveReport.seconds ?? 0) >= 0.75,
              let port = currentURL.port, Settings.shared.activeProfileID == profileID else { return }
        lastSceneProbe = now
        let key = upgraded ? upgrade?.cacheKey ?? cacheKey : cacheKey
        sceneProbe = Task { [weak self] in
            let seconds = await NvpDaemonClient.shared.previewReserve(key: key, port: port)
            guard let self, !Task.isCancelled else { return }
            sceneProbe = nil
            guard let seconds, currentURL.port == port, sceneRequest != nil, !stopped,
                  Settings.shared.activeProfileID == profileID else { return }
            helperReserve = (seconds, now)
            updateSceneAdmission()
        }
    }

    private func updateSceneAdmission() {
        if !paused && (reserveReport.seconds ?? 0) < 8 * max(1, playbackRate), timelineBuilder != nil {
            timelineBuilder?.cancel()
            timelineBuilder = nil
        }
        if seeking || buffering {
            cancelScenePreparation()
            clearSceneProbe()
        }
        // A stationary pointer produces no more hover events. Retry a cache
        // miss once a previously unavailable network slot becomes eligible.
        if (sceneNetwork && !sceneNetworkReady) || (sceneAwaitingReserve && sceneNetworkReady) {
            requestScenePreview(sceneRequest)
        } else if sceneAwaitingReserve {
            checkSceneReserve()
        }
    }

    // Reuse the heartbeat. No new timer, speculative movie reads, or
    // decoding while the player is seeking, starved or off the current file.
    private func prepareFirstHover() {
        guard firstFrame, opened, durationKnown, duration > 1, !stopped, !switching, !terminalFailure,
              !usesDirectPlayer, !seeking, !buffering, upgrade == nil, identity.scenePreview == nil,
              let profileID, Settings.shared.activeProfileID == profileID else { return }
        let worker = scenePreview, proxy = currentURL
        if !archiveConfigured {
            archiveConfigured = true
            let item = identity.itemID, key = identity.cacheKey, size = identity.sizeBytes, runtime = duration
            Task { [weak self] in
                let status = await worker.configure(proxy: proxy, profile: profileID, item: item,
                                                    duration: runtime, size: size, key: key)
                guard let self, self.scenePreview === worker, !self.stopped else { return }
                self.mpv?.setProperty("user-data/fastio-preview-archive", status)
            }
        }
        guard sceneRequest == nil, let start = firstSceneTime,
              ProcessInfo.processInfo.systemUptime - start >= 5,
              paused || (reserveReport.seconds ?? 0) >= 8 * max(1, playbackRate) else { return }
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
              !ProcessInfo.processInfo.isLowPowerModeEnabled,
              ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue,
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
            guard let self, !Task.isCancelled, self.scenePreview === worker else { return }
            self.timelineBuilder = nil
            guard !self.stopped, let coverage, self.lastCoverage != coverage else { return }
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
        guard !previewConfigured, previewSetup == nil, !requestedListing, !checkedListing || sceneRequest != nil || afterStartup,
              firstFrame, durationKnown, duration > 1, !stopped, !terminalFailure, !switching,
              upgrade == nil, sceneNetworkReady,
              sceneRequest != nil || paused || (reserveReport.seconds ?? 0) >= 8 * max(1, playbackRate),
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
        previewSetup = Task(priority: .utility) { [weak self] in
            let candidate = await PreviewRendition.candidate(client: client, id: source.id, filename: filename,
                                                            playingBytes: bytes, allowRefresh: demand)
            guard let self, !Task.isCancelled else { return }
            defer { previewSetup = nil }
            guard let candidate, let url = candidate.url, let size = candidate.exactSizeBytes,
                  !stopped, !terminalFailure, !switching, sceneNetworkReady, currentURL.port == port,
                  Settings.shared.activeProfileID == profileID, PlaybackSourceAttempt.Scope.current == scope,
                  Settings.shared.addons.contains(where: { $0.enabled && $0.manifestURL == base }),
                  !RejectedPlaybackSources.shared.excludes(candidate, scope: scope) else { return }
            previewConfigured = await NvpDaemonClient.shared.preparePreview(key: cacheKey, port: port,
                token: sessionID, url: url, bytes: size, duration: duration)
        }
    }

    private func cancelSceneReads() {
        sceneRetarget?.cancel()
        sceneRetarget = nil
        sceneTasks.values.forEach { $0.cancel() }
        sceneTasks.removeAll(keepingCapacity: true)
        sceneWindow = PreviewReadWindow()
        sceneNetwork = false
    }

    private func requestScenePreview(_ request: ScenePreviewRequest?) {
        cancelScenePreparation()
        sceneRetarget?.cancel()
        sceneRetarget = nil
        let readmission = request == sceneRequest
        sceneRequest = request
        sceneAwaitingReserve = false
        guard let request, opened, firstFrame, !switching, !stopped, mpv != nil else {
            cancelSceneReads()
            clearSceneProbe()
            return
        }
        let sheet = upgraded ? upgrade?.scenePreview : identity.scenePreview
        // Direct files, sheets, and cache-only work do not need parallel
        // network reads. An admission change revokes every earlier transfer.
        if readmission || !sceneNetwork || !sceneNetworkReady || sheet != nil {
            cancelSceneReads()
        } else {
            let delay = min(0.10, sceneWindow.delay(at: ProcessInfo.processInfo.systemUptime))
            if delay > 0 {
                let saturated = sceneWindow.active.count == PreviewReadWindow.capacity
                let deadline = ContinuousClock.now + .seconds(delay)
                sceneRetarget = Task { [weak self] in
                    // While three remote reads run, the fourth destination
                    // can use saved or resident bytes. Coalesce rapid events
                    // before asking the helper, without extending the deadline.
                    if saturated {
                        do { try await Task.sleep(for: .milliseconds(24)) } catch { return }
                        guard let self, !Task.isCancelled, self.sceneRequest == request else { return }
                        if await self.resolveLocalScene(request) { return }
                    }
                    do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                    guard let self, !Task.isCancelled, self.sceneRequest == request else { return }
                    self.startSceneRead(request)
                }
                return
            }
        }
        startSceneRead(request)
    }

    private func resolveLocalScene(_ request: ScenePreviewRequest) async -> Bool {
        guard !usesDirectPlayer, !currentURL.isFileURL, !stopped, !switching,
              !seeking, !buffering, Settings.shared.activeProfileID == profileID else { return false }
        let worker = scenePreview
        let started = ProcessInfo.processInfo.systemUptime
        guard let frame = await worker.frame(request, input: .proxy(currentURL), sheet: nil, network: false),
              let cue = frame.cue, cue.contains(request.time),
              !Task.isCancelled, !stopped, !switching, !seeking, !buffering,
              scenePreview === worker, sceneRequest == request,
              Settings.shared.activeProfileID == profileID else { return false }
        sceneRetarget = nil
        cancelSceneReads()
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
        mpv?.setProperty("user-data/fastio-preview-timing",
            "\(request.id)|local|\(elapsed)|\(frame.requestMS)|\(frame.decodeMS)|\(frame.bytesIn)")
        mpv?.scriptMessage("fastio-scene-preview",
            "\(request.id)\n\(frame.url.path)\n\(cue.lowerBound)\n\(cue.upperBound)")
        return true
    }

    private func startSceneRead(_ request: ScenePreviewRequest) {
        sceneRetarget = nil
        guard !stopped, !switching, !terminalFailure, sceneRequest == request,
              Settings.shared.activeProfileID == profileID else { return }
        if !sceneNetworkReady { cancelSceneReads() }
        let input: ScenePreview.Input = currentURL.isFileURL ? .file(currentURL) :
            (usesDirectPlayer ? .none : .proxy(currentURL))
        let sheet = upgraded ? upgrade?.scenePreview : identity.scenePreview
        if sheet == nil { checkSceneReserve() }
        let now = ProcessInfo.processInfo.systemUptime
        if sceneNetworkReady, !paused, (reserveReport.seconds ?? 0) < 8 * max(1, playbackRate),
           now - lastSceneReport >= 0.5 {
            lastSceneReport = now
            forwardState(force: true)
        }
        preparePreviewIfReady()
        let token = previewConfigured && Settings.shared.activeProfileID == profileID ? sessionID : nil
        let worker = scenePreview
        let network = sceneNetworkReady
        sceneNetwork = network
        if let retired = sceneWindow.start(request.id, at: now) {
            sceneTasks.removeValue(forKey: retired)?.cancel()
        }
        let requestedAt = ProcessInfo.processInfo.systemUptime
        sceneTasks[request.id] = Task(priority: .utility) { [weak self] in
            let image = await worker.frame(request, input: input, sheet: sheet, network: network, token: token) { [weak self] in
                guard let self, self.scenePreview === worker else { return false }
                return await self.renewPreviewLink()
            }
            guard let self, !Task.isCancelled, self.scenePreview === worker,
                  let latest = self.sceneRequest, !self.stopped else { return }
            self.sceneTasks.removeValue(forKey: request.id)
            self.sceneWindow.finish(request.id)
            self.sceneNetwork = !self.sceneTasks.isEmpty && network
            if latest != request && !Self.covers(request, current: latest, cue: image?.cue) {
                // The original sequence lets the overlay advance during a
                // sweep without letting out-of-order replies move it back.
                // Only an exact match can resolve the pending request.
                if let image, let span = image.cue, latest.width == request.width,
                   latest.height == request.height, self.profileID == Settings.shared.activeProfileID {
                    self.mpv?.scriptMessage("fastio-scene-stored",
                        "\(latest.id)\n\(image.url.path)\n\(span.lowerBound)\n\(span.upperBound)\n\(request.id)")
                }
                return
            }
            self.cancelSceneReads()
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - requestedAt) * 1000)
            // Session-local timing only. Do not log media IDs or source URLs.
            let timing = "\(latest.id)|\(image?.source ?? "miss")|\(elapsed)|\(image?.requestMS ?? 0)|\(image?.decodeMS ?? 0)|\(image?.bytesIn ?? 0)"
            self.mpv?.setProperty("user-data/fastio-preview-timing", timing)
            if image == nil, !network, !self.usesDirectPlayer {
                self.sceneAwaitingReserve = true
                self.updateSceneAdmission()
            }
            if let image {
                let bounds = image.cue.map { "\n\($0.lowerBound)\n\($0.upperBound)" } ?? ""
                self.mpv?.scriptMessage("fastio-scene-preview", "\(latest.id)\n\(image.url.path)\(bounds)")
            }
        }
    }

    nonisolated static func covers(_ sampled: ScenePreviewRequest, current: ScenePreviewRequest,
                                   cue: Range<Double>?) -> Bool {
        sampled.width == current.width && sampled.height == current.height &&
            cue?.contains(current.time) == true
    }

    // Renew only a verified file on this profile. Do not reload mpv or
    // replace the playback stream just because a thumbnail URL expired.
    private func renewPreviewLink() async -> Bool {
        guard !stopped, !switching, !upgraded, !terminalFailure, sceneNetworkReady,
              Settings.shared.activeProfileID == profileID, let file = identity.cloudCaptions,
              Settings.shared.debrid.providerID.lowercased() == "torbox" else { return false }
        let key = Settings.shared.debrid.torboxAPIKey
        guard !key.isEmpty, DownloadItem.identity(for: key) == file.account,
              let fresh = try? await TorBoxClient(apiKey: key).requestDownloadURL(
                  torrentID: file.torrentID, fileID: file.videoID, failedHost: nil, forceRefresh: true),
              fresh.scheme == "https", !stopped, !switching, !upgraded, !terminalFailure,
              Settings.shared.activeProfileID == profileID, Settings.shared.debrid.torboxAPIKey == key,
              let port = currentURL.port else { return false }
        return await NvpDaemonClient.shared.updatePreviewURL(key: cacheKey, port: port, url: fresh.absoluteString)
    }

    private func releaseScenePreviews() {
        previewClock = PreviewPlaybackClock()
        requestScenePreview(nil)
        previewSetup?.cancel()
        previewSetup = nil
        previewConfigured = false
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
        buffering = false
        forwardState(force: true)
        mpv?.scriptMessage("fastio-first-frame", "")
        mpv?.scriptMessage("fastio-status", "")
        pushMetadata()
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
            timeline?.record(String(format: "upgrade warming at %.0f s", at))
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
            while position < at - 0.4 {
                guard await pause(seconds: 0.2) else { return }
                if position < at - 25 || position > at + 1 { break }
            }
            guard position >= at - 0.4, position <= at + 1 else { continue }
            await switchToUpgrade(target)
            return
        }
    }

    private func waitReady(_ target: UpgradeTarget, at: Double) async -> WarmOutcome {
        let deadline = Date().addingTimeInterval(90)
        while Date() < deadline {
            guard await pause(seconds: 1) else { return .timedOut }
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

    private func switchToUpgrade(_ target: UpgradeTarget) async {
        guard !stopped, let player = mpv else { return }
        let daemon = NvpDaemonClient.shared
        let at = position
        guard await daemon.open(key: target.cacheKey, url: target.url, start: at, windowID: nil,
                                sizeBytes: target.sizeBytes, durationSeconds: identity.durationSeconds),
              let proxy = await daemon.proxyURL(), !stopped else {
            guard !stopped, !Task.isCancelled else { return }
            timeline?.record("upgrade open failed; staying on start source")
            _ = await daemon.open(key: cacheKey, url: startLink.absoluteString, start: position,
                                  windowID: nil, sizeBytes: identity.sizeBytes,
                                  durationSeconds: identity.durationSeconds)
            return
        }
        clearRecovery()
        reserveReport = PlaybackReserveReport()
        releaseScenePreviews()
        // Never renew the pre-upgrade link once the pick takes over.
        stopLinkRenewal()
        switching = true
        currentURL = proxy
        timeline?.record(String(format: "switching to %@ at %.1f s", target.label, at))
        player.loadFile(url: proxy.absoluteString, start: at,
                        proxyMemory: .init(sizeBytes: target.sizeBytes, durationSeconds: identity.durationSeconds))
    }

    private func finishSwitch() {
        switching = false
        upgraded = true
        timeline?.record("upgraded to \(upgrade?.label ?? "pick")")
        mpv?.scriptMessage("fastio-status", "")
        let startKey = cacheKey
        Task { await NvpDaemonClient.shared.forget(key: startKey) }
        startUpgradeRenewal()
    }

    /// The pick failed to decode at the switch: return to the start source.
    private func revertSwitch() async {
        switching = false
        guard !stopped, let player = mpv else { return }
        timeline?.record("upgrade failed to decode; back to start source")
        let daemon = NvpDaemonClient.shared
        guard await daemon.open(key: cacheKey, url: startLink.absoluteString, start: position,
                                windowID: nil, sizeBytes: identity.sizeBytes,
                                durationSeconds: identity.durationSeconds),
              let proxy = await daemon.proxyURL(), !stopped else {
            fail("The embedded player could not decode this stream.")
            return
        }
        currentURL = proxy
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
        let metadata = identity.nextEpisode?.oscPayload(duration: duration,
            preferences: Settings.shared.playback.upNext, session: sessionID) ?? ""
        mpv?.scriptMessage("fastio-next", nextCard.payload(metadata))
    }

    private func startHeartbeat() {
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !stopped else { return }
                forwardState()
                if sceneAwaitingReserve { updateSceneAdmission() }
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
                if eligibleForRecovery {
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - lastRecoveryPoll >= 3 {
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
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private var eligibleForRecovery: Bool {
        opened && firstFrame && buffering && !paused && !stopped && !terminalFailure
            && !switching && !startURL.isFileURL && Settings.shared.activeProfileID == profileID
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
        // Keep the loaded media, selected tracks, subtitle delay and decoder.
        // Replacing the file here would acquire another URL and discard them.
        let command = ["seek", String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), position), "absolute+exact"]
        if let perform = hooks.embeddedCommand { perform(command) }
        else { mpv?.command(command) }
        timeline?.record("buffer recovery at current playhead")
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
        guard !stopped else { return }
        stopPlaybackObservations()
        forYou?.end(.quit, position: position, duration: duration)
        outputDelay = nil
        nextCard.clear()
        stopped = true
        releaseScenePreviews()
        reportAddonPlaying(nil)
        finishTracking()
        resumeMatch?.checkpoint(position: position, duration: duration,
            ready: firstFrame && durationKnown && !switching && !buffering && !seeking && !terminalFailure,
            stopping: true, excluding: localSkip?.segments ?? [])
        startupTask?.cancel()
        startupDeadline?.cancel()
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
    func stopForReplacement()
    func stop()
    func flushProgress()
}

extension PlaybackSessionControlling {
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
            flushProgress()
            onNext()
            return true
        }
        guard firstFrame, let command = action.mpvCommand else { return false }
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
