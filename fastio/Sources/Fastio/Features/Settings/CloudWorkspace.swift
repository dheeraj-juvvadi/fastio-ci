import SwiftUI
import AppKit

/// One scope and one selection for the lanes, list and secondary panels.
/// A non-live workspace is read-only and has no dependency on app singletons.
@MainActor final class CloudWorkspace: ObservableObject {
    let scope: CloudLibraryScope
    let settings: DebridSettings
    let live: Bool
    let client: CloudLibraryClient
    let library: CloudLibraryBrowseStore
    let projector = CloudProjector()
    @Published private(set) var board = CloudBoard()
    @Published private(set) var rows = CloudRows()
    @Published private(set) var selection = CloudSelection()
    @Published private(set) var query = CloudQuery()
    @Published private(set) var speeds: [String: [Int64]] = [:]
    @Published private(set) var cooldownUntil: Date?
    @Published private(set) var loaded = false
    @Published private(set) var loading = false
    @Published private(set) var filtering = false
    @Published var busy: String?
    @Published var notice: String?
    @Published var confirmation: CloudConfirmation?
    @Published var pixeldrain: CloudPixeldrainTarget?
    @Published var review: CloudImportBatch?
    @Published var range = CloudRange.recent
    struct Reveal: Equatable {
        let id: String
        let request = UUID()
    }
    @Published private(set) var reveal: Reveal?
    private(set) var visible = false
    private var refreshTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    var actionTask: Task<Void, Never>?
    private var profile: CloudProfileIndex?
    private var revision = UUID()
    private var queryRevision = UUID()
    private var pollCursor = 0
    private var fixedBoard = false
    private var resumeAfterStaging = false

    init(scope: CloudLibraryScope, settings: DebridSettings, store: CloudLibraryBrowseStore? = nil,
         client: CloudLibraryClient = .init(), live: Bool = false, initial: CloudBoard? = nil) {
        self.scope = scope
        self.settings = settings
        self.live = live && initial == nil && !SnapshotHarness.isActive
        self.client = client
        self.library = store ?? CloudLibraryBrowseStore()
        if let initial {
            fixedBoard = true
            board = initial
            rows = initial.all
            loaded = true
            var selected = CloudSelection()
            selected.reconcile(rows: initial.all, jobs: initial.byID)
            selection = selected
        }
    }

    var enabled: Bool { scope.enabled && !settings.cloudProviders.isEmpty }
    var torbox: Bool { scope.account(for: .torbox) != nil }
    var torboxKey: String { settings.apiKey(for: LibraryCloudProvider.torbox.rawValue) }
    var selected: CloudJob? { selection.id.flatMap { board.byID[$0] } }
    var selectedFile: LibraryCloudFile? { selection.fileID.flatMap { selected?.fileIndex[$0] } }
    var current: Bool { visible && scopeMatches }
    // During a Finder drag or an open panel the destination window can
    // temporarily lose key status. A direct drop may stage data locally in
    // that window. Every network action still requires current == true.
    var scopeMatches: Bool {
        guard live, enabled, !SnapshotHarness.isActive else { return false }
        let settings = Settings.shared
        return CloudLibraryScope(profile: settings.activeProfileID, settings: settings.debrid) == scope
            && CloudLibraryScope(profile: scope.profile, settings: self.settings) == scope
    }

    var mayWrite: Bool {
        guard torbox, busy == nil, !loading, !filtering, confirmation == nil, pixeldrain == nil else { return false }
        if case .available = board.extras.account { return true }
        return false
    }

    func setVisible(_ next: Bool) {
        guard next != visible else { return }
        visible = next
        if next {
            guard enabled, !fixedBoard else { return }
            if busy != nil && review != nil {
                resumeAfterStaging = true
                return
            }
            // Provider lists may be cached for ten minutes. A new visible
            // session needs a fresh queue before indicating free slots.
            refresh()
        } else {
            resumeAfterStaging = false
            revision = UUID()
            queryRevision = UUID()
            refreshTask?.cancel()
            searchTask?.cancel()
            actionTask?.cancel()
            refreshTask = nil
            searchTask = nil
            actionTask = nil
            if loading { loading = false }
            if filtering { filtering = false }
            if busy != nil { busy = nil }
            if confirmation != nil { confirmation = nil }
            if pixeldrain != nil { pixeldrain = nil }
        }
    }

