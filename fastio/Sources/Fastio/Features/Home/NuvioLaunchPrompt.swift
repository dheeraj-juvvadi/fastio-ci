// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// See fastio/Notices/NuvioDesktop. ResumePromptRepository.kt, NuvioFloatingPrompt.kt.
import Combine
import CryptoKit
import SwiftUI

/// The file contains a media identity only. The profile directory and the
/// account-specific file name keep a different user from consuming it.
struct NuvioResumeScope: Equatable, Hashable, Sendable {
    let profile: UUID
    private let account: String
    private let backend: String

    init?(profile: Profile?, confirmed: UUID?, auth: AuthState, historyReady: Bool) {
        guard historyReady, let profile, auth != .loading,
              !profile.isLocked || confirmed == profile.id else { return nil }
        if let owner = profile.remoteOwnerID, owner != auth.userId { return nil }
        self.profile = profile.id
        account = auth.userId ?? "offline"
        backend = profile.remoteOwnerBackend ?? ""
    }

    @MainActor static var current: Self? {
        let settings = Settings.shared
        return Self(profile: settings.activeProfile, confirmed: settings.sessionProfileID,
                    auth: AuthStore.shared.state, historyReady: settings.launchHistoryReady)
    }

    var name: String {
        let bytes = Data((profile.uuidString + "\0" + backend + "\0" + account).utf8)
        return "nuvio-resume-" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    var file: URL { ProfileLibraryStorage.file(name, profileID: profile) }
}

struct NuvioResumeHint: Equatable, Codable, Sendable {
    let itemID: String
    let type: MediaType
    let season: Int?
    let episode: Int?

