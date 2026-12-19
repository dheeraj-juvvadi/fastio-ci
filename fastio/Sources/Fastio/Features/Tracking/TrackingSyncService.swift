import Foundation
import Combine

// MARK: - Tracking / sync service
//
// Port of upstream `SyncManager.kt`, `watching/sync/*` and
// `TrackingScrobbleCoordinator` wiring, reduced to the desktop data model
// (`WatchHistory` is both the progress store and the watched store).
//
// Two independent destinations:
//   • the Nuvio account backend (Supabase RPCs) — progress + watched, delta
//     pull every 15 min and on foreground, push debounced 500 ms;
//   • the connected trackers (Trakt / Simkl / MDBList) — scrobbles from
//     `TrackingScrobbleRuntime`, watched history write-through, and a pull that
//     is merged into `WatchHistory`.

@MainActor public final class TrackingSyncService: ObservableObject {
    public static let shared = TrackingSyncService()

    @Published public private(set) var lastSyncAt: Date?
    @Published public private(set) var lastError: String?
    @Published public private(set) var isSyncing = false

    private let store = TrackingCredentialStore.shared
    private let backend = TrackingSyncBackend.shared
    private let history = WatchHistory.shared

    private var started = false
    private var observation: AnyCancellable?
    private var profileObservation: AnyCancellable?
    private var timer: Timer?
    private var pushTask: Task<Void, Never>?
    private var applyingRemote = false
    private var syncInFlight = false
    private var syncTask: Task<Void, Never>?
    private var syncGeneration = UUID()
    private var pendingEntries: [String: WatchHistoryEntry] = [:]
    private var nextSyncAfter = Date.distantPast
    private var consecutiveFailures = 0
    /// `Settings.loadHistory` replays every stored row (clear + record) when a
    /// profile is switched. Those are not user actions, so they must not fan out
    /// as tracker writes; the switch ends with a pull instead.
    private var suppressWritesUntil = Date.distantPast

    /// Source cadence: periodic pull every 15 min.
    private let pullInterval: TimeInterval = 15 * 60
    /// Source `ProviderCredentialSync` debounce.
    private let pushDebounce: TimeInterval = 0.5

    private init() {}

    // MARK: Lifecycle