    func stagingFinished() {
        if busy != nil { busy = nil }
        guard resumeAfterStaging else { return }
        resumeAfterStaging = false
        if current { refresh() }
    }

    func unmount() {
        setVisible(false)
        if pixeldrain != nil { pixeldrain = nil }
        actionTask?.cancel()
        actionTask = nil
        if review != nil { review = nil }
        if busy != nil { busy = nil }
    }

    func profileMedia() -> CloudProfileMedia {
        guard current else { return .init() }
        return CloudProfileMedia(saved: LibraryStore.shared.items, series: Settings.shared.home.seriesMetadata,
                                 watched: WatchedStore.shared.items, history: WatchHistory.shared.entries)
    }

    func refresh(fresh: Bool = true) {
        guard visible, enabled, !fixedBoard, !loading, busy == nil, pixeldrain == nil, !live || current else { return }
        refreshTask?.cancel()
        let token = UUID()
        revision = token
        loading = true
        refreshTask = Task { [weak self] in
            guard let self else { return }
            await self.reload(token: token, fresh: fresh)
            guard self.revision == token, !Task.isCancelled else { return }
            if self.loading { self.loading = false }
            // Sleep only while real work is outstanding and the view is visible.
            // Idle accounts, screenshots and hidden tabs have no poll loop.
            while self.current && !Task.isCancelled && self.shouldPoll {
                let delay = self.board.liveIDs.isEmpty && self.board.activeTransferIDs.isEmpty ? 60 : 20
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard self.current, self.revision == token else { return }
                if self.busy != nil || self.confirmation != nil || self.review != nil || self.pixeldrain != nil { continue }
                do { try await self.poll(token: token) }
                catch {
                    guard !Task.isCancelled, self.current, self.revision == token else { return }
                    await self.checkCooldown(token: token)
                    guard self.valid(token) else { return }
                    self.show("Live update stopped. Refresh to check the latest status.")
                    return
                }
            }
        }
    }

    private var shouldPoll: Bool {
        !board.liveIDs.isEmpty || !board.activeTransferIDs.isEmpty || !board.extras.queued.isEmpty
    }

    private func reload(token: UUID, fresh: Bool) async {
        let media = profileMedia()
        async let indexed = projector.index(media)
        let extras: CloudExtras
        if live {
            guard current else { return }
            async let info = client.cloudExtras(key: torboxKey, fresh: fresh)
            await library.load(scope: scope, settings: settings, client: client, fresh: fresh)
            extras = await info
        } else {
            // The legacy native-layout test injects an already loaded store.
            // Never start a network request from a snapshot or preview.
            extras = .init()
        }
        guard valid(token), library.scope == scope || !live else { return }
        if live && torbox { await checkCooldown(token: token) }
        let index = await indexed
        let items = library.scope == scope ? library.items : []
        let changes = await projector.board(items: items, extras: extras, failures: library.failures,
                                           profile: index, now: Date())
        guard valid(token) else { return }
        profile = index
        apply(changes, samples: changes.liveIDs)
    }

    private func valid(_ token: UUID) -> Bool {
        !Task.isCancelled && visible && revision == token && (!live || current)
    }

    private func checkCooldown(token: UUID) async {
        guard current, let host = TorBoxClient.defaultBaseURL.host else { return }
        let delay = await RateLimiter.shared.blockedFor(host: host)
        guard valid(token) else { return }
        let until = delay > 0 ? Date().addingTimeInterval(delay) : nil
        if cooldownUntil != until { cooldownUntil = until }
    }

