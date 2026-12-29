import Foundation
import AppKit
import Combine

/// Offline queue. Files run in order. Large, validated representations can use
/// four bounded ranges; playback has priority over these transfers. Files live in `~/Movies/Fastio`.
@MainActor
final class DownloadManager: ObservableObject {
    static let shared = DownloadManager(profileScoped: true,
        rootURL: StoreLocation.overrideDirectory?.appendingPathComponent("downloads")
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/Fastio"))

    @Published private(set) var items: [DownloadItem] = []
    @Published private(set) var activeID: UUID?
    @Published private(set) var bytesPerSecond: Double = 0

    private(set) var rootURL: URL
    private let baseRootURL: URL

    private var deletedTransferURL: URL?
    private var transferID: UUID?
    private var retryTask: Task<Void, Never>?
    private let slotDirectory: URL
    private let parallelOverride: Bool?
    private let segmentMinimum: Int64
    private var runner: Task<Void, Never>?
    private var playbackCancellable: AnyCancellable?
    /// Items this manager paused because a playback session started. Items the
    /// user paused are never resumed automatically.
    private var autoPaused: Set<UUID> = []
    /// Items whose oversized `.part` was already moved aside, so the restart
    /// happens once and a stubborn mismatch still fails instead of looping.
    private var oversizeRestarts: Set<UUID> = []
    private var lastSave = -TimeInterval.infinity
    private var progressGate = DownloadProgressGate()
    private var lastSample: (time: TimeInterval, bytes: Int64)?
    private var file: URL
    private let baseFile: URL
    private var profileGeneration: UInt64 = 0
    private var profileCancellable: AnyCancellable?
    private(set) var profileID: UUID?
    @Published private(set) var playbackError: String?
    private let configuration: URLSessionConfiguration
    private let mintOverride: (@MainActor (UUID, Bool) async throws -> URL)?

    init(
        configuration: URLSessionConfiguration = .default,
        profileScoped: Bool = false,
        allowParallel: Bool? = nil, minimumSegmentedBytes: Int64 = ParallelFileTransfer.minimumBytes,
        mintOverride: (@MainActor (UUID, Bool) async throws -> URL)? = nil,
        rootURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Movies/Fastio", isDirectory: true),
        file: URL = StoreLocation.directory.appendingPathComponent("downloads.json")
    ) {
        self.slotDirectory = profileScoped ? MediaConnectionSlot.sharedDirectory : file.deletingLastPathComponent().appendingPathComponent("media-transfer-slots")
        self.parallelOverride = allowParallel ?? (profileScoped ? nil : false)
        self.segmentMinimum = minimumSegmentedBytes
        self.configuration = configuration
        self.mintOverride = mintOverride
        self.rootURL = rootURL
        self.baseRootURL = rootURL
        self.file = file
        self.baseFile = file
        if profileScoped {
            selectProfile(Settings.shared.activeProfileID, migrateLegacy: true)
            profileCancellable = Settings.shared.$activeProfileID.dropFirst().sink { [weak self] id in
                // Published sends before Settings finishes loading the new profile.
                Task { @MainActor in
                    guard Settings.shared.activeProfileID == id else { return }
                    if self?.profileID != id { self?.selectProfile(id) }
                }
            }
        } else {
            load()
        }
        playbackCancellable = PlayerBridge.shared.$isRunning
            .removeDuplicates()
            .sink { [weak self] running in
                Task { @MainActor in self?.playbackActivityChanged(running) }
            }
        if PlayerBridge.shared.isRunning { pauseAllForPlayback() }
        pump()
    }

    private func synchronizeProfile() {
        if profileCancellable != nil, profileID != Settings.shared.activeProfileID {
            selectProfile(Settings.shared.activeProfileID)
        }
    }

    // MARK: Public actions

    /// Resumes anything left queued from a previous launch.
    func resumeQueue() { pump() }

    func enqueue(title: String, subtitle: String?, poster: String?, url: URL?,
                 requestHeaders: [String: String] = [:],
                 infoHash: String? = nil, fileIdx: Int? = nil, sizeBytes: Int64? = nil,
                 itemID: String? = nil, mediaType: String? = nil,
                 season: Int? = nil, episode: Int? = nil, startPaused: Bool = false) {
        synchronizeProfile()
        let hash = infoHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let url {
            guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        } else if hash?.isEmpty != false {
            return
        }
        try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        var item = DownloadItem(
            title: DownloadFormat.sanitized(title),
            subtitle: subtitle,
            poster: poster,
            sourceURL: url?.absoluteString ?? "",
            requestHeaders: requestHeaders,
            itemID: itemID,
            mediaType: mediaType,
            season: season,
            episode: episode,
            fileName: uniqueFileName(
                title: title, season: season, episode: episode,
                url: url, infoHash: hash
            ),
            infoHash: hash?.isEmpty == true ? nil : hash,
            fileIdx: fileIdx,
            sizeBytes: sizeBytes
        )
        if let index = items.firstIndex(where: { Self.isDuplicate($0, item) }) {
            refreshDirectDownload(at: index, with: item, startPaused: startPaused)
            return
        }
        // A reviewed paused addition must never pass through the runnable
        // queue, including the first persistence snapshot before relaunch.
        if startPaused { item.state = .paused }
        items.append(item)
        save()
        if !startPaused { pump() }
    }

    /// Persist a pack once and leave link minting to the active queue item.
    @discardableResult
    func enqueueCloudFiles(_ torrent: DebridTorrent, selectedIDs: Set<Int>, account: String) -> Int {
        guard let hash = torrent.hash?.lowercased(), !hash.isEmpty, !torrent.id.isEmpty else { return 0 }
        let files = torrent.downloadableVideos.map { file in
            LibraryCloudFile(providerID: String(file.id), name: file.shortName ?? file.name, size: file.sizeBytes,
                             mime: nil, path: file.name)
        }
        let cloud = LibraryCloudItem(kind: .torrent, providerID: torrent.id, name: torrent.name, status: torrent.status.rawValue,
                                     ready: true, files: files, hash: hash)
        let selected = Set(files.filter { file in file.providerID.flatMap(Int.init).map(selectedIDs.contains) == true }.map(\.id))
        return enqueueLibraryFiles(cloud, selected: selected, account: account)
    }

    /// Cloud jobs keep stable provider IDs. Each active job obtains its own current URL.
    @discardableResult
    func enqueueLibraryFiles(_ cloud: LibraryCloudItem, selected: Set<String>, account: String,
                             episodeCopy: EpisodeAutomationCopy? = nil) -> Int {
        synchronizeProfile()
        guard !account.isEmpty else { return 0 }
        var added = 0
        for file in cloud.downloadable where selected.contains(file.id) {
            guard let locator = cloud.locator(for: file) else { continue }
            let legacyFile = cloud.kind == .torrent ? Int(locator.file) : nil
            let exists = items.contains { item in
                if item.cloudAccount == nil, let hash = cloud.hash, let index = legacyFile,
                   item.infoHash == hash, item.fileIdx == index { return true }
                guard item.cloudAccount == account else { return false }
                if item.cloudFile == locator { return true }
                return legacyFile != nil && item.fileID == legacyFile && item.torrentID == cloud.providerID && item.cloudFile == nil
            }
            guard !exists else { continue }
            let path = URL(fileURLWithPath: file.name)
            let title = path.deletingPathExtension().lastPathComponent
            let filename = uniqueFileName(title: title, season: nil, episode: nil, url: path, infoHash: cloud.hash)
            var item = DownloadItem(title: title, subtitle: cloud.name, fileName: filename, infoHash: cloud.hash,
                                    fileIdx: legacyFile, sizeBytes: file.size, torrentID: legacyFile == nil ? nil : cloud.providerID, fileID: legacyFile)
            item.cloudFile = locator
            item.cloudAccount = account
            if let episodeCopy, !episodeCopy.applyMetadata(to: &item, downloads: items) { continue }
            items.append(item)
            added += 1
        }
        if added > 0 { save(); pump() }
        return added
    }

    /// Reselecting a stranded direct source repairs the existing queue row.
    /// A different URL may be a different encode: never append its bytes to
    /// an unverifiable partial, even when title and episode match.
    private func refreshDirectDownload(at index: Int, with candidate: DownloadItem, startPaused: Bool) {
        let existing = items[index]
        guard !existing.canResolveAgain, !candidate.canResolveAgain,
              existing.state == .paused || existing.state == .failed,
              activeID != existing.id, directURL(candidate) != nil else { return }
        let changedLength = candidate.sizeBytes.map { next in
            next > 0 && (existing.bytesTotal ?? existing.sizeBytes).map { $0 > 0 && $0 != next } == true
        } ?? false
        if existing.sourceIdentity == nil || existing.sourceIdentity != candidate.sourceIdentity || changedLength {
            do {
                for url in [partURL(existing), fileURL(existing), ParallelFileTransfer.folder(partURL(existing)),
                            partURL(existing).appendingPathExtension("etag")] where FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
            } catch {
                items[index].error = "Could not restart this download. Check the file in Finder and try again."
                save()
                return
            }
            items[index].bytesReceived = 0
            items[index].bytesTotal = nil
        }
        items[index].sourceURL = candidate.sourceURL
        items[index].sourceIdentity = candidate.sourceIdentity
        items[index].requestHeaders = candidate.requestHeaders
        items[index].sizeBytes = candidate.sizeBytes
        items[index].subtitle = candidate.subtitle
        oversizeRestarts.remove(existing.id)
        if startPaused {
            autoPaused.remove(existing.id)
            items[index].state = .paused
            items[index].error = nil
            items[index].updatedAt = Date()
            save()
            return
        }
        resume(existing.id)
    }

    /// A second enqueue of the same torrent, or of the same episode, while the
    /// first is still queued would fetch the same bytes twice and spend the
    /// provider budget twice.
    static func isDuplicate(_ existing: DownloadItem, _ candidate: DownloadItem) -> Bool {
        guard existing.state != .completed else { return false }
        if let hash = candidate.infoHash, !hash.isEmpty {
            guard existing.infoHash == hash else { return false }
            if let a = existing.fileIdx, let b = candidate.fileIdx { return a == b }
            if candidate.episode != nil || existing.episode != nil {
                return existing.itemID == candidate.itemID && existing.season == candidate.season && existing.episode == candidate.episode
            }
            return existing.fileIdx == candidate.fileIdx
        }
        guard let itemID = candidate.itemID, !itemID.isEmpty else { return false }
        return existing.itemID == itemID
            && existing.mediaType == candidate.mediaType
            && existing.season == candidate.season
            && existing.episode == candidate.episode
    }

    func pause(_ id: UUID) {
        synchronizeProfile()
        autoPaused.remove(id)
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        guard items[index].state == .downloading || items[index].state == .queued else { return }
        items[index].state = .paused
        items[index].bytesReceived = fileSize(items[index])
        items[index].updatedAt = Date()
        save()
        if activeID == id { runner?.cancel() }
    }

    func resume(_ id: UUID) {
        synchronizeProfile()
        autoPaused.remove(id)
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        guard items[index].state == .paused || items[index].state == .failed else { return }
        guard items[index].canResolveAgain || directURL(items[index]) != nil else {
            items[index].state = .failed
            items[index].error = "The original link is gone. Choose this stream again to download it."
            items[index].updatedAt = Date()
            save()
            return
        }
        items[index].state = .queued
        items[index].error = nil
        items[index].bytesReceived = fileSize(items[index])
        items[index].updatedAt = Date()
        save()
        pump()
    }

    /// Explicitly discard an unverifiable partial before retrying the source.
    func restart(_ id: UUID) {
        synchronizeProfile()
        guard let index = items.firstIndex(where: { $0.id == id }),
              items[index].state == .failed || items[index].state == .paused,
              activeID != id else { return }
        do {
            for url in [partURL(items[index]), fileURL(items[index]), ParallelFileTransfer.folder(partURL(items[index])), partURL(items[index]).appendingPathExtension("etag")] where FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            items[index].bytesReceived = 0
            items[index].bytesTotal = nil
            oversizeRestarts.remove(id)
            resume(id)
        } catch {
            items[index].error = "Could not remove the partial file. Check it in Finder and try again."
            save()
        }
    }

    func delete(_ id: UUID) {
        synchronizeProfile()
        autoPaused.remove(id)
        oversizeRestarts.remove(id)
        let item = items.first(where: { $0.id == id })
        items.removeAll { $0.id == id }
        if let item {
            if activeID == id {
                deletedTransferURL = fileURL(item)
                runner?.cancel()
            } else {
                removeTransferFiles(at: fileURL(item))
            }
        }
        save()
    }

    /// Local-first lookup for catalog/Continue Watching owners. No network or player mutation.
    func playableDownload(itemID: String, mediaType: String, season: Int? = nil, episode: Int? = nil) -> DownloadItem? {
        synchronizeProfile()
        return items.first {
            $0.itemID == itemID && $0.mediaType == mediaType && $0.season == season && $0.episode == episode
                && (try? OfflinePlaybackCoordinator.localFile($0, rootURL: rootURL)) != nil
        }
    }

    func play(_ id: UUID, startFromBeginning: Bool = false) {
        synchronizeProfile()
        guard let item = items.first(where: { $0.id == id }) else { return }
        do {
            try OfflinePlaybackCoordinator.shared.play(item, rootURL: rootURL,
                startFromBeginning: startFromBeginning)
            playbackError = nil
        } catch {
            playbackError = error.localizedDescription
            if item.state == .completed {
                invalidateCompletedFile(id)
            }
        }
    }

    func dismissPlaybackError() { playbackError = nil }

    private func invalidateCompletedFile(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }),
              (try? OfflinePlaybackCoordinator.localFile(items[index], rootURL: rootURL)) == nil else { return }
        items[index].state = .failed
        items[index].error = "The saved file is missing or incomplete. Choose a source to download it again."
        items[index].updatedAt = Date()
        save()
    }

    /// Switching profiles cancels the old transfer before loading the new queue.
    /// The old runner retains its slot until its cancellation has settled.
    func selectProfile(_ id: UUID?, migrateLegacy: Bool = false) {
        profileGeneration &+= 1
        retryTask?.cancel()
        retryTask = nil
        for index in items.indices where items[index].state == .downloading || items[index].state == .queued {
            items[index].state = .paused
        }
        if !items.isEmpty { save() }
        runner?.cancel()
        autoPaused.removeAll()
        oversizeRestarts.removeAll()
        playbackError = nil
        profileID = id
        rootURL = baseRootURL.appendingPathComponent("profiles", isDirectory: true)
            .appendingPathComponent(id?.uuidString ?? "guest", isDirectory: true)
        file = baseFile.deletingLastPathComponent().appendingPathComponent(
            "downloads-\(id?.uuidString ?? "guest").json")
        if migrateLegacy, !FileManager.default.fileExists(atPath: file.path),
           FileManager.default.fileExists(atPath: baseFile.path) {
            // A single move assigns the legacy queue to exactly one profile.
            do {
                try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: baseFile, to: file)
                for item in Self.readItems(from: file) where Self.isSafeFileName(item.fileName) {
                    for name in [item.fileName, item.fileName + ".part", item.fileName + ".part.ranges", item.fileName + ".part.etag"] {
                        let source = baseRootURL.appendingPathComponent(name)
                        let target = rootURL.appendingPathComponent(name)
                        if FileManager.default.fileExists(atPath: source.path),
                           !FileManager.default.fileExists(atPath: target.path) {
                            try FileManager.default.moveItem(at: source, to: target)
                        }
                    }
                }
            } catch {
                playbackError = "Some legacy downloads could not be moved into this profile's folder. Their original files are still on this Mac."
            }
        }
        load()
    }

    func reveal(_ id: UUID) {
        synchronizeProfile()
        guard let item = items.first(where: { $0.id == id }) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([item.state == .completed ? fileURL(item) : partURL(item)])
    }

    func revealFolder() {
        try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        NSWorkspace.shared.open(rootURL)
    }

    var storageRequest: DownloadStorageRequest {
        DownloadStorageRequest(folder: rootURL, files: items.map(DownloadStorageRequest.File.init))
    }

    // MARK: Queue

    private func pump() {
        synchronizeProfile()
        guard !PlayerBridge.shared.isRunning else { return }
        guard activeID == nil, runner == nil else { return }
        guard let item = EpisodeAutomationQueue.nextQueued(in: items) else { return }
        let remaining = MediaCooldown.remaining(in: slotDirectory, key: "download-queue")
        if remaining > 0 {
            if retryTask == nil {
                retryTask = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(min(remaining, 3600))) } catch { return }
                    self?.retryTask = nil
                    self?.pump()
                }
            }
            return
        }
        begin(item)
    }

    // MARK: Playback

    /// A download must not compete with streaming playback for bandwidth.
    /// Pause whatever is running and remember it so it can start again.
    private func playbackActivityChanged(_ running: Bool) {
        if running {
            pauseAllForPlayback()
        } else {
            endPlaybackPause()
            pump()
        }
    }

    private func pauseAllForPlayback() {
        var changed = false
        for index in items.indices where items[index].state == .downloading {
            let id = items[index].id
            items[index].state = .paused
            items[index].bytesReceived = fileSize(items[index])
            items[index].updatedAt = Date()
            autoPaused.insert(id)
            changed = true
            if activeID == id { runner?.cancel() }
        }
        if changed { save() }
    }

    private func endPlaybackPause() {
        guard !autoPaused.isEmpty else { return }
        let ids = autoPaused
        autoPaused.removeAll()
        for index in items.indices where ids.contains(items[index].id) && items[index].state == .paused {
            items[index].state = .queued
            items[index].updatedAt = Date()
        }
        save()
    }

    private func begin(_ item: DownloadItem) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        guard directURL(item) != nil || item.canResolveAgain else {
            items[index].state = .failed
            items[index].error = "The original link was not kept across restarts. Choose this stream again."
            save()
            pump()
            return
        }
        activeID = item.id
        bytesPerSecond = 0
        progressGate = DownloadProgressGate()
        lastSample = nil
        items[index].state = .downloading
        items[index].error = nil
        items[index].updatedAt = Date()
        save()
        let generation = profileGeneration
        runner = Task { @MainActor [weak self] in
            guard let self else { return }
            var reminted = false
            while true {
                let url: URL
                do {
                    try Task.checkCancellation()
                    if item.canResolveAgain {
                        if let mintOverride = self.mintOverride {
                            url = try await mintOverride(item.id, !reminted)
                        } else {
                            url = try await self.mintLink(id: item.id, useCache: !reminted)
                        }
                    } else if let direct = self.directURL(item) {
                        url = direct
                    } else {
                        throw DownloadError.message("This stream has no download URL.")
                    }
                } catch is CancellationError {
                    guard generation == self.profileGeneration else { self.finishRun(); return }
                    self.stopped(id: item.id)
                    return
                } catch {
                    guard generation == self.profileGeneration else { self.finishRun(); return }
                    self.failed(id: item.id, message: error.localizedDescription)
                    return
                }
                do {
                    guard generation == self.profileGeneration else { self.finishRun(); return }
                    try Task.checkCancellation()
                    guard let index = self.items.firstIndex(where: { $0.id == item.id }) else {
                        self.finishRun()
                        return
                    }
                    guard self.items[index].state == .downloading else {
                        self.stopped(id: item.id)
                        return
                    }
                    let offset = self.fileSize(self.items[index])
                    if self.items[index].bytesReceived != offset { self.items[index].bytesReceived = offset }
                    let destination = self.partURL(self.items[index])
                    let transferID = UUID()
                    self.transferID = transferID
                    let needsCapability = (item.sizeBytes == nil && item.bytesTotal == nil) || max(item.sizeBytes ?? 0, item.bytesTotal ?? 0) >= self.segmentMinimum
                        || FileManager.default.fileExists(atPath: ParallelFileTransfer.folder(destination).path)
                    let allowParallel: Bool
                    if let forced = self.parallelOverride { allowParallel = forced }
                    else if needsCapability { allowParallel = await NvpDaemonClient.shared.sharesTransferSlots(self.slotDirectory) }
                    else { allowParallel = false }
                    try Task.checkCancellation()
                    let total = try await ParallelFileTransfer.run(url: url, destination: destination,
                        expectedSize: item.sizeBytes ?? item.bytesTotal, headers: item.requestHeaders, configuration: self.configuration,
                        slots: self.slotDirectory, allowParallel: allowParallel, minimum: self.segmentMinimum) { [weak self] received, total in
                            guard let self, generation == self.profileGeneration, self.transferID == transferID else { return }
                            self.handleProgress(id: item.id, received: received, total: total)
                        }
                    guard generation == self.profileGeneration else { self.finishRun(); return }
                    try Task.checkCancellation()
                    guard let live = self.items.firstIndex(where: { $0.id == item.id }),
                          self.items[live].state == .downloading else { self.stopped(id: item.id); return }
                    self.items[live].bytesTotal = total
                    self.complete(id: item.id)
                    return
                } catch is CancellationError {
                    guard generation == self.profileGeneration else { self.finishRun(); return }
                    self.stopped(id: item.id)
                    return
                } catch let error as DownloadError where error.retryAfter != nil {
                    guard generation == self.profileGeneration else { self.finishRun(); return }
                    if Task.isCancelled { self.stopped(id: item.id); return }
                    let delay = error.retryAfter ?? 300
                    MediaCooldown.record(in: self.slotDirectory, key: "download-queue", seconds: delay)
                    if let i = self.items.firstIndex(where: { $0.id == item.id }) {
                        self.items[i].state = .queued
                        self.items[i].bytesReceived = self.fileSize(self.items[i])
                        self.items[i].error = "Server asked to wait. Retrying after " + Date().addingTimeInterval(delay).formatted()
                        self.save()
                    }
                    self.finishRun()
                    return
                } catch let error as DownloadError where error.isExpiredLink && !reminted && item.canResolveAgain {
                    // One fresh mint per attempt; a second expiry fails so a
                    // dead provider cannot loop forever.
                    guard generation == self.profileGeneration else { self.finishRun(); return }
                    if Task.isCancelled { self.stopped(id: item.id); return }
                    reminted = true
                    self.transferID = nil
                    continue
                } catch {
                    guard generation == self.profileGeneration else { self.finishRun(); return }
                    self.failed(id: item.id, message: error.localizedDescription)
                    return
                }
            }
        }
    }

    /// Mints a fresh debrid link the same way playback does, reusing the
    /// provider torrent/file ids so a retry does not re-add the magnet.
    private func mintLink(id: UUID, useCache: Bool) async throws -> URL {
        guard let index = items.firstIndex(where: { $0.id == id }) else {
            throw DownloadError.message("The download was removed.")
        }
        let item = items[index]
        try Task.checkCancellation()
        if let ref = item.cloudFile {
            let key = Settings.shared.debrid.apiKey(for: ref.kind.provider.rawValue)
            guard let account = item.cloudAccount, DownloadItem.identity(for: key) == account else {
                throw DownloadError.message("Reconnect the account that owns this cloud file.")
            }
            let url = try await CloudLibraryClient().resolve(ref, key: key, refresh: !useCache)
            try Task.checkCancellation()
            guard Settings.shared.debrid.apiKey(for: ref.kind.provider.rawValue) == key else {
                throw DownloadError.message("The cloud account changed.")
            }
            return url
        }
        guard let hash = item.infoHash, !hash.isEmpty else {
            throw DownloadError.message("This stream has no debrid hash.")
        }
        if let account = item.cloudAccount {
            let key = Settings.shared.debrid.torboxAPIKey
            guard !key.isEmpty, DownloadItem.identity(for: key) == account,
                  let torrentID = item.torrentID, let fileID = item.fileID else {
                throw DownloadError.message("Reconnect the TorBox account that owns this download.")
            }
            return try await TorBoxClient(apiKey: key).requestDownloadURL(torrentID: torrentID,
                fileID: fileID, failedHost: nil, forceRefresh: !useCache)
        }
        guard let provider = Settings.shared.makeDebridProvider() else {
            throw DownloadError.message("Add a debrid key in Settings to download torrent streams.")
        }
        let account = (provider as? TorBoxClient)?.cacheAccount
        let key = DebridResolveKey.make(
            hash: hash, fileIdx: item.fileIdx,
            season: item.season, episode: item.episode, account: account
        )
        if useCache, let entry = await DebridLinkCache.shared.entry(for: key),
           Date().timeIntervalSince(entry.mintedAt) < DebridLinkCache.linkLifetime,
           let url = URL(string: entry.url) {
            try Task.checkCancellation()
            if let live = items.firstIndex(where: { $0.id == id }) {
                items[live].mintedAccount = account
                items[live].torrentID = entry.torrentID
                items[live].fileID = entry.fileID
                save()
            }
            return url
        }
        var torrentID = item.mintedAccount == account ? item.torrentID : nil
        var fileID = item.mintedAccount == account ? item.fileID : nil
        if torrentID == nil, let cached = await DebridLinkCache.shared.entry(for: key) {
            torrentID = cached.torrentID
            if fileID == nil { fileID = cached.fileID }
        }
        if torrentID == nil {
            guard try await provider.checkCached(hash: hash) else {
                throw DownloadError.message(
                    "This torrent isn't cached on \(provider.displayName) yet; pick a cached stream."
                )
            }
            try Task.checkCancellation()
            var torrent = try await provider.addMagnet(
                "magnet:?xt=urn:btih:\(hash)&dn=\(item.title)", name: item.title
            )
            guard !torrent.id.isEmpty else {
                throw DownloadError.message("The debrid provider returned no torrent id.")
            }
            try Task.checkCancellation()
            if torrent.files.isEmpty, let fetched = try await provider.torrent(torrentID: torrent.id) {
                torrent = fetched
            }
            guard !torrent.files.isEmpty else {
                throw DownloadError.message("The debrid torrent has no file list yet.")
            }
            torrentID = torrent.id
            fileID = DebridFilePicker.select(
                files: torrent.files, fileIdx: item.fileIdx,
                season: item.season, episode: item.episode
            )?.id
        }
        guard let torrentID else {
            throw DownloadError.message("The debrid provider returned no torrent id.")
        }
        try Task.checkCancellation()
        let url = try await provider.requestDownloadURL(torrentID: torrentID, fileID: fileID)
        try Task.checkCancellation()
        await DebridLinkCache.shared.store(
            DebridLinkEntry(
                torrentID: torrentID, fileID: fileID,
                url: url.absoluteString, mintedAt: Date(),
                playbackKey: "download:\(id.uuidString)"
            ),
            for: key
        )
        try Task.checkCancellation()
        if let index = items.firstIndex(where: { $0.id == id }) {
            items[index].mintedAccount = account
            items[index].torrentID = torrentID
            items[index].fileID = fileID
            save()
        }
        return url
    }

    // MARK: Progress and completion

    private func handleProgress(id: UUID, received: Int64, total: Int64?) {
        let now = ProcessInfo.processInfo.systemUptime
        guard activeID == id, let index = items.firstIndex(where: { $0.id == id }),
              items[index].state == .downloading,
              progressGate.admit(received: received, total: total, at: now) else { return }
        if let lastSample {
            let elapsed = now - lastSample.time
            if elapsed >= 1 {
                let rate = max(0, Double(received - lastSample.bytes) / elapsed)
                if bytesPerSecond != rate { bytesPerSecond = rate }
            }
        }
        lastSample = (now, received)
        var item = items[index]
        if item.bytesReceived != received || item.bytesTotal != total {
            item.bytesReceived = received
            item.bytesTotal = total
            items[index] = item
        }
        if now - lastSave >= 3 { save() }
    }

    private func complete(id: UUID) {
        defer { finishRun() }
        guard let index = items.firstIndex(where: { $0.id == id }) else {
            return
        }
        let part = partURL(items[index])
        let size = size(of: part)
        let expected = items[index].bytesTotal ?? items[index].sizeBytes
        guard let expected, expected > 0 else {
            items[index].state = .failed
            items[index].bytesReceived = size
            items[index].error = "The server did not report a size, so the download could not be verified."
            items[index].updatedAt = Date()
            save()
            return
        }
        if size > expected {
            guard !oversizeRestarts.contains(id) else {
                items[index].state = .failed
                items[index].bytesReceived = size
                items[index].bytesTotal = expected
                items[index].error = "The downloaded file does not match the server's size."
                items[index].updatedAt = Date()
                save()
                return
            }
            // Longer than the server's total: a bad resume or a file that
            // changed upstream. It can never verify, so keep it aside and
            // restart from zero once rather than stranding the item.
            oversizeRestarts.insert(id)
            UnreadableFile.preserve(part, error: DownloadOversizeError(size: size, expected: expected))
            items[index].state = .queued
            items[index].bytesReceived = 0
            items[index].bytesTotal = expected
            items[index].error = nil
            items[index].updatedAt = Date()
            save()
            return
        }
        guard size == expected else {
            items[index].state = .failed
            items[index].bytesReceived = size
            items[index].bytesTotal = expected
            items[index].error = "The download stopped early. Resume to continue from the last byte."
            items[index].updatedAt = Date()
            save()
            return
        }
        let final = fileURL(items[index])
        do {
            let manager = FileManager.default
            if manager.fileExists(atPath: final.path) {
                try manager.removeItem(at: final)
            }
            try manager.moveItem(at: part, to: final)
        } catch {
            items[index].state = .failed
            items[index].bytesReceived = size
            items[index].error = "Could not finish the file: \(error.localizedDescription)"
            items[index].updatedAt = Date()
            save()
            return
        }
        try? FileManager.default.removeItem(at: part.appendingPathExtension("etag"))
        oversizeRestarts.remove(id)
        items[index].state = .completed
        items[index].bytesReceived = size
        items[index].bytesTotal = expected
        items[index].error = nil
        items[index].updatedAt = Date()
        save()
    }

    private func stopped(id: UUID) {
        defer { finishRun() }
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].bytesReceived = fileSize(items[index])
        if items[index].state == .downloading { items[index].state = .paused }
        items[index].updatedAt = Date()
        save()
    }

    private func failed(id: UUID, message: String) {
        // A provider can report an ordinary transport error while a pause
        // or a rapid pause/resume is already draining the previous task.
        if Task.isCancelled || items.first(where: { $0.id == id })?.state != .downloading {
            stopped(id: id)
            return
        }
        defer { finishRun() }
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].state = .failed
        items[index].bytesReceived = fileSize(items[index])
        items[index].error = LogRedaction.redact(message)
        items[index].updatedAt = Date()
        save()
    }

    private func removeTransferFiles(at final: URL) {
        let part = final.appendingPathExtension("part")
        for url in [final, part, ParallelFileTransfer.folder(part), part.appendingPathExtension("etag")] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func finishRun() {
        if let deletedTransferURL {
            removeTransferFiles(at: deletedTransferURL)
            self.deletedTransferURL = nil
        }
        transferID = nil
        activeID = nil
        runner = nil
        bytesPerSecond = 0
        lastSample = nil
        pump()
    }

    // MARK: Files

    private static func isSafeFileName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    private func fileURL(_ item: DownloadItem) -> URL {
        rootURL.appendingPathComponent(item.fileName)
    }

    private func directURL(_ item: DownloadItem) -> URL? {
        URL(string: item.sourceURL).flatMap { url in
            ["http", "https"].contains(url.scheme?.lowercased() ?? "") ? url : nil
        }
    }

    /// In-progress bytes live in `<name>.part`; only a verified, complete file
    /// is renamed to the final name so Finder/QuickLook never show a truncated
    /// file as playable.
    private func partURL(_ item: DownloadItem) -> URL {
        rootURL.appendingPathComponent(item.fileName + ".part")
    }

    /// Bytes on disk for an item: partial file first, then the finished one.
    private func fileSize(_ item: DownloadItem) -> Int64 {
        DownloadStorageRequest.File(item).bytes(in: rootURL)
    }

    private func size(of url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func uniqueFileName(
        title: String, season: Int?, episode: Int?, url: URL?, infoHash: String?
    ) -> String {
        let rawExtension = url?.pathExtension.lowercased() ?? ""
        let fileExtension = rawExtension.isEmpty || rawExtension.count > 5 || rawExtension == "part"
            ? (infoHash == nil ? "mp4" : "mkv")
            : rawExtension
        var base = DownloadFormat.sanitized(title)
        if let season, let episode { base += String(format: " S%02dE%02d", season, episode) }
        var candidate = "\(base).\(fileExtension)"
        var index = 2
        while deletedTransferURL?.lastPathComponent == candidate || items.contains(where: { $0.fileName == candidate })
                || FileManager.default.fileExists(atPath: rootURL.appendingPathComponent(candidate).path)
                || FileManager.default.fileExists(atPath: rootURL.appendingPathComponent(candidate + ".part").path)
                || FileManager.default.fileExists(atPath: rootURL.appendingPathComponent(candidate + ".part.ranges").path)
                || FileManager.default.fileExists(atPath: rootURL.appendingPathComponent(candidate + ".part.etag").path) {
            candidate = "\(base) (\(index)).\(fileExtension)"
            index += 1
        }
        return candidate
    }

    // MARK: Persistence

    /// Reads the queue document. A corrupt file is moved aside so the next
    /// save cannot overwrite the only copy of the queue.
    static func readItems(from file: URL) -> [DownloadItem] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        do {
            return try JSONDecoder().decode([DownloadItem].self, from: data).filter { isSafeFileName($0.fileName) }
        } catch {
            UnreadableFile.preserve(file, error: error)
            return []
        }
    }

    private func load() {
        items = Self.readItems(from: file)
        var changed = false
        for index in items.indices {
            switch items[index].state {
            case .downloading, .queued:
                // Downloads never resume without the user pressing Resume.
                items[index].state = .paused
                items[index].error = "Paused — press Resume"
                changed = true
            default:
                break
            }
            if items[index].state == .completed,
               (try? OfflinePlaybackCoordinator.localFile(items[index], rootURL: rootURL)) == nil {
                items[index].state = .failed
                items[index].error = "The saved file is missing or incomplete. Choose a source to download it again."
                changed = true
            }
            let size = fileSize(items[index])
            if items[index].bytesReceived != size {
                items[index].bytesReceived = size
                changed = true
            }
        }
        if changed { save() }
    }

    private func save() {
        lastSave = ProcessInfo.processInfo.systemUptime
        let manager = FileManager.default
        try? manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(items) else { return }
        do {
            try data.write(to: file, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            // A failed queue write is not fatal; the in-memory queue stays live.
        }
    }
}

private struct DownloadOversizeError: LocalizedError {
    let size: Int64
    let expected: Int64

    var errorDescription: String? {
        "downloaded \(size) bytes for a \(expected)-byte file"
    }
}
