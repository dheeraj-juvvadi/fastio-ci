import Combine
import Foundation
import CoreFoundation

/// Distinguishes a player that ended (quit/stop/eof) from one whose socket
/// vanished underneath it. `end-file` arrives on the mpv IPC queue, so the
/// flag is marked there and read by the later close callback on the same queue.
final class PlaybackEndGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var sawEnd = false

    func recordEndFile(reason: String?) {
        guard reason != "error" else { return }
        lock.lock()
        sawEnd = true
        lock.unlock()
    }

    func socketCloseIsFailure(stopped: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !stopped && !sawEnd
    }
}

/// Test-only seams: a fake event source and fake player transport. Nil means
/// the real daemon. Nothing in production sets these.
struct PlaybackTestHooks {
    var events: AsyncStream<NvpDaemonEvent>?
    var resolve: (@Sendable (String?) async throws -> URL)?
    var swap: (@Sendable (String) async -> Bool)?
    var open: (@Sendable (String) async -> Bool)?
    var embeddedCommand: (@MainActor ([String]) -> Void)?
    var reserveReport: (@MainActor (String) -> Void)?
    /// Fake TorBox/daemon side for the quiet link renewer. Nil in production.
    var renewal: LinkRenewalEnvironment?
    /// Stands in for asking the helper why a read ended. Nil in production.
    var sourceIssue: (@MainActor () async -> ProviderSourceIssue?)?
}

@MainActor
final class DaemonPlaybackSession: PlaybackSessionControlling {
    let identity: PlaybackIdentity
    private let source: PlayerBridge.PlaybackSource?
    /// Whether this session may mint through TorBox at all. The key itself is
    /// read at mint time so removing or replacing it takes effect immediately.
    private let linkAccount: String
    private let hadTorBox: Bool
    private var torrentID: String?
    private var fileID: Int?
    /// The provider's size of that file, stored with every link recovery saves.
    private var fileBytes: Int64?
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
    private let initialURL: URL
    private var currentURL: URL
    private var outputDelay: AnyCancellable?
    private var shortcutChanges: AnyCancellable?
    private let properties: [String: String]
    private let script: String?
    private let timeline: PlaybackTimeline?
    private let requestHeaders: [String: String]
    private var usesDirectPlayer: Bool { !requestHeaders.isEmpty }
    private let onState: @MainActor (PlaybackState) -> Void
    private let onTelemetry: @MainActor (PlaybackTelemetry) -> Void
    private let onStartupPlaceholder: @MainActor () -> Bool
    private let onNextAtEnd: @MainActor () -> Void
    private let onNext: @MainActor () -> Void
    private let onAnotherSource: @MainActor () -> Void
    private var ipc: MpvIPC?
    private(set) var playerSocketPath = NvpDaemonClient.mpvSocketPath
    private var cachePoller: NvpCachePoller?
    private var eventsTask: Task<Void, Never>?
    private var startupTask: Task<Void, Never>?
    private var healthTask: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var skipTask: Task<Void, Never>?
    private var skipLookupSettings: SkipSourceSettings?
    private var pendingSegments: [SkipSegment]?
    private var skipOutputReady = false
    private var localSkip: LocalSkipCoordinator?
    private var durationKnown = false
    private var failedHosts: Set<String> = []
    private var replacementAttempts = 0
    private var failureCounter = NvpOriginFailureCounter()
    private var ignoreFailuresUntil = Date.distantPast
    private var stopped = false
    private var terminalFailure = false
    private var eventMonitoring = false
    private var reserveReport = PlaybackReserveReport()
    private var nextAction = UpNextAction()
    private let nextCard = UpNextStill.Card()
    private var firstFrame = false
    private var opened = false
    private var switching = false
    private var needsReload = false
    // Set when mpv reports EOF before duration - 5 s: the origin truncated the
    // response, so the session must re-mint and resume instead of parking on
    // the last frame or marking the title watched.
    private var truncatedEnd = false
    private var playbackRate = 1.0
    private var paused = false
    private var buffering = false
    private var position: Double
    private var duration: Double
    private var walkAway: WalkAwayPause?
    private var playbackSpeed: PlaybackSpeedSession?
    private lazy var resumeMatch = ResumeMatchSession(
        identity: identity, profileID: profileID,
        source: hooks.events == nil
            ? SeekAudioInput(url: currentURL, cacheKey: usesDirectPlayer ? nil : cacheKey) : nil
    )
    private lazy var scrobble = PlaybackScrobbleSession(
        identity: identity, profileID: profileID, sendToTrackers: hooks.events == nil
    )
    private let sessionID = UUID()
    private lazy var forYou = ForYouPlayback(identity: identity, session: sessionID, profileID: profileID)
    /// Profile that started this session. A late tick or teardown write after
    /// a profile switch must not land in the new profile's history file.
    private var addonActivity = AddonPlayerActivity()
    let profileID: UUID?
    private let hooks: PlaybackTestHooks
    private let endGuard = PlaybackEndGuard()
    private let createdAt = Date()
    /// Quiet renewal of an expiring TorBox link and measured server switches.
    /// Nil for anything that is not a TorBox media link of a known file.
    private var renewer: PlaybackLinkRenewer?
    private let renewalTarget: LinkRenewalTarget?
    /// Language-smart audio/subtitle choice and per-show memory (Wave C lang),
    /// on nvp's external mpv. Owns its own IPC connection.
    private var trackSelector: TrackAutoSelector?

