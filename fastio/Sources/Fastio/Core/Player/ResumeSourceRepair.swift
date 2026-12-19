import Foundation

@MainActor
struct ResumeSourceRepair {
    let entry: WatchHistoryEntry
    let item: MediaItem
    let video: Video?
    let originalVideoID: String?
    let startOver: Bool
    let addon: InstalledAddon
    let nextEpisode: NextEpisodePlan?
    let scope: PlaybackSourceAttempt.Scope
    let timeline: PlaybackTimeline?

    var position: Double { startOver || !entry.positionSeconds.isFinite ? 0 : max(0, entry.positionSeconds) }
    var canRetry: Bool {
        PlaybackSourceAttempt.Scope.current == scope && Settings.shared.addons.contains {
            $0.enabled && $0.id == addon.id && $0.manifestURL == addon.manifestURL
        }
    }

    func freshSource(replacing failed: Stream) async -> Stream? {
        guard canRetry, let client = addon.makeClient() else { return nil }
        let target = video?.id ?? entry.itemID
        let response = try? await client.streams(type: entry.mediaType, id: target, forceRefresh: true)
        guard !Task.isCancelled, canRetry, let candidates = response?.streams else { return nil }
        return Self.replacement(for: failed, in: candidates, addon: addon, selection: Settings.shared.streamSelection) {
            RejectedPlaybackSources.shared.excludes($0, scope: scope)
        }
    }

    static func replacement(for failed: Stream, in streams: [Stream], addon: InstalledAddon,
                            selection: StreamSelectionSettings, rejected: (Stream) -> Bool) -> Stream? {
        // The action retries an actual new playable URL. A repeated original
        // URL, even with a renamed label or different headers, requires a click.
        func transportURL(_ raw: String?) -> String? {
            guard let raw, var url = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
            url.fragment = nil
            url.scheme = url.scheme?.lowercased()
            url.host = url.host?.lowercased()
            if (url.scheme == "https" && url.port == 443) || (url.scheme == "http" && url.port == 80) { url.port = nil }
            return url.string
        }
        let old = transportURL(failed.url)
        let eligible = streams.enumerated().compactMap { index, stream -> ScoredStream? in
            guard let raw = stream.url?.trimmingCharacters(in: .whitespacesAndNewlines), transportURL(raw) != old,
                  let url = URL(string: raw), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                  url.host != nil, stream.availability.canStartAutomatically, !rejected(stream) else { return nil }
            let row = ScoredStream(stream: stream, addonName: addon.name, addonLogo: addon.manifest?.logo,
                                   addonBase: addon.manifestURL, addonID: addon.id, sourceOrder: index)
            return selection.includesForAutoplay(row) ? row : nil
        }
        let original = StreamSourceFingerprint(stream: failed)
        let ranked: [ScoredStream]
        if selection.autoplayMode == .manual { ranked = selection.sorted(eligible) }
        else { ranked = StreamSelectionProjection.autoplayCandidates(eligible, selection: selection) }
        let sameRelease = ranked.filter { row in
            let stream = row.stream
            if let hash = failed.infoHash, !hash.isEmpty, let other = stream.infoHash, !other.isEmpty {
                guard other.lowercased() == hash.lowercased(), stream.fileIdx == failed.fileIdx else { return false }
                if failed.fileIdx != nil { return true }
                let originalFile = failed.behaviorHints?.filename
                return originalFile?.isEmpty == false && stream.behaviorHints?.filename == originalFile
            }
            let filename = failed.behaviorHints?.filename?.trimmingCharacters(in: .whitespacesAndNewlines)
            // An addon's generic display name or a shared binge group cannot
            // identify an individual release. Require a filename or release title.
            guard filename?.isEmpty == false || (failed.title?.isEmpty == false && original.sizeBytes != nil) else { return false }
            return original.matches(StreamSourceFingerprint(stream: stream))
        }
        if let match = sameRelease.first { return match.stream }
        guard selection.autoplayMode != .manual, selection.retriesStartup, selection.maximumAttempts >= 2 else { return nil }
        return ranked.first?.stream
    }

    func start(_ stream: Stream, mintedAt: Date?, repairUsed: Bool, player: PlayerBridge) {
        guard canRetry else { return }
        let source = PlayerBridge.PlaybackSource(addonBase: addon.manifestURL, type: entry.mediaType,
            id: entry.itemID, season: entry.season, episode: entry.episode, matchToken: nil,
            matchName: stream.behaviorHints?.filename ?? stream.name, infoHash: stream.infoHash,
            fileIdx: stream.fileIdx, sizeBytes: stream.exactSizeBytes, originalVideoID: originalVideoID, providerID: addon.id.uuidString,
            nextEpisode: nextEpisode, durationSeconds: entry.durationSeconds > 0 ? entry.durationSeconds : nil)
        let attempt = ResumeRepairAttempt(context: self, stream: stream, mintedAt: mintedAt, repairUsed: repairUsed)
        player.play(stream: stream, title: entry.title, source: source, itemID: entry.itemID,
                    mediaType: MediaType(rawValue: entry.mediaType), poster: entry.poster,
                    season: entry.season, episode: entry.episode, videoID: originalVideoID,
                    startFromBeginning: startOver, resumeOverride: !startOver, replacementPosition: position,
                    timeline: timeline, resumeRepair: attempt, onSourceConfirmed: { confirmed in
                        guard canRetry, let profile = scope.profile else { return }
                        let row = ScoredStream(stream: confirmed, addonName: addon.name, addonLogo: addon.manifest?.logo,
                                               addonBase: addon.manifestURL, addonID: addon.id)
                        Task { await StreamSourceMemory.shared.remember(row, item: item, video: video, profileID: profile,
                                linkMintedAt: mintedAt, hasOriginalVideoID: originalVideoID != nil) }
                    })
    }
}

struct ResumeRepairAttempt: Identifiable {
    let id = UUID()
    let context: ResumeSourceRepair
    let stream: Stream
    let mintedAt: Date?
    let repairUsed: Bool
}