    /// Idempotent bootstrap, called at app launch (FastioApp.init).
    @MainActor
    public func start() {
        guard !SnapshotHarness.isActive, !OfflinePlaybackHarness.isActive else { return }
        guard !started else { return }
        started = true
        TrackingScrobbleRuntime.shared.start()
        observation = history.observe { [weak self] change in
            // The history notification belongs to the profile at emission,
            // even when the main actor processes it after a profile switch.
            guard let owner = Settings.shared.activeProfileID else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, Settings.shared.activeProfile?.id == owner,
                      self.store.activeProfileID == owner.uuidString else { return }
                self.handle(change)
            }
        }
        profileObservation = Settings.shared.$activeProfileID
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
              Task { @MainActor in
                guard let self else { return }
                self.store.syncActiveProfile()
                self.syncGeneration = UUID()
                self.syncTask?.cancel()
                self.pushTask?.cancel()
                self.pendingEntries = [:]
                self.syncInFlight = false
                self.isSyncing = false
                self.nextSyncAfter = .distantPast
                self.consecutiveFailures = 0
                TrackingSyncPreferences.shared.load(Settings.shared.activeProfileID)
                self.lastSyncAt = TrackingSyncPreferences.shared.document.lastSuccess
                self.lastError = TrackingSyncPreferences.shared.document.lastError
                self.suppressWritesUntil = Date().addingTimeInterval(3)
                self.syncNow()
              }
            }
        timer = Timer.scheduledTimer(withTimeInterval: pullInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.syncNow() }
        }
        // Source `foregroundPullDelay` = 2500 ms after the surface appears.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            self?.syncNow()
        }
    }

    /// Manual "Sync now" from settings. Single-flight: overlapping triggers
    /// (timer, profile sink, foreground) collapse into one run, and a run that
    /// failed backs off exponentially with jitter.
    public func syncNow(manual: Bool = false) {
        guard !SnapshotHarness.isActive, !OfflinePlaybackHarness.isActive else { return }
        if manual, let owner = Settings.shared.activeProfile?.id {
            TrackingScrobbleRuntime.shared.retryPending(for: owner)
        }
        guard !syncInFlight, manual || Date() >= nextSyncAfter else { return }
        syncInFlight = true
        let generation = syncGeneration
        syncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let hadError = await self.runSync()
            guard !Task.isCancelled, generation == self.syncGeneration else { return }
            self.syncInFlight = false
            if hadError {
                self.consecutiveFailures += 1
                let backoff = min(60 * pow(2, Double(self.consecutiveFailures - 1)), 900)
                let jitter = Double.random(in: 0...min(30, backoff * 0.2))
                self.nextSyncAfter = Date().addingTimeInterval(backoff + jitter)
            } else {
                self.consecutiveFailures = 0
                self.nextSyncAfter = .distantPast
            }
        }
    }

    // MARK: Local write-through

    private func handle(_ change: WatchHistoryChange) {
        guard !applyingRemote, Date() >= suppressWritesUntil else { return }
        switch change {
        case .upsert(let entry):
            schedulePush(entry)
        case .remove(let itemID, let season, let episode):
            pendingEntries[WatchHistory.key(itemID: itemID, season: season, episode: episode)] = nil
            pushRemoval(itemID: itemID, season: season, episode: episode)
        case .clear:
            pushTask?.cancel()
            pendingEntries.removeAll()
        }
    }

    private func schedulePush(_ entry: WatchHistoryEntry) {
        guard let owner = Settings.shared.activeProfileID else { return }
        let generation = syncGeneration
        pendingEntries[entry.id] = entry
        pushTask?.cancel()
        pushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((self?.pushDebounce ?? 0.5) * 1_000_000_000))
            guard !Task.isCancelled, let self, self.syncGeneration == generation,
                  Settings.shared.activeProfile?.id == owner, self.store.activeProfileID == owner.uuidString else { return }
            let entries = self.pendingEntries.values
            self.pendingEntries = [:]
            for row in entries { self.push(row) }
        }
    }

    private func push(_ entry: WatchHistoryEntry) {
        let record = TrackingWatchedRecord(
            contentId: entry.itemID,
            contentType: entry.isEpisode ? "series" : entry.mediaType,
            title: entry.title,
            season: entry.season,
            episode: entry.episode,
            watchedAt: TrackingTime.epochMs(entry.updatedAt)
        )

        if entry.isEffectivelyCompleted {
            if store.isConnected(.trakt) {
                Task { try? await TraktClient.shared.addToHistory([record]) }
            }
            if store.isConnected(.simkl) {
                Task { try? await SimklClient.shared.addToHistory([record]) }
            }
            if store.hasWriteSession(.mdblist) {
                Task { try? await MdbListClient.shared.addToWatched([record]) }
            }
        }

        // Account backend: push both progress and the watched mark so the other
        // device sees the same row regardless of which rule completed it.
        let profileId = store.activeProfileIndex
        let progress = TrackingProgressRecord.from(entry: entry)
        let completed = entry.isEffectivelyCompleted
        let generation = syncGeneration
        Task { @MainActor [backend] in
            guard generation == syncGeneration, await Self.accountSyncEnabled() else { return }
            try? await backend.pushProgress(profileId: profileId, entries: [progress])
            guard generation == syncGeneration else { return }
            if completed {
                try? await backend.pushWatched(profileId: profileId, items: [record])
            }
        }
    }

    private func pushRemoval(itemID: String, season: Int?, episode: Int?) {
        let record = TrackingWatchedRecord(
            contentId: itemID,
            contentType: season != nil ? "series" : "movie",
            season: season,
            episode: episode
        )
        if store.isConnected(.trakt) {
            Task { try? await TraktClient.shared.removeFromHistory([record]) }
        }
        if store.isConnected(.simkl) {
            Task { try? await SimklClient.shared.removeFromHistory([record]) }
        }
        if store.hasWriteSession(.mdblist) {
            Task { try? await MdbListClient.shared.removeFromWatched([record]) }
        }

        let profileId = store.activeProfileIndex
        let key = WatchHistory.syncKey(itemID: itemID, season: season, episode: episode)
        let generation = syncGeneration
        Task { @MainActor [backend] in
            guard generation == syncGeneration, await Self.accountSyncEnabled() else { return }
            try? await backend.deleteProgress(profileId: profileId, keys: [key])
            guard generation == syncGeneration else { return }
            try? await backend.deleteWatched(profileId: profileId, items: [record])
        }
    }

    private static func accountSyncEnabled() async -> Bool {
        let state = await AuthStore.shared.state
        return state.isLoggedIn && !state.isAnonymous
    }

    // MARK: Remote pull

    private func runSync() async -> Bool {
        let profile = Settings.shared.activeProfileID
        isSyncing = true
        lastError = nil
        var errors: [String] = []
        var attempted = false

        if await Self.accountSyncEnabled() {
            guard !Task.isCancelled, Settings.shared.activeProfileID == profile else { return false }
            attempted = true
            let profileId = store.activeProfileIndex
            do {
                try await pullAccount(profileId: profileId, owner: profile)
            } catch {
                errors.append("Account sync failed. Check the connection and retry.")
            }
        }
        guard !Task.isCancelled, Settings.shared.activeProfileID == profile else { return false }
        if store.isConnected(.trakt) {
            attempted = true
            do {
                let rows = try await TraktClient.shared.pullWatched()
                try checkProfile(profile)
                mergeWatched(rows)
                let playback = try await TraktClient.shared.pullPlayback()
                try checkProfile(profile)
                mergeProgress(playback.compactMap(Self.entry(from:)))
            } catch {
                errors.append("Trakt sync failed. Check its connection and retry.")
            }
        }
        guard !Task.isCancelled, Settings.shared.activeProfileID == profile else { return false }
        if store.isConnected(.simkl) {
            attempted = true
            do {
                let rows = try await SimklClient.shared.pullAllItems()
                try checkProfile(profile)
                mergeWatched(rows)
                let playback = try await SimklClient.shared.pullPlayback()
                try checkProfile(profile)
                mergeProgress(playback.compactMap(Self.entry(from:)))
            } catch {
                errors.append("Simkl sync failed. Check its connection and retry.")
            }
        }
        guard !Task.isCancelled, Settings.shared.activeProfileID == profile else { return false }
        if store.isConnected(.mdblist) {
            attempted = true
            do {
                let rows = try await MdbListClient.shared.pullWatched()
                try checkProfile(profile)
                mergeWatched(rows)
                let playback = try await MdbListClient.shared.pullPlayback()
                try checkProfile(profile)
                mergeProgress(playback.compactMap(Self.entry(from:)))
            } catch {
                errors.append("MDBList sync failed. Check its connection and retry.")
            }
        }

        guard !Task.isCancelled, Settings.shared.activeProfileID == profile else { return false }
        isSyncing = false
        if attempted {
            lastError = errors.isEmpty ? nil : errors.joined(separator: " · ")
            TrackingSyncPreferences.shared.record(error: lastError)
            lastSyncAt = TrackingSyncPreferences.shared.document.lastSuccess
        }
        return !errors.isEmpty
    }

    private func pullAccount(profileId: Int, owner: UUID?) async throws {
        // Progress delta
        let progressCursor = backend.cachedProgressCursor(profileId: profileId)
        let delta = try await backend.pullProgressDelta(profileId: profileId, sinceEventId: progressCursor)
        try checkProfile(owner)
        if !delta.isEmpty {
            var rows: [WatchHistoryEntry] = []
            for event in delta {
                switch event.operation.lowercased() {
                case "delete":
                    if TrackingSyncPreferences.shared.document.conflictPolicy != .local {
                        history.removeRemote(
                            itemID: event.record.contentId,
                            season: event.record.season,
                            episode: event.record.episode
                        )
                    }
                default:
                    if let entry = Self.entry(from: event.record) {
                        rows.append(entry)
                    }
                }
            }
            mergeProgress(rows)
            if let last = delta.last {
                backend.storeProgressCursor(last.eventId, profileId: profileId)
            }
        } else if progressCursor == 0 {
            // First sync on this device: full snapshot instead of the delta.
            let snapshot = try await backend.pullProgress(profileId: profileId)
            try checkProfile(owner)
            mergeProgress(snapshot.compactMap(Self.entry(from:)))
        }

        // Watched delta
        let watchedCursor = backend.cachedWatchedCursor(profileId: profileId)
        let watchedDelta = try await backend.pullWatchedDelta(profileId: profileId, sinceEventId: watchedCursor)
        try checkProfile(owner)
        if !watchedDelta.isEmpty {
            for event in watchedDelta {
                switch event.operation.lowercased() {
                case "delete":
                    if TrackingSyncPreferences.shared.document.conflictPolicy != .local {
                        history.removeRemote(
                            itemID: event.record.contentId,
                            season: event.record.season,
                            episode: event.record.episode
                        )
                    }
                default:
                    mergeWatched([event.record])
                }
            }
            if let last = watchedDelta.last {
                backend.storeWatchedCursor(last.eventId, profileId: profileId)
            }
        } else if watchedCursor == 0 {
            let snapshot = try await backend.pullWatched(profileId: profileId)
            try checkProfile(owner)
            mergeWatched(snapshot)
        }
    }

    private func checkProfile(_ owner: UUID?) throws {
        try Task.checkCancellation()
        guard Settings.shared.activeProfileID == owner else { throw CancellationError() }
    }

    private func mergeProgress(_ rows: [WatchHistoryEntry]) {
        guard !Task.isCancelled, !rows.isEmpty else { return }
        applyingRemote = true
        history.mergeRemote(rows, policy: TrackingSyncPreferences.shared.document.conflictPolicy)
        applyingRemote = false
    }

    private func mergeWatched(_ rows: [TrackingWatchedRecord]) {
        guard !Task.isCancelled, !rows.isEmpty else { return }
        let entries = rows.compactMap(Self.entry(from:))
        guard !entries.isEmpty else { return }
        applyingRemote = true
        history.mergeRemote(entries, policy: TrackingSyncPreferences.shared.document.conflictPolicy)
        applyingRemote = false
    }

    // MARK: Conversion

    private static func entry(from record: TrackingProgressRecord) -> WatchHistoryEntry? {
        guard !record.contentId.isEmpty else { return nil }
        let existing = WatchHistory.shared.entry(itemID: record.contentId, season: record.season, episode: record.episode)
        return resumeEntry(record, existing: existing)
    }

    static func resumeEntry(_ record: TrackingProgressRecord, existing: WatchHistoryEntry?) -> WatchHistoryEntry {
        let isEpisode = record.season != nil && record.episode != nil
        let reportedDuration = Double(record.duration) / 1000
        var duration = reportedDuration
        var position = Double(record.position) / 1000
        if let percent = record.progressPercent, percent.isFinite {
            if duration <= 0 { duration = existing?.durationSeconds ?? 0 }
            if duration > 0 && record.position == 0 {
                position = min(max(percent, 0), 100) / 100 * duration
            }
        }
        let importedTitle = record.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        return WatchHistoryEntry(
            id: WatchHistory.key(itemID: record.contentId, season: record.season, episode: record.episode),
            itemID: record.contentId,
            mediaType: isEpisode ? MediaType.series.rawValue : (existing?.mediaType ?? MediaType.movie.rawValue),
            title: importedTitle.flatMap { $0.isEmpty ? nil : $0 } ?? existing?.title ?? record.contentId,
            poster: existing?.poster,
            positionSeconds: position,
            durationSeconds: duration,
            updatedAt: record.lastWatched > 0 ? TrackingTime.date(epochMs: record.lastWatched) : Date(),
            season: record.season,
            episode: record.episode,
            watched: existing?.watched ?? false,
            remoteProgressPercent: record.progressPercent
        )
    }

    private static func entry(from record: TrackingWatchedRecord) -> WatchHistoryEntry? {
        guard !record.contentId.isEmpty else { return nil }
        let isEpisode = record.season != nil && record.episode != nil
        let existing = WatchHistory.shared.entry(
            itemID: record.contentId,
            season: record.season,
            episode: record.episode
        )
        let date = record.watchedAt > 0 ? TrackingTime.date(epochMs: record.watchedAt) : Date()
        return WatchHistoryEntry(
            id: WatchHistory.key(itemID: record.contentId, season: record.season, episode: record.episode),
            itemID: record.contentId,
            mediaType: isEpisode ? MediaType.series.rawValue : (existing?.mediaType ?? MediaType.movie.rawValue),
            title: record.title.isEmpty ? (existing?.title ?? record.contentId) : record.title,
            poster: existing?.poster,
            positionSeconds: existing?.positionSeconds ?? 0,
            durationSeconds: existing?.durationSeconds ?? 0,
            updatedAt: date,
            season: record.season,
            episode: record.episode,
            watched: true
        )
    }
}
