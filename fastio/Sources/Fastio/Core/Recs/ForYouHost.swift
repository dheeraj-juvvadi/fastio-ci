import AppKit
import Combine
import Darwin
import FastioRecs
import FastioRecsBridge
import Observation
import os

extension RecsMedia {
    init?(id: String, type: MediaType) {
        guard type == .movie || type == .series else { return nil }
        self.init(id: id, kind: type == .movie ? .movie : .tv)
        guard directID != nil || imdb != nil else { return nil }
    }

    init?(item: MediaItem) { self.init(id: item.id, type: item.type) }
}

struct ForYouExposure {
    let id = UUID().uuidString
    let row: String
    let slot: Int
    let card: RecsPage.Card
}

@MainActor @Observable
final class ForYouHost {
    static let shared = ForYouHost()
    private(set) var page: RecsPage?
    @ObservationIgnored private let work = ForYouWorkQueue()
    @ObservationIgnored private var subscriptions = Set<AnyCancellable>()
    @ObservationIgnored private var profile: String?
    @ObservationIgnored private var resolvedIDs: [String: Int] = [:]
    @ObservationIgnored private var shelfArtwork = ForYouSpotlight.ShelfArtwork()
    @ObservationIgnored private var session = ""
    @ObservationIgnored private var playerActive = false
    @ObservationIgnored private var livePlayers = Set<ObjectIdentifier>()
    @ObservationIgnored private var casting = false
    @ObservationIgnored private var externalPlayer: pid_t?
    @ObservationIgnored private var externalHandoff = false
    @ObservationIgnored private var nightlyDue = true
    @ObservationIgnored private var refreshRequested = false
    @ObservationIgnored private var refresh: Task<Void, Never>?
    @ObservationIgnored private var night: Task<Void, Never>?
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var running = false
    @ObservationIgnored private var lastSelection: (RecsMedia, ForYouExposure, TimeInterval)?
    @ObservationIgnored private var enabled = false

    private var playing: Bool { playerActive || !livePlayers.isEmpty || casting || externalHandoff }

    var identities: ForYouSpotlightIdentity { ForYouSpotlightIdentity(resolvedIDs) }