    init?(itemID: String, type: MediaType, season: Int?, episode: Int?) {
        // Restrict opaque IDs to the catalog's identifier alphabet. A URL,
        // source name, stream query or file path is never a resume identity.
        guard (1...256).contains(itemID.utf8.count),
              itemID.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || [45, 46, 58, 95].contains($0) }),
              !itemID.lowercased().hasPrefix("http:"), !itemID.lowercased().hasPrefix("https:"),
              type != .channel, (season == nil) == (episode == nil),
              (season ?? 0) >= 0, (episode ?? 0) >= 0 else { return nil }
        self.itemID = itemID
        self.type = type
        self.season = season
        self.episode = episode
    }

    static func captured(scope: NuvioResumeScope?, playingScope: NuvioResumeScope?, playingProfile: UUID?,
                         enabled: Bool, running: Bool, identity: PlaybackIdentity?,
                         telemetry: PlaybackTelemetry?) -> Self? {
        guard enabled, running, let scope, scope == playingScope, scope.profile == playingProfile,
              let identity, let telemetry, telemetry.itemID == identity.itemID,
              telemetry.mediaType == identity.mediaType.rawValue,
              telemetry.season == identity.season, telemetry.episode == identity.episode,
              telemetry.position.isFinite, telemetry.position > 0 else { return nil }
        return Self(itemID: identity.itemID, type: identity.mediaType, season: identity.season, episode: identity.episode)
    }

    func resolve(in history: [WatchHistoryEntry], queue: [WatchHistoryEntry]) -> WatchHistoryEntry? {
        guard let match = history.first(where: { $0.itemID == itemID && $0.mediaType == type.rawValue &&
            $0.season == season && $0.episode == episode }) else { return nil }
        if !match.isEffectivelyCompleted && match.progress > 0 && match.progress < PlayerBridge.resumeProgressCeiling {
            return match
        }
        guard match.isEffectivelyCompleted, let season, let episode else { return nil }
        return queue.first { next in
            guard next.itemID == itemID, next.mediaType == type.rawValue, !next.isEffectivelyCompleted,
                  let ns = next.season, let ne = next.episode else { return false }
            return (ns, ne) > (season, episode)
        }
    }

    static func write(_ hint: Self?, at file: URL) {
        let manager = FileManager.default
        guard let hint else {
            if manager.fileExists(atPath: file.path) { try? manager.removeItem(at: file) }
            return
        }
        do {
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(hint).write(to: file, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { try? manager.removeItem(at: file) }
    }

    static func consume(at file: URL) -> Self? {
        let manager = FileManager.default
        guard manager.fileExists(atPath: file.path) else { return nil }
        defer { try? manager.removeItem(at: file) }
        guard let size = (try? manager.attributesOfItem(atPath: file.path)[.size]) as? NSNumber,
              size.intValue <= 2048, let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        return Self(itemID: saved.itemID, type: saved.type, season: saved.season, episode: saved.episode)
    }
}

/// A profile switch during playback cannot turn the existing player into a
/// resume prompt for the newly selected account.
@MainActor enum NuvioResumeSession {
    private static var started: NuvioResumeScope?
    private static var wasRunning = false
    private static var consumed = Set<NuvioResumeScope>()

    static func playbackChanged(_ running: Bool) {
        guard running != wasRunning else { return }
        wasRunning = running
        started = running ? .current : nil
    }

    static func invalidate() { started = nil }
    static func claim(_ scope: NuvioResumeScope) -> Bool { consumed.insert(scope).inserted }

    static func terminating() {
        guard started != nil, !IsolatedRun.isActive, !SnapshotHarness.isActive,
              let scope = NuvioResumeScope.current else { return }
        let player = PlayerBridge.shared
        let settings = Settings.shared
        let enabled = settings.appearance.interfaceTheme == .nuvio && settings.home.showResumePromptOnLaunch
        let hint = NuvioResumeHint.captured(scope: scope, playingScope: started, playingProfile: player.playingProfileID,
                                           enabled: enabled, running: player.isRunning, identity: player.nowPlaying,
                                           telemetry: player.telemetry)
        let file = scope.file
        // The normal termination flush drains this serial queue before exit.
        PersistenceWriter.shared.enqueue { NuvioResumeHint.write(hint, at: file) }
    }
}

struct NuvioLaunchPrompt: View {
    let play: (WatchHistoryEntry) -> Void
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var auth = AuthStore.shared
    @ObservedObject private var player = PlayerBridge.shared
    @ObservedObject private var history = WatchHistory.shared
    @Environment(\.nuvioDesktopScale) private var desktopScale
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var showing: WatchHistoryEntry?
    @State private var presentingScope: NuvioResumeScope?
    @State private var drag: CGFloat = 0

    private var scope: NuvioResumeScope? {
        guard !IsolatedRun.isActive, !SnapshotHarness.isActive, !player.isRunning else { return nil }
        return NuvioResumeScope(profile: settings.activeProfile, confirmed: settings.sessionProfileID,
                                auth: auth.state, historyReady: settings.launchHistoryReady)
    }

    var body: some View {
        let active = scope
        ZStack {
            if let showing, let active, presentingScope == active, settings.home.showResumePromptOnLaunch {
                prompt(showing, dp: desktopScale ?? 1)
                    .offset(y: drag)
                    .gesture(dismissGesture)
                    .transition(reduced ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
                    .task(id: showing.id) {
                        do { try await Task.sleep(for: .seconds(15)) } catch { return }
                        dismiss()
                    }
            }
        }
        .task(id: active) {
            if showing != nil { showing = nil }
            guard let active, NuvioResumeSession.claim(active) else { return }
            let file = active.file
            let hint = await withCheckedContinuation { (continuation: CheckedContinuation<NuvioResumeHint?, Never>) in
                PersistenceWriter.shared.enqueue {
                    continuation.resume(returning: NuvioResumeHint.consume(at: file))
                }
            }
            guard !Task.isCancelled, let hint, settings.home.showResumePromptOnLaunch,
                  active == scope, !player.isRunning else { return }
            let rows = history.entries
            let queue = history.continueWatching
            let (sequential, completed) = await Task.detached(priority: .utility) {
                let previous = rows.first { row in
                    row.itemID == hint.itemID && row.mediaType == hint.type.rawValue && row.isEffectivelyCompleted
                        && row.season == hint.season && row.episode == hint.episode
                }
                return (hint.resolve(in: rows, queue: queue), previous)
            }.value
            guard !Task.isCancelled, active == scope, !player.isRunning else { return }
            var candidate = sequential
            if let completed, let season = hint.season, let episode = hint.episode,
               settings.metaScreen.shuffle(for: hint.itemID, type: hint.type).enabled {
                guard let item = settings.home.seriesMetadata[hint.itemID] else { return }
                let plan = NuvioShuffleSequence.playback(item: item, videos: item.videos ?? [], season: season,
                                                         episode: episode, profileID: active.profile)
                if case .shuffled(let choices) = plan {
                    candidate = choices.first.map { NuvioHomeShuffle.replacing(completed, with: $0) }
                }
            }
            guard let result = candidate else { return }
            if result.progress == 0 {
                let release = homeEpisode(result, preferences: settings.home)?.released
                if let date = homeReleaseDate(release), date > Date() { return }
            }
            presentingScope = active
            withAnimation(NuvioDesktop.tween(400, reduced: reduced)) { showing = result }
        }
    }

    private var dismissGesture: some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged {
                let value = max(0, $0.translation.height)
                if drag != value { drag = value }
            }
            .onEnded { _ in
                if drag > 80 { dismiss() }
                else { withAnimation(NuvioDesktop.tween(150, reduced: reduced)) { drag = 0 } }
            }
    }

    private func dismiss() {
        withAnimation(NuvioDesktop.tween(300, reduced: reduced)) { showing = nil }
    }

    private func prompt(_ entry: WatchHistoryEntry, dp: CGFloat) -> some View {
        Button {
            guard presentingScope == scope, !player.isRunning else { dismiss(); return }
            dismiss()
            play(entry)
        } label: {
            VStack(spacing: 12 * dp) {
                HStack(spacing: 12 * dp) {
                    let dimensions = CGSize(width: 54 * dp, height: 78 * dp)
                    CachedImage(url: (entry.poster ?? entry.background).flatMap(URL.init(string:)), targetSize: dimensions) {
                        Theme.raised
                    } failure: { Theme.raised }
                    .frame(width: dimensions.width, height: dimensions.height)
                    .clipShape(RoundedRectangle(cornerRadius: 12 * dp))
                    VStack(alignment: .leading, spacing: 4 * dp) {
                        Text(NuvioText.string("Continue where you left off")).font(NuvioDesktop.font(12 * dp))
                        Text(entry.title).font(NuvioDesktop.font(16 * dp, .semibold)).foregroundStyle(Theme.ink)
                        Text(entry.episodeLabel ?? "\(entry.percent)% watched").font(NuvioDesktop.font(12 * dp))
                    }
                    .foregroundStyle(Theme.ink3).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "play.fill").font(.system(size: 18 * dp)).foregroundStyle(Theme.palette.onSecondary)
                        .frame(width: 42 * dp, height: 42 * dp).background(Theme.accentFill, in: Circle())
                }
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.16))
                        Capsule().fill(Theme.accentFill).frame(width: proxy.size.width * entry.progress)
                    }
                }
                .frame(height: 6 * dp)
            }
            .padding(14 * dp)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 24 * dp))
            .shadow(color: .black.opacity(0.32), radius: 12 * dp)
        }
        .buttonStyle(.plain).accessibilityLabel("Resume \(entry.title)")
        .accessibilityAction(named: "Dismiss") { dismiss() }
        .onExitCommand(perform: dismiss)
        .contextMenu { Button("Dismiss", action: dismiss) }
        .padding(.horizontal, 16 * dp).frame(maxWidth: 520 * dp).padding(.bottom, 72 * dp)
    }
}