    private func poll(token: UUID) async throws {
        guard let profile else { return }
        let original = board
        var replacements: [String: LibraryCloudItem] = [:]
        let ids = original.liveIDs
        // Rotate through large plans. Avoid re-downloading entire cloud lists
        // and file trees just to update a handful of active progress values.
        for offset in 0..<min(6, ids.count) {
            guard valid(token), busy == nil else { return }
            let id = ids[(pollCursor + offset) % ids.count]
            guard let previous = original.byID[id]?.item else { continue }
            let latest = try await client.currentDownload(previous, key: torboxKey)
            guard latest.hash == previous.hash, latest.activity.created == previous.activity.created,
                  latest.occupiesSlot else {
                if valid(token), busy == nil { await reload(token: token, fresh: true) }
                return
            }
            replacements[id] = latest
        }
        if !ids.isEmpty { pollCursor = (pollCursor + 6) % ids.count }
        var extras = original.extras
        if !original.activeTransferIDs.isEmpty {
            guard valid(token), busy == nil else { return }
            extras.transfers = try await client.transfers(key: torboxKey)
            if !extras.transfers.contains(where: \.running) {
                if valid(token), busy == nil { await reload(token: token, fresh: true) }
                return
            }
        }
        if ids.isEmpty && !extras.queued.isEmpty {
            guard valid(token), busy == nil else { return }
            await reload(token: token, fresh: true)
            return
        }
        guard valid(token), busy == nil else { return }
        let next = await projector.updated(original, replacements: replacements, extras: extras, profile: profile)
        guard valid(token), busy == nil else { return }
        apply(next, samples: Array(replacements.keys))
    }

    private func apply(_ next: CloudBoard, samples: [String]) {
        if current { IntegrationsDebridDiagnostics.shared.observed(next, scope: scope) }
        var nextSpeeds = speeds.filter { next.byID[$0.key]?.occupiesSlot == true }
        for id in samples {
            guard let speed = next.byID[id]?.item.activity.speed else { continue }
            nextSpeeds[id] = Array(((nextSpeeds[id] ?? []) + [speed]).suffix(32))
        }
        if speeds != nextSpeeds { speeds = nextSpeeds }
        board = next
        if !loaded { loaded = true }
        filter(query, force: true)
    }

    func filter(_ next: CloudQuery, force: Bool = false) {
        guard force || next != query else { return }
        searchTask?.cancel()
        let token = UUID()
        queryRevision = token
        if query != next { query = next }
        if next == CloudQuery() {
            publish(board.all)
            return
        }
        if !filtering { filtering = true }
        let snapshot = board
        searchTask = Task { [weak self, projector] in
            if !next.text.isEmpty && !force {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            let result = await projector.rows(in: snapshot, matching: next)
            guard let self, !Task.isCancelled, self.visible, token == self.queryRevision else { return }
            self.publish(result)
        }
    }

    private func publish(_ result: CloudRows) {
        rows = result
        if filtering { filtering = false }
        var newSelection = selection
        newSelection.reconcile(rows: result, jobs: board.byID)
        if selection != newSelection { selection = newSelection }
    }

    func pick(_ id: String, reveal: Bool = false) {
        guard let job = board.byID[id] else { return }
        if filtering || rows.offsets[id] == nil { filter(.init(), force: true) }
        var next = selection
        next.pick(job)
        if next != selection { selection = next }
        if reveal { self.reveal = Reveal(id: id) }
    }

    func step(_ delta: Int) {
        guard !filtering, let id = rows.stepped(selection.id, by: delta) else { return }
        pick(id, reveal: true)
    }

    func pickFile(_ id: String) {
        guard let file = selected?.fileIndex[id], !file.infected, selection.fileID != id else { return }
        selection.fileID = id
    }

    func panel(_ next: CloudPanel) {
        if selection.panel != next { selection.panel = next }
    }

    func show(_ message: String?) {
        if notice != message { notice = message }
    }
}

extension CloudProjector {
    func updated(_ board: CloudBoard, replacements: [String: LibraryCloudItem], extras: CloudExtras,
                 profile: CloudProfileIndex) -> CloudBoard {
        let items = board.jobs.compactMap { job in
            job.item.activity.inQueue ? nil : replacements[job.id] ?? job.item
        }
        return CloudBoard(items: items, extras: extras, failures: board.failures,
                          profile: profile, now: Date(), previous: board)
    }
}