    func start() {
        guard !enabled else { return }
        enabled = true
        work.reapOrphanedWorker()
        let settings = Settings.shared
        playerActive = PlayerBridge.shared.state.isActive
        work.setPlaying(playing)
        settings.$activeProfileID.removeDuplicates().sink { [weak self] id in
            self?.activate(id)
        }.store(in: &subscriptions)
        PlayerBridge.shared.$state.map(\.isActive).removeDuplicates().dropFirst().sink { [weak self] active in
            guard let self else { return }
            playerActive = active
            playbackChanged()
        }.store(in: &subscriptions)
        CastController.shared.$active.map { $0 != nil }.removeDuplicates().sink { [weak self] active in
            guard let self, casting != active else { return }
            casting = active
            playbackChanged()
        }.store(in: &subscriptions)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] notification in
                guard let self, let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.processIdentifier == externalPlayer else { return }
                externalPlayback(active: false)
            }.store(in: &subscriptions)
        EnrichmentStore.shared.$settings.map { $0.tmdbEnabled ? $0.trimmedTMDBKey : "" }.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.letterboxdChanged()
        }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification).sink { [weak self] _ in
            self?.work.stop()
        }.store(in: &subscriptions)
    }

    private func activate(_ id: UUID?) {
        let next = id?.uuidString.lowercased()
        guard next != profile else { return }
        profile = next
        resolvedIDs = [:]
        shelfArtwork = ForYouSpotlight.ShelfArtwork(owner: id)
        session = UUID().uuidString
        lastSelection = nil
        if page != nil { page = nil }
        loading?.cancel()
        refresh?.cancel()
        refresh = nil
        night?.cancel()
        work.cancelCurrent()
        nightlyDue = false
        refreshRequested = false
        guard let next else { return }
        let root = Self.root
        work.enqueue(RecsRecord(media: RecsMedia(id: "", kind: .movie),
            event: Event(key: "browse-session:" + session, profile: next, title: TitleID(.movie, 0),
                         date: .now, source: .app, signal: .sessionOpened).withSession(session)), root: root)
        loading = Task {
            let state = await work.read(root: root, profile: next)
            guard !Task.isCancelled, next == profile else { return }
            resolvedIDs = state.resolvedIDs
            publish(state.page)
            nightlyDue = !state.ranTonight
            schedule(delay: .seconds(30))
        }
        night = Task {
            while !Task.isCancelled {
                let now = Date.now
                guard let nextRun = Calendar.current.nextDate(after: now, matching: DateComponents(hour: 3),
                                                               matchingPolicy: .nextTime) else { return }
                do { try await Task.sleep(for: .seconds(nextRun.timeIntervalSince(now))) }
                catch { return }
                nightlyDue = true
                schedule()
            }
        }
    }

    static var root: URL { StoreLocation.directory.appendingPathComponent("recs", isDirectory: true) }

    private func publish(_ new: RecsPage?) {
        if new != page { page = new }
    }

    func rememberShelfArtwork(_ items: [MediaItem], profile owner: UUID) {
        guard enabled, !playing, profile == owner.uuidString.lowercased() else { return }
        shelfArtwork.record(items, profile: owner)
    }

    func livePlayback(_ player: AnyObject, active: Bool) {
        guard enabled else { return }
        let id = ObjectIdentifier(player)
        let changed = active ? livePlayers.insert(id).inserted : livePlayers.remove(id) != nil
        if changed { playbackChanged() }
    }

    func externalPlayback(active: Bool, application: NSRunningApplication? = nil) {
        guard enabled else { return }
        externalPlayer = application?.processIdentifier
        if externalHandoff != active {
            externalHandoff = active
            playbackChanged()
        }
    }

    private func playbackChanged() {
        work.setPlaying(playing)
        if playing { refresh?.cancel(); refresh = nil }
        else { schedule() }
    }

    func didFinish() {
        guard enabled else { return }
        refreshRequested = true
        schedule()
    }

    func letterboxdChanged() {
        guard enabled else { return }
        nightlyDue = true
        schedule(delay: .seconds(30))
    }

    /// Supply the original request target and successful provider reply,
    /// before addon claims and verified facts become indistinguishable.
    func observeAvailability(for target: DetailSourceTarget, streams: [ScoredStream],
                             verified: [String: Bool], complete: Bool, at date: Date = .now) {
        guard enabled, let profile, target.profile?.uuidString.lowercased() == profile,
              target.type == .movie, !verified.isEmpty else { return }
        work.observeAvailability(for: target, streams: streams, verified: verified, resolvedIDs: resolvedIDs,
                                 complete: complete, at: date, root: Self.root) { [weak self] record in
            guard let self, self.profile == record.event.profile else { return }
            if record.event.premium == false, let page = self.page, let premium = page.premium,
               record.media.directID == premium.id.tmdb {
                self.publish(ForYouAvailability.withoutPremium(page))
            }
            self.refreshRequested = true
            self.schedule()
        }
    }

    private func schedule(delay: Duration = .seconds(3)) {
        guard !playing, !running, refresh == nil, nightlyDue || refreshRequested, profile != nil else { return }
        refresh = Task {
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            let settings = Settings.shared
            guard !playing, !running, let profile, let owner = settings.activeProfileID,
                  owner.uuidString.lowercased() == profile else { refresh = nil; return }
            let root = Self.root
            let history = Settings.historyFile(profileKey: profile)
            let snapshot = ForYouSpotlight(
                series: settings.home.seriesMetadata,
                library: LibraryStore.fileURL == ProfileLibraryStorage.file("library", profileID: owner)
                    ? LibraryStore.shared.items : [],
                recent: WatchHistory.shared.fileURL == history ? WatchHistory.shared.entries : [],
                page: page, shelfArt: shelfArtwork.snapshot(for: owner))
            let artwork = ForYouSpotlightCache(settings: EnrichmentStore.shared.settings)
            let prepare = Task.detached(priority: .background) { [resolvedIDs = self.resolvedIDs] in
                await snapshot.metadata(resolved: resolvedIDs, cache: artwork) { key in
                    await ResponseCache.shared.lookup(key)?.data
                }
            }
            let metadata = await withTaskCancellationHandler {
                await prepare.value
            } onCancel: { prepare.cancel() }
            guard !Task.isCancelled else { return }
            refresh = nil
            guard !playing, self.profile == profile, settings.activeProfileID == owner else { return }
            let nightly = nightlyDue
            let tmdb = EnrichmentStore.shared.settings
            let request = RecsWork(root: root, imageDirectory: ImagePipeline.diskDirectory,
                profile: profile, history: history,
                letterboxd: settings.letterboxdUsername.isEmpty ? nil : settings.letterboxdUsername,
                credential: tmdb.tmdbEnabled ? tmdb.trimmedTMDBKey : "", nightly: nightly,
                spotlightMetadata: metadata.isEmpty ? nil : metadata)
            nightlyDue = false
            refreshRequested = false
            running = true
            let success = await work.run(request)
            let state = success ? await work.read(root: request.root, profile: profile) : nil
            running = false
            if let state, self.profile == profile {
                resolvedIDs = state.resolvedIDs
                // A loss or feedback that arrived after the worker drained
                // its journal takes precedence over this older result.
                if !refreshRequested { publish(state.page) }
            }
            if !success, self.profile == profile {
                nightlyDue = nightlyDue || nightly
                if playing { refreshRequested = true }
                else if refreshRequested { schedule() }
            } else {
                schedule()
            }
        }
    }

    func select(_ media: RecsMedia, exposure: ForYouExposure) {
        lastSelection = (media, exposure, ProcessInfo.processInfo.systemUptime)
    }

    func attribution(_ media: RecsMedia) -> ForYouExposure? {
        guard let (selected, exposure, at) = lastSelection, selected == media,
              ProcessInfo.processInfo.systemUptime - at < 600 else { return nil }
        return exposure
    }

    struct Context {
        let profile: String
        let session: String
        let exposure: ForYouExposure?
    }

    func context(for media: RecsMedia) -> Context? {
        guard enabled, let profile else { return nil }
        return Context(profile: profile, session: session, exposure: attribution(media))
    }

    func record(_ signal: Signal, media: RecsMedia, value: Double = 1, at date: Date = .now,
                context: Context? = nil, exposure: ForYouExposure? = nil, seconds: Double? = nil,
                playback: String? = nil, season: Int? = nil, episode: Int? = nil,
                duration: Double? = nil, telemetry: PlayerTelemetry? = nil, feedback: Feedback? = nil) {
        guard value.isFinite, let context = context ?? self.context(for: media) else { return }
        let attribution = exposure ?? context.exposure
        var event = Event(key: signal == .impression ? (attribution?.id ?? UUID().uuidString) : UUID().uuidString,
                          profile: context.profile, title: TitleID(media.kind, media.directID ?? 0),
                          date: date, source: .app, signal: signal, value: value)
        event.session = context.session
        event.playbackSession = playback
        event.season = season
        event.episode = episode
        event.durationSeconds = duration
        event.impression = attribution?.id
        event.row = attribution?.row
        event.slot = attribution?.slot
        event.visibleSeconds = seconds
        event.lane = attribution?.card.lane
        event.propensity = attribution?.card.propensity
        event.telemetry = telemetry
        work.enqueue(RecsRecord(media: media, event: event, feedback: feedback), root: Self.root)
        if feedback != nil {
            refreshRequested = true
            schedule()
        }
    }
}