    init(url: URL, identity: PlaybackIdentity, source: PlayerBridge.PlaybackSource?,
         torrentID: String?, fileID: Int?, torboxKey: String,
         properties: [String: String], script: String?, timeline: PlaybackTimeline?,
         requestHeaders: [String: String] = [:],
         onState: @escaping @MainActor (PlaybackState) -> Void,
         onTelemetry: @escaping @MainActor (PlaybackTelemetry) -> Void,
         onNext: @escaping @MainActor () -> Void,
         onNextAtEnd: (@MainActor () -> Void)? = nil,
         onStartupPlaceholder: @escaping @MainActor () -> Bool = { false },
         onAnotherSource: @escaping @MainActor () -> Void,
         hooks: PlaybackTestHooks = PlaybackTestHooks()) {
        initialURL = url
        currentURL = url
        self.identity = identity
        self.source = source
        self.torrentID = torrentID
        self.fileID = fileID
        fileBytes = torrentID == nil ? nil : identity.debridFileBytes
        linkAccount = DebridResolveKey.account(torboxKey)
        self.hadTorBox = !torboxKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        self.properties = properties
        self.script = script
        self.timeline = timeline
        self.requestHeaders = requestHeaders.filter {
            !$0.key.isEmpty && !$0.key.contains(":") && !$0.key.contains("\r") && !$0.key.contains("\n")
                && !$0.value.contains("\r") && !$0.value.contains("\n")
        }
        self.onState = onState
        self.onTelemetry = onTelemetry
        self.onStartupPlaceholder = onStartupPlaceholder
        self.onNextAtEnd = onNextAtEnd ?? onNext
        self.onNext = onNext
        self.onAnotherSource = onAnotherSource
        self.hooks = hooks
        position = identity.resumeSeconds
        duration = identity.durationSeconds ?? 0
        let profile = Settings.shared.activeProfileID
        profileID = profile
        let cacheKey = identity.cacheKey ?? "-/-/\(identity.sizeBytes.map(String.init) ?? "-")"
        let resolveKey = Self.linkKey(identity: identity, source: source, account: linkAccount)
        renewalTarget = requestHeaders.isEmpty ? LinkRenewalTarget.make(torrentID: torrentID, fileID: fileID,
            torboxKey: torboxKey, providerID: Settings.shared.debrid.providerID, cacheKey: cacheKey, url: url,
            profile: profile, playbackKey: identity.key, resolveKey: resolveKey,
            sizeBytes: torrentID == nil ? nil : identity.debridFileBytes) : nil
    }

    /// Starts the quiet renewer once the daemon has the link. Events still
    /// arrive through this session (`handle(_:)`), so it does not subscribe.
    private func startRenewal(mintedAt: Date) {
        guard renewer == nil, !stopped, !terminalFailure, let target = renewalTarget,
              hooks.events == nil || hooks.renewal != nil else { return }
        let renewer = PlaybackLinkRenewer(target: target, url: currentURL, mintedAt: mintedAt,
                                          handlesOutage: false, environment: hooks.renewal ?? .live(account: target.account))
        renewer.onRenewed = { [weak self] fresh in
            guard let self, !self.stopped else { return }
            self.currentURL = fresh
            self.failureCounter = NvpOriginFailureCounter()
            self.ignoreFailuresUntil = Date().addingTimeInterval(2)
        }
        self.renewer = renewer
        syncRenewal()
        renewer.start(ownEvents: false)
    }

    private func syncRenewal() {
        let state = LinkRenewalActivity(ready: firstFrame && !switching && !terminalFailure && recoveryTask == nil,
                                        paused: paused, seeking: reserveReport.seeking, buffering: buffering)
        renewer?.update(state)
        playbackSpeed?.update(state, renewer: renewer)
    }

    /// Test seam: the renewer this session runs, if its link qualifies.
    var linkRenewerForTests: PlaybackLinkRenewer? { renewer }