private extension Event {
    func withSession(_ session: String) -> Self {
        var copy = self
        copy.session = session
        return copy
    }
}

enum ForYouWorkerProcess {
    static func make(executable: URL) -> Process {
        let process = Process()
        process.executableURL = executable
        process.qualityOfService = .background
        return process
    }
}

private final class ForYouWorkQueue: @unchecked Sendable {
    private let queue = DispatchQueue(label: "fastio.recs.journal", qos: .background)
    private let lock = NSLock()
    private var playing = false
    private var stopped = false
    private var pid: pid_t?
    private var buffered: [RecsRecord] = []
    private var availability = ForYouAvailability()
    private var root: URL?
    private var pendingFlush: DispatchWorkItem?
    private let log = Logger(subsystem: "fastio", category: "recommendations")

    func reapOrphanedWorker() {
        // The serial queue completes this scan before it can spawn a new helper.
        queue.async {
            ForYouWorkerOrphans.reap(at: Self.bundledWorkerURL)
        }
    }

    func enqueue(_ record: RecsRecord, root: URL) {
        queue.async { [self] in append(record, root: root) }
    }

    func observeAvailability(for target: DetailSourceTarget, streams: [ScoredStream],
                             verified: [String: Bool], resolvedIDs: [String: Int],
                             complete: Bool, at date: Date, root: URL,
                             changed: @escaping @MainActor @Sendable (RecsRecord) -> Void) {
        queue.async { [self] in
            guard let record = availability.observe(for: target, streams: streams, verified: verified,
                                                    complete: complete, at: date, resolvedIDs: resolvedIDs) else { return }
            append(record, root: root)
            DispatchQueue.main.async { changed(record) }
        }
    }

    private func append(_ value: RecsRecord, root: URL) {
        self.root = root
        var record = value
        record.event.timezoneOffsetMinutes = TimeZone.current.secondsFromGMT(for: record.event.date) / 60
        buffered.append(record)
        if buffered.count >= 64 {
            flush()
        } else if pendingFlush == nil {
            let item = DispatchWorkItem { [weak self] in self?.flush() }
            pendingFlush = item
            queue.asyncAfter(deadline: .now() + 2, execute: item)
        }
    }

    private func flush() {
        pendingFlush?.cancel()
        pendingFlush = nil
        guard let root, !buffered.isEmpty else { return }
        var retry: [RecsRecord] = []
        for (profile, events) in Dictionary(grouping: buffered, by: { $0.event.profile }) {
            do {
                let folder = root.appendingPathComponent("\(profile)/events")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try JSONEncoder().encode(events).write(to: folder.appendingPathComponent(UUID().uuidString + ".json"),
                                                       options: .atomic)
            } catch {
                log.error("Failed to write recommendations event batch")
                retry.append(contentsOf: events)
            }
        }
        buffered = Array(retry.suffix(512))
    }

    func read(root: URL, profile: String) async -> (page: RecsPage?, ranTonight: Bool, resolvedIDs: [String: Int]) {
        await withCheckedContinuation { continuation in
            queue.async {
                let directory = root.appendingPathComponent(profile)
                let saved = (try? Data(contentsOf: directory.appendingPathComponent("page.json")))
                    .flatMap { try? JSONDecoder().decode(RecsPage.self, from: $0) }
                let prepared = saved?.cached(in: ImagePipeline.diskDirectory)
                let page = self.availability.visiblePage(prepared, profile: profile)
                let day = RecsWork.nightKey()
                let nightly = try? String(contentsOf: directory.appendingPathComponent("nightly"), encoding: .utf8)
                let ids = UUID(uuidString: profile).map { ForYouSpotlightCache.identities(in: root, profile: $0) } ?? [:]
                continuation.resume(returning: (page, day == nightly && saved == prepared, ids))
            }
        }
    }