    func start() {
        guard !stopped, !terminalFailure, startupTask == nil, eventsTask == nil else { return }
        if let events = hooks.events {
            opened = true
            eventMonitoring = true
            startRenewal(mintedAt: hooks.renewal?.now() ?? Date())
            eventsTask = Task { [weak self] in
                for await event in events {
                    guard !Task.isCancelled, let self, !self.stopped else { return }
                    if !self.usesDirectPlayer { self.handle(event) }
                }
            }
            return
        }
        walkAway = WalkAwayPause(player: self, sessionID: sessionID, profileID: profileID,
                                  preference: \.pauseOnLockOrDisplaySleep)
        if !usesDirectPlayer && !initialURL.isFileURL { playbackSpeed = PlaybackSpeedSession(profileID: profileID) }
        startupTask = Task { [weak self] in
            guard let self, !stopped, !Task.isCancelled else { return }
            let daemon = NvpDaemonClient.shared
            // The socket request already starts/connects nvp and verifies
            // standalone support. Don't serialize a capability probe ahead
            // of it. Register events and fetch preferences while mpv binds.
            async let socket = daemon.standalonePlayerSocket()
            let options = properties, headers = requestHeaders, title = identity.title
            let hasNext = identity.nextEpisode != nil
            async let setup = MpvIPC.prepareSetup(properties: options, headers: headers, title: title, hasNext: hasNext)
            prepareSkipSegments()
            let events = await daemon.eventStream()
            guard !stopped, !Task.isCancelled else { return }
            eventsTask = Task { [weak self] in
                for await event in events {
                    guard !Task.isCancelled, let self, !self.stopped else { return }
                    if !self.usesDirectPlayer { self.handle(event) }
                }
            }
            if !usesDirectPlayer {
                // Only a baseline for later deltas. A slow stats response
                // must never gate loadfile or overwrite a live measurement.
                healthTask = Task { [weak self] in
                    guard !Task.isCancelled, let health = await daemon.startupHealth(),
                          let self, !Task.isCancelled, !stopped, !opened, !terminalFailure else { return }
                    _ = failureCounter.record(health)
                }
            }
            guard let socketPath = await socket, !stopped, !Task.isCancelled else {
                if !stopped && !Task.isCancelled { fail("The standalone player could not start.") }
                return
            }
            let packet = await setup
            guard !stopped, !terminalFailure, !Task.isCancelled else { return }
            guard Settings.shared.activeProfileID == profileID else { finishCleanlyFromPlayer(); return }
            playerSocketPath = socketPath
            let connection = MpvIPC(path: socketPath)
            let endGuard = self.endGuard
            eventMonitoring = true
            connection.onReady = { [weak self] in Task { @MainActor in self?.load(packet) } }
            connection.onEvent = { [weak self] name, value in
                let number = (value as? NSNumber).flatMap {
                    CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0.doubleValue
                }
                let flag = value as? Bool
                let text = value as? String
                if name == "end-file" { endGuard.recordEndFile(reason: text) }
                Task { @MainActor in self?.handle(name: name, number: number, flag: flag, text: text) }
            }
            connection.onClose = { [weak self] in
                Task { @MainActor in
                    guard let self, !self.stopped else { return }
                    if self.endGuard.socketCloseIsFailure(stopped: self.stopped) {
                        self.fail("The player control connection closed. Try another source.")
                    } else {
                        self.finishCleanlyFromPlayer()
                    }
                }
            }
            ipc = connection
            cachePoller = NvpCachePoller(ipc: connection, onHealth: { [weak self] health in
                Task { @MainActor in self?.handle(health) }
            })
            connection.start(deadline: Date().addingTimeInterval(5), observePlayback: true)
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

    private func load(_ setup: MpvIPC.Setup) {
        guard !stopped, !terminalFailure, !opened else { return }
        guard Settings.shared.activeProfileID == profileID else { finishCleanlyFromPlayer(); return }
        outputDelay = PlaybackTrackPreferences.observeDelay { [weak self] seconds in
            self?.ipc?.command(["set_property", "audio-delay", seconds])
        }
        ipc?.configure(setup)
        attachTrackSelector()
        startupTask = Task { [weak self] in
            guard let self, !stopped, !Task.isCancelled else { return }
            if let script, let ipc { await NvpDaemonClient.shared.loadOSCIfNeeded(path: script, ipc: ipc) }
            guard !stopped, !Task.isCancelled else { return }
            ipc?.scriptMessage("fastio-reset", "")
            shortcutChanges = PlaybackStore.shared.$settings.map(\.playerShortcuts).removeDuplicates().sink { [weak self] keys in
                self?.ipc?.command(["set_property", "user-data/fastio-shortcuts", keys.payload])
            }
            loadSkipSegments()
            if usesDirectPlayer {
                // Authenticated server/plugin streams use mpv's HTTP transport;
                // the nvp origin endpoint does not accept request headers yet.
                _ = await NvpDaemonClient.shared.stop()
                guard !stopped, !Task.isCancelled else { return }
                opened = true
                ipc?.command(["loadfile", currentURL.absoluteString, "replace", -1,
                              ["start": String(position)]])
                startHeartbeat()
                return
            }
            await alignInitialPosition()
            guard !stopped, !terminalFailure, !Task.isCancelled else { return }
            guard Settings.shared.activeProfileID == profileID else { finishCleanlyFromPlayer(); return }
            self.opened = true
            timeline?.record("nvp open")
            let opened = await NvpDaemonClient.shared.open(
                key: cacheKey, url: currentURL.absoluteString, start: position, windowID: nil,
                sizeBytes: identity.sizeBytes, durationSeconds: identity.durationSeconds)
            guard !stopped, !Task.isCancelled else { return }
            if !opened { fail("The player could not open this source."); return }
            startHeartbeat()
            if let target = renewalTarget {
                // Dated by the account that minted the link (captured at init),
                // not by whatever key the user has now.
                let link = currentURL
                let minted = await LinkRenewalEnvironment.mintedAt(of: link, playbackKey: identity.key,
                    cacheAccount: linkAccount, resolveKey: target.resolveKey,
                    torrentID: target.torrentID, fileID: target.fileID)
                guard !stopped, !Task.isCancelled, currentURL == link else { return }
                startRenewal(mintedAt: minted ?? createdAt)
            }
        }
    }

    func rejectPlaceholderSource(cacheKey observed: String?) {
        guard !stopped, observed == cacheKey else { return }
        RejectedPlaybackSources.shared.reject(identity.sourceAttempt, resolvedURL: currentURL.absoluteString,
                                             scope: .current, includeSelection: currentURL == initialURL, cacheKey: observed)
    }

    private var cacheKey: String { identity.cacheKey ?? "-/-/\(identity.sizeBytes.map(String.init) ?? "-")" }

    /// Fetch independently of the daemon. A fast cache hit waits in memory
    /// until the OSC reset, so it cannot be erased by that reset.
    private func prepareSkipSegments() {
        guard Settings.shared.playback.skipSegmentsEnabled, Settings.shared.activeProfileID == profileID else { return }
        let settings = SkipSourceStore.shared.settings
        guard skipLookupSettings != settings else { return }
        skipTask?.cancel()
        pendingSegments = nil
        skipLookupSettings = settings
        let anime = settings.animeSkipEnabled && !settings.animeSkipClientID.isEmpty && identity.episode != nil
        // Local detection works on its own. With no online provider there
        // is no reason to read the online cache or tracking credentials.
        guard !settings.introDBAddress.isEmpty || anime else { return }
        let enrichment = EnrichmentStore.shared.settings
        let simklID = anime ? TrackingCredentialStore.shared.credentials.simklClientID : ""
        skipTask = Task { [weak self, identity] in
            guard !Task.isCancelled else { return }
            let segments = await SkipSegmentRepository.shared.intervals(identity: identity,
                settings: settings, enrichment: enrichment, simklClientID: simklID)
            guard let self, !stopped, !terminalFailure, !Task.isCancelled,
                  Settings.shared.activeProfileID == profileID else { return }
            pendingSegments = segments
            deliverSkipSegments()
        }
    }

    private func deliverSkipSegments() {
        guard skipOutputReady, let segments = pendingSegments else { return }
        pendingSegments = nil
        if let localSkip { localSkip.setOnline(segments); return }
        ipc?.scriptMessage("fastio-skip", segments.map(\.payload).joined(separator: "\n"))
    }

    private func loadSkipSegments() {
        let playback = Settings.shared.playback
        let options = [playback.skipSegmentsEnabled, playback.skipIntroEnabled, playback.skipRecap,
                       playback.skipOutro, playback.autoplayNextEpisode, playback.showLoadingOverlay]
        ipc?.scriptMessage("fastio-options", options.map { $0 ? "1" : "0" }.joined(separator: "|"))
        ipc?.scriptMessage("fastio-sub-profiles", SubtitleRendering.profiles(playback))
        ipc?.scriptMessage("fastio-skip", "")
        guard playback.skipSegmentsEnabled else { skipTask?.cancel(); return }
        prepareSkipSegments()
        let settings = SkipSourceStore.shared.settings
        localSkip?.stop()
        localSkip = LocalSkipCoordinator(identity: identity, settings: settings) { [weak self] segments in
            self?.ipc?.scriptMessage("fastio-skip", segments.map(\.payload).joined(separator: "\n"))
        }
        skipOutputReady = true
        deliverSkipSegments()
    }

    /// On-device detection waits whenever the player does.
    private func observeLocalSkip() {
        guard durationKnown else { return }
        localSkip?.observe(position: position, duration: duration,
                           stalled: buffering || reserveReport.seeking || !firstFrame)
    }

    private func handle(_ event: NvpDaemonEvent) {
        guard !terminalFailure, eventMonitoring else { return }
        guard event.key == nil || event.key == cacheKey else { return }
        switch event.kind {
        case .originDown:
            if ProviderSourceIssue(reason: event.reason) == .placeholder {
                rejectPlaceholderSource(cacheKey: event.key)
                if !firstFrame, event.key == cacheKey, onStartupPlaceholder() { stop(); return }
                fail(ProviderSourceIssue.placeholder.message)
            } else if Date() >= ignoreFailuresUntil { recover() }
        case .firstFrame: markFirstFrame()
        case .disconnected:
            if endGuard.socketCloseIsFailure(stopped: stopped) {
                fail("The player stopped unexpectedly. Try another source.")
            } else {
                finishCleanlyFromPlayer()
            }
        case .linkExpiring:
            // A TorBox file renews quietly (no "switching" on the player);
            // anything else, or a link that dies before the first frame (the
            // renewer only acts on a playing session), keeps the full re-resolve.
            if let renewer, firstFrame { renewer.handle(event) } else { recover(invalidate: false) }
        default: break
        }
    }

    private func handle(_ health: NvpOriginHealth) {
        guard !usesDirectPlayer else { return }
        guard health.key == nil || health.key == cacheKey else { return }
        let unhealthy = failureCounter.record(health)
        if unhealthy, Date() >= ignoreFailuresUntil { recover() }
    }

    func handle(name: String, number: Double?, flag: Bool?, text: String?) {
        guard !stopped else { return }
        defer { syncRenewal() }
        if name == "user-data/fastio-source", text == "another" { onAnotherSource(); return }
        guard !terminalFailure else { return }
        switch name {
        case "user-data/fastio-sub-style":
            if opened, let text { SubtitleRendering.persistSize(text, profileID: profileID) }
        case "playback-time", "time-pos":
            if opened, let number, number.isFinite, number >= 0 {
                position = number
                if !switching { scrobble.observePosition(position) }
                observeLocalSkip()
            }
        case "demuxer-cache-duration":
            reserveReport.observe(number)
        case "seeking":
            if let flag, flag != reserveReport.seeking {
                let eligible = !switching && !buffering && hooks.events == nil && Settings.shared.activeProfileID == profileID
                forYou?.seeking(flag, position: position, duration: duration,
                                source: eligible ? SeekAudioInput(url: currentURL, cacheKey: usesDirectPlayer ? nil : cacheKey) : nil)
                reserveReport.seek(flag)
                if flag && !switching { scrobble.beginSeek() }
                forwardState(force: true)
            }
        case "duration":
            if opened, let number, number.isFinite, number > 0 { duration = number; durationKnown = true; pushMetadata() }
        case "playback-restart":
            if let number, number.isFinite, number >= 0 { position = number }
            markFirstFrame()
        case "speed":
            if let number, number.isFinite, number > 0 { playbackRate = number }
        case "pause":
            guard let next = flag, next != paused else { return }
            paused = next
            scrobble.pauseChanged(paused, duration: duration)
            resumeMatch?.checkpoint(position: position, duration: duration,
                ready: paused && firstFrame && durationKnown && !switching && !buffering && !reserveReport.seeking && !terminalFailure,
                excluding: localSkip?.segments ?? [])
            forwardState(force: true)
            if firstFrame && !switching { reportAddonPlaying(!paused) }
            if stillPrompt.pauseChanged(paused) { keepWatching() }
        case "paused-for-cache":
            buffering = flag ?? false
            forYou?.bufferingChanged(buffering && !paused)
            forwardState(force: true)
            if !buffering, firstFrame {
                switching = false
                ipc?.scriptMessage("fastio-status", "")
                onState(.playing)
            }
        // The selector tells deliberate changes from its own and mpv's picks;
        // raw values only keep the baseline while it classifies.
        case "aid": forYou?.tracks(.audio, value: number.flatMap { Int(exactly: $0).map(String.init) } ?? text,
                                   counts: trackSelector?.classifiesChanges != true)
        case "sid": forYou?.tracks(.subtitles, value: number.flatMap { Int(exactly: $0).map(String.init) } ?? text,
                                   counts: trackSelector?.classifiesChanges != true)
        case "user-data/fastio-osc-visible":
            if let poller = cachePoller { Task { await poller.setVisible(flag ?? false) } }
        case "user-data/fastio-next-still":
            guard !nextAction.dismissed, Settings.shared.activeProfileID == profileID else { return }
            nextCard.request(text, session: sessionID, plan: identity.nextEpisode) { [weak self] in
                guard let self, !self.stopped, !self.terminalFailure, !self.nextAction.dismissed,
                      Settings.shared.activeProfileID == self.profileID else { return }
                self.publishNextCard()
            }
        case "user-data/fastio-next":
            handleNextRequest(text)
        case "eof-reached":
            if flag == true, opened, firstFrame, !switching, duration > 0, position >= duration - 5 { finishAtEOF() }
        case "end-file":
            if text == "error" {
                needsReload = true
                recover()
            } else if text == "quit" || text == "stop" {
                finishCleanlyFromPlayer()
            } else if text == "eof" {
                // End of file before duration - 5 s (or before the duration is
                // even known) is a truncated origin response, not the ending:
                // mint a fresh link, swap it in and resume at the current
                // position. Only a verified final position ends the session.
                let ending = duration > 0 && position >= duration - 5
                if ending {
                    finishAtEOF()
                } else {
                    truncatedEnd = true
                    needsReload = true
                    ipc?.scriptMessage("fastio-status", "switching")
                    recover()
                }
            }
        default: break
        }
    }

    private func markFirstFrame() {
        guard opened, !stopped, !terminalFailure else { return }
        scrobble.ready(position: position, duration: duration, paused: paused, reportSeek: !switching)
        if !firstFrame { timeline?.record("first frame") }
        firstFrame = true
        forYou?.start(position: position, duration: duration)
        reportAddonPlaying(!paused)
        truncatedEnd = false
        switching = false
        buffering = false
        forwardState(force: true)
        ipc?.scriptMessage("fastio-first-frame", "")
        ipc?.scriptMessage("fastio-status", "")
        onState(.playing)
        syncRenewal()
    }

    private func pushMetadata() {
        let subtitle = [identity.season.map { "Season \($0)" }, identity.episode.map { "Episode \($0)" }]
            .compactMap { $0 }.joined(separator: " · ")
        ipc?.scriptMessage("fastio-meta", identity.title + "\n" + subtitle)
        publishNextCard()
    }

    private func publishNextCard() {
        var metadata = identity.nextEpisode?.oscPayload(duration: duration,
            preferences: Settings.shared.playback.upNext, session: sessionID) ?? ""
        // The card asks before its countdown; the OSC sends `ask|session`.
        if !metadata.isEmpty, holdsAutomaticAdvance { metadata += "\nask" }
        ipc?.scriptMessage("fastio-next", nextCard.payload(metadata))
    }

    private func forwardState(force: Bool = false) {
        guard !usesDirectPlayer, opened, !stopped, !terminalFailure, !switching, Settings.shared.activeProfileID == profileID,
              let line = reserveReport.line(position: position, duration: duration, paused: paused, buffering: buffering,
                                            frame: firstFrame, force: force) else { return }
        if let report = hooks.reserveReport { report(line); return }
        guard hooks.events == nil else { return }
        let key = cacheKey
        Task { await NvpDaemonClient.shared.forwardMPVState(line, key: key) }
    }

    private func startHeartbeat() {
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.stopped else { return }
                self.forwardState()
                self.forYou?.sample(position: self.position, duration: self.duration, paused: self.paused,
                                    buffering: self.buffering, ready: self.firstFrame && !self.switching && !self.terminalFailure)
                self.onTelemetry(PlaybackTelemetry(sessionID: self.sessionID, itemID: self.identity.itemID,
                    mediaType: self.identity.mediaType.rawValue, title: self.identity.title,
                    poster: self.identity.poster, season: self.identity.season, episode: self.identity.episode,
                    position: self.position, duration: self.duration, paused: self.paused, buffering: self.buffering,
                    readySource: self.firstFrame && !self.switching && !self.terminalFailure ? self.identity.sourceAttempt : nil))
                if !self.switching, !self.buffering { self.scrobble.progress(duration: self.duration) }
                self.syncRenewal()
                if self.renewer == nil {
                    self.playbackSpeed?.sampleIfNeeded(cacheKey: self.cacheKey, host: self.currentURL.host)
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    /// Synchronous last-chance write used on app termination.
    var automationTracks: TrackAutoSelector? { trackSelector }

    func advanceFromAgent() -> Bool {
        guard playbackControlSample?.ready == true, identity.nextEpisode != nil,
              !nextAction.dismissed, nextAction.clicked("play|" + sessionID.uuidString, session: sessionID)
        else { return false }
        closeStillWatching()
        flushProgress()
        onNext()
        return true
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
              let player = ipc else { return false }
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
        guard !currentURL.isFileURL, hooks.events == nil else { return }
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
        stillDeadline?.cancel(); stillDeadline = nil
        stopped = true
        reportAddonPlaying(nil)
        finishTracking()
        resumeMatch?.checkpoint(position: position, duration: duration,
            ready: firstFrame && durationKnown && !switching && !buffering && !reserveReport.seeking && !terminalFailure,
            stopping: true, excluding: localSkip?.segments ?? [])
        startupTask?.cancel()
        healthTask?.cancel()
        eventsTask?.cancel()
        heartbeat?.cancel()
        recoveryTask?.cancel()
        renewer?.stop(); renewer = nil
        trackSelector?.detach(); trackSelector = nil
        skipTask?.cancel()
        localSkip?.stop(); localSkip = nil
        if let poller = cachePoller { Task { await poller.setVisible(false) } }
        cachePoller = nil
        ipc?.command(["stop"])
        ipc?.close()
        ipc = nil
    }

    /// Same plan as the embedded player, on nvp's mpv socket. Only for the
    /// profile that started the session; never for authenticated direct streams'
    /// headers (the selector never sends any).
    private func attachTrackSelector() {
        guard trackSelector == nil, !stopped, hooks.events == nil,
              Settings.shared.activeProfileID == profileID else { return }
        let selector = TrackAutoSelector()
        selector.onUserChange = { [weak self] kind in
            guard let self, !self.stopped, Settings.shared.activeProfileID == self.profileID else { return }
            self.forYou?.userSwitchedTrack(audio: kind == .audio)
        }
        selector.attach(plan: TrackAutoSelector.plan(identity: identity, profileID: profileID, settings: Settings.shared.playback),
                        socketPath: playerSocketPath)
        trackSelector = selector
    }

    /// A quit/end event (window close, q, ⌘W, or mpv's own end) is a normal
    /// finish: save progress once and return to idle without error UI.
    private func finishAtEOF() {
        forYou?.end(.completed, position: position, duration: duration)
        if identity.nextEpisode != nil, Settings.shared.activeProfileID == profileID,
           nextAction.atEnd(enabled: Settings.shared.playback.autoplayNextEpisode && !holdsAutomaticAdvance,
                            ready: firstFrame && !switching, position: position, duration: duration) { onNextAtEnd() }
        if !stopped, !terminalFailure { onNaturalEnd?() }
        finishCleanlyFromPlayer()
    }

    private func finishCleanlyFromPlayer() {
        guard !stopped, !terminalFailure else { return }
        stop()
        onState(.idle)
    }

    private func fail(_ message: String) {
        guard !stopped, !terminalFailure else { return }
        stopPlaybackObservations()
        forYou?.end(truncatedEnd ? .badCopy : .networkError, position: position, duration: duration)
        terminalFailure = true
        startupTask?.cancel()
        healthTask?.cancel()
        skipTask?.cancel()
        finishTracking()
        ipc?.scriptMessage("fastio-status", "failed\n" + message)
        onState(.failed(message))
        heartbeat?.cancel()
        recoveryTask?.cancel()
        renewer?.stop(); renewer = nil
    }

    private func recover(invalidate: Bool = true) {
        guard !stopped, !terminalFailure, recoveryTask == nil else { return }
        if usesDirectPlayer {
            fail("The source stopped responding. Refresh its streams or check its connection, then retry.")
            return
        }
        switching = true
        onState(.switchingServer)
        ipc?.scriptMessage("fastio-status", "switching")
        // Recovery owns the link now: a quiet renewal still in flight must not
        // land on top of the link recovery is about to install.
        renewer?.cancelInFlight()
        recoveryTask = Task { [weak self] in
            guard let self else { return }
            defer { recoveryTask = nil; syncRenewal() }
            do {
                await restoreFileIdentity()
                while (!invalidate || replacementAttempts < 2), failedHosts.count < 3 {
                    try Task.checkCancellation()
                    let host = currentURL.host?.lowercased() ?? ""
                    if invalidate, !host.isEmpty {
                        failedHosts.insert(host)
                        await DebridLinkCache.shared.invalidate(host: host)
                    }
                    if invalidate { replacementAttempts += 1 }
                    let requestedAt = Date()
                    let fresh = try await resolveReplacement(failedHost: host)
                    try Task.checkCancellation()
                    guard !stopped else { return }
                    guard let nextHost = fresh.host?.lowercased(), !failedHosts.contains(nextHost) else {
                        if let host = fresh.host?.lowercased() { await DebridLinkCache.shared.invalidate(host: host) }
                        currentURL = fresh
                        if !invalidate { fail("The provider returned an unavailable server. Try another source."); return }
                        continue
                    }
                    let swapped: Bool
                    if let swap = hooks.swap {
                        swapped = await swap(fresh.absoluteString)
                    } else {
                        swapped = await NvpDaemonClient.shared.swapURL(key: cacheKey, url: fresh.absoluteString)
                    }
                    guard swapped else {
                        fail("The player could not switch servers. Try another source.")
                        return
                    }
                    try Task.checkCancellation()
                    currentURL = fresh
                    // A non-forced resolve can hand back a TorBox answer cached
                    // up to 2 h 15 m ago: date it by its real mint, else by the
                    // request (the earliest a fresh mint can be).
                    let cachedMint = torrentID == nil || hooks.resolve != nil ? nil : await LinkRenewalEnvironment.mintedAt(
                        of: fresh, playbackKey: identity.key, cacheAccount: linkAccount,
                        torrentID: torrentID, fileID: fileID)
                    let mintedAt = min(cachedMint ?? requestedAt, requestedAt)
                    guard !stopped else { return }
                    // The renewer follows the link recovery installed (same file).
                    renewer?.adopt(target: renewalTarget, url: fresh, mintedAt: mintedAt)
                    failureCounter = NvpOriginFailureCounter()
                    ignoreFailuresUntil = Date().addingTimeInterval(2)
                    if let torrentID {
                        await DebridLinkCache.shared.storeRenewed(DebridLinkEntry(torrentID: torrentID,
                            fileID: fileID, url: fresh.absoluteString, mintedAt: mintedAt, playbackKey: identity.key,
                            sizeBytes: fileBytes), for: resolveKey)
                    }
                    if !firstFrame || needsReload {
                        if let open = hooks.open {
                            _ = await open(fresh.absoluteString)
                        } else {
                            _ = await NvpDaemonClient.shared.open(key: cacheKey, url: fresh.absoluteString,
                                start: position, windowID: nil, sizeBytes: identity.sizeBytes,
                                durationSeconds: identity.durationSeconds)
                        }
                        needsReload = false
                    }
                    return
                }
                if let host = currentURL.host?.lowercased() { await DebridLinkCache.shared.invalidate(host: host) }
                fail("Three server attempts failed. Try another source.")
            } catch is CancellationError {
                return
            } catch {
                let message: String
                if case DebridError.torboxKeyRemoved = error {
                    message = "The TorBox key was removed. Re-add it in Settings, then retry."
                } else if case DebridError.rateLimited(let wait) = error {
                    message = "The provider is rate-limited. Retry in \(Int(wait.rounded(.up))) seconds or try another source."
                } else {
                    message = "The streaming server is unavailable and the same file could not be refreshed. Try another source."
                }
                fail(message)
            }
        }
        syncRenewal()
    }

    private var resolveKey: String {
        Self.linkKey(identity: identity, source: source, account: linkAccount)
            ?? "\(linkAccount)/playback:\(identity.key)"
    }

    /// The `DebridLinkCache` key renewal and recovery store under: the key
    /// playback resolved through (season packs: by episode) when it belongs to
    /// the account that minted this link, else one derived from the source.
    nonisolated static func linkKey(identity: PlaybackIdentity, source: PlayerBridge.PlaybackSource?,
                                    account: String) -> String? {
        if let key = identity.debridLinkKey, !account.isEmpty, key.hasPrefix(account + "/") { return key }
        guard let hash = source?.infoHash else { return nil }
        return DebridResolveKey.make(hash: hash, fileIdx: source?.fileIdx,
                                     season: identity.season, episode: identity.episode, account: account)
    }

    /// The file behind a link that started without IDs, only when the cache
    /// proves it: this exact link, stored for this playback (an episode key
    /// needs that proof; a legacy entry is read only once it agrees).
    private func restoreFileIdentity() async {
        guard torrentID == nil else { return }
        var entry = await DebridLinkCache.shared.entry(for: resolveKey, playbackKey: identity.key)
        if entry == nil { entry = await DebridLinkCache.shared.entry(forPlaybackKey: identity.key, account: linkAccount) }
        if let entry, entry.url == currentURL.absoluteString,
           entry.playbackKey == nil || entry.playbackKey == identity.key {
            torrentID = entry.torrentID
            fileID = entry.fileID
            fileBytes = entry.sizeBytes
        }
    }

    /// A session that started with a TorBox key must mint with the key the
    /// user has now: after a removal, calling TorBox with the captured key only
    /// burns budget on a guaranteed 401.
    nonisolated static func torboxKeyForRemint(hadTorBox: Bool, current: String) throws -> String? {
        guard hadTorBox else { return nil }
        let key = current.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw DebridError.torboxKeyRemoved }
        return key
    }

    private func resolveReplacement(failedHost: String?) async throws -> URL {
        if let resolve = hooks.resolve {
            return try await resolve(failedHost)
        }
        if let key = try Self.torboxKeyForRemint(hadTorBox: hadTorBox,
                                                 current: Settings.shared.debrid.torboxAPIKey) {
            guard DebridResolveKey.account(key) == linkAccount else { throw DebridError.torboxKeyRemoved }
            let client = TorBoxClient(apiKey: key)
            if torrentID == nil, let source {
                let torrents = try await client.listTorrents()
                let matching = torrents.filter { torrent in
                    if let hash = source.infoHash { return torrent.hash?.lowercased() == hash.lowercased() }
                    guard let name = source.matchName, let size = source.sizeBytes else { return false }
                    return torrent.files.contains { $0.name == name && $0.sizeBytes == size }
                }
                // An episode never re-resolves to "largest file": in a season
                // pack that is another episode. Ambiguous packs fail instead.
                var file: DebridFile?
                if matching.count == 1, let torrent = matching.first {
                    if source.infoHash == nil {
                        file = torrent.files.first(where: { $0.name == source.matchName && $0.sizeBytes == source.sizeBytes })
                    } else {
                        file = await DebridFilePicker.resolve(files: torrent.files, fileIdx: source.fileIdx,
                            season: identity.season ?? source.season, episode: identity.episode ?? source.episode,
                            sizeBytes: source.sizeBytes, filename: source.matchName)
                    }
                }
                if let torrent = matching.first, let file {
                    torrentID = torrent.id
                    fileID = file.id
                    fileBytes = file.sizeBytes
                }
            }
            if let torrentID, let fileID {
                return try await client.requestDownloadURL(torrentID: torrentID, fileID: fileID,
                                                          failedHost: failedHost)
            }
        }
        guard let source, let base = source.addonBase, let addon = AddonClient(urlString: base) else {
            throw DebridError.unexpectedShape("The same file cannot be resolved.")
        }
        let videoID: String
        if let original = source.originalVideoID { videoID = original }
        else if let season = source.season, let episode = source.episode {
            videoID = "\(source.id):\(season):\(episode)"
        } else { videoID = source.id }
        let response = try await addon.streams(type: source.type, id: videoID, forceRefresh: true)
        let matches = (response.streams ?? []).filter { stream in
            if let hash = source.infoHash {
                return stream.infoHash?.lowercased() == hash.lowercased()
                    && stream.fileIdx == source.fileIdx && stream.sizeBytes == source.sizeBytes
            }
            guard let name = source.matchName, let size = source.sizeBytes else { return false }
            return (stream.behaviorHints?.filename ?? stream.name) == name
                && stream.sizeBytes == size && stream.fileIdx == source.fileIdx
        }
        guard matches.count == 1, let raw = matches.first?.url, let url = URL(string: raw),
              url.scheme == "https" || url.scheme == "http" else {
            throw DebridError.unexpectedShape("The remembered file is no longer available.")
        }
        return url
    }
}

// MARK: Are you still watching?

extension DaemonPlaybackSession {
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
            if !stillPrompt.isOpen { ipc?.scriptMessage("fastio-still", "clear|" + sessionID.uuidString) }
            return
        }
        guard stillPrompt.open(now: now, paused: paused, seconds: stillWatchingSeconds) else { return }
        ipc?.command(["set_property", "pause", true])
        ipc?.scriptMessage("fastio-still", "open|\(stillWatchingSeconds)|" + sessionID.uuidString)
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
        ipc?.scriptMessage("fastio-still", "done|" + sessionID.uuidString)
        if Settings.shared.activeProfileID == profileID { onStillWatching?(.kept) }
    }

    private func exitStillWatching() {
        guard !stopped else { return }
        stillPrompt.close()
        stillDeadline?.cancel(); stillDeadline = nil
        nextAction.dismiss()
        ipc?.scriptMessage("fastio-still", "done|" + sessionID.uuidString)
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