    func run(_ work: RecsWork) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                flush()
                guard lock.withLock({ !playing && !stopped }),
                      let binary = Self.workerURL else { continuation.resume(returning: false); return }
                let process = ForYouWorkerProcess.make(executable: binary)
                let input = Pipe()
                process.standardInput = input
                _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                process.standardOutput = FileHandle.nullDevice
                process.terminationHandler = { [self] process in
                    lock.withLock { if pid == process.processIdentifier { pid = nil } }
                    continuation.resume(returning: process.terminationStatus == 0)
                }
                do {
                    let config = try JSONEncoder().encode(work)
                    try process.run()
                    lock.withLock {
                        guard process.isRunning else { return }
                        pid = process.processIdentifier
                        if stopped { signal(SIGKILL) }
                        else if playing { signal(SIGSTOP) }
                    }
                    try? input.fileHandleForWriting.write(contentsOf: config)
                    try? input.fileHandleForWriting.close()
                } catch {
                    continuation.resume(returning: false)
                }
            }
        }
    }

    func setPlaying(_ active: Bool) {
        lock.withLock {
            guard playing != active else { return }
            playing = active
            signal(active ? SIGSTOP : SIGCONT)
        }
    }

    func cancelCurrent() { lock.withLock { signal(SIGKILL) } }

    func stop() {
        lock.withLock { stopped = true; signal(SIGKILL) }
        queue.async { [self] in flush() }
    }

    /// Only this helper is addressed. The playback app and its player sockets are unrelated.
    private func signal(_ value: Int32) {
        guard let pid else { return }
        kill(getpgid(pid) == pid ? -pid : pid, value)
    }

    private static var bundledWorkerURL: URL {
        Bundle.main.bundleURL.resolvingSymlinksInPath().appendingPathComponent("Contents/Helpers/fastio-recs-worker")
    }

    private static var workerURL: URL? {
        let bundled = bundledWorkerURL
        if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled }
        #if DEBUG
        if let executable = Bundle.main.executableURL {
            let sidecar = executable.deletingLastPathComponent().appendingPathComponent(bundled.lastPathComponent)
            if FileManager.default.isExecutableFile(atPath: sidecar.path) { return sidecar }
        }
        #endif
        return nil
    }
}

enum ForYouWorkerOrphans {
    static func reap(at helper: URL) {
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { return }
        let estimate = proc_listchildpids(1, nil, 0)
        guard estimate > 0 else { return }
        var candidates = [pid_t](repeating: 0, count: Int(estimate) + 32)
        let bytes = Int32(candidates.count * MemoryLayout<pid_t>.stride)
        let count = candidates.withUnsafeMutableBufferPointer {
            proc_listchildpids(1, $0.baseAddress, bytes)
        }
        guard count > 0 else { return }

        // Darwin's PROC_PIDPATHINFO_MAXSIZE macro doesn't import into Swift.
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        helper.withUnsafeFileSystemRepresentation { expectedPath in
            guard let expectedPath else { return }
            for pid in candidates.prefix(Int(count)) {
                guard let before = orphanInfo(pid),
                      path.withUnsafeMutableBufferPointer({ buffer in
                          guard let start = buffer.baseAddress else { return false }
                          return proc_pidpath(pid, start, UInt32(buffer.count)) > 0
                              && strcmp(start, expectedPath) == 0
                      }),
                      let after = orphanInfo(pid),
                      before.pbi_start_tvsec == after.pbi_start_tvsec,
                      before.pbi_start_tvusec == after.pbi_start_tvusec else { continue }
                kill(pid, SIGKILL)
            }
        }
    }

    private static func orphanInfo(_ pid: pid_t) -> proc_bsdinfo? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let bytes = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, bytes) == bytes,
              info.pbi_ppid == 1, info.pbi_uid == geteuid() else { return nil }
        return info
    }
}
