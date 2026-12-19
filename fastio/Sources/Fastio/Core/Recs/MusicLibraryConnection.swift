import CReleaseUpdater
import FastioRecs
import Foundation
import MusicKit
import os

/// One explicit import per request. The worker consumes the existing profile
/// snapshot, so it never needs access to MusicKit or to the user's permission.
@MainActor
final class MusicLibraryConnection {
    struct Access {
        let enabled: Bool
        let status: () -> MusicAuthorization.Status
        let request: () async -> MusicAuthorization.Status
        let source: any MusicSignalSource

        // MusicKit is an App ID service. Only a publisher build deliberately
        // configured for this use may ask for access. Never infer it from TCC.
        static func configured(_ info: [String: Any], validIdentity: (String) -> Bool) -> Bool {
            guard info["FastioMusicKitEnabled"] as? Bool == true,
                  info["CFBundleIdentifier"] as? String == "com.fastio.app",
                  let usage = info["NSAppleMusicUsageDescription"] as? String,
                  !usage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let team = info["FastioPublisherTeamID"] as? String else { return false }
            return validIdentity(team)
        }
    }

    enum Problem: Error, Equatable {
        case disabled, denied, restricted, readFailed, storage, busy
    }

    static let shared: MusicLibraryConnection = {
        let enabled = !SnapshotHarness.isActive && !IsolatedRun.isActive && StoreLocation.overrideDirectory == nil
            && Bundle.main.bundleURL.pathExtension == "app"
            && Access.configured(Bundle.main.infoDictionary ?? [:], validIdentity: FastioHasPublisherSignature)
        return MusicLibraryConnection(
            access: Access(enabled: enabled, status: { MusicAuthorization.currentStatus },
                           request: { await MusicAuthorization.request() }, source: LibraryMusicSource(enabled: enabled)),
            activeProfile: { Settings.shared.activeProfileID },
            databaseURL: { ForYouHost.root.appendingPathComponent("recs.sqlite") },
            didChange: { ForYouHost.shared.didFinish() })
    }()

    private let access: Access
    private let activeProfile: () -> UUID?
    private let databaseURL: () -> URL
    private let didChange: () -> Void
    private var imports: [UUID: UUID] = [:]
    private var writes: [UUID: Task<Void, Error>] = [:]

    var canImport: Bool { access.enabled }

    init(access: Access, activeProfile: @escaping () -> UUID?, databaseURL: @escaping () -> URL,
         didChange: @escaping () -> Void) {
        self.access = access
        self.activeProfile = activeProfile
        self.databaseURL = databaseURL
        self.didChange = didChange
    }

    /// The sheet can inspect Fastio's saved count even when imports are gated.
    func savedCount(for profile: UUID) async throws -> Int? {
        try check(profile)
        _ = await writes[profile]?.result
        let store = try await Self.open(databaseURL(), create: false)
        let count = try await store?.musicSignalCount(profile: profile.uuidString.lowercased())
        try check(profile)
        return count
    }

    /// Approval is tied to the exact preview. Replacing or forgetting a
    /// library while its preview is open invalidates the pending approval.
    private(set) var musicExportRevision = UUID()

    func saveExport(_ review: MusicExportReview, isCurrent: () -> Bool) async throws -> Int {
        let profile = review.profile
        try check(profile)
        guard isCurrent(), review.revision == musicExportRevision else { throw CancellationError() }
        guard imports[profile] == nil, writes[profile] == nil else { throw Problem.busy }
        let ticket = UUID()
        imports[profile] = ticket
        defer { if imports[profile] == ticket { imports[profile] = nil } }

        guard let store = try await Self.open(databaseURL(), create: true) else { throw Problem.storage }
        try check(profile, ticket)
        guard isCurrent(), review.revision == musicExportRevision else { throw CancellationError() }
        let signals = review.signals
        let write = Task { try await store.save(music: signals, profile: profile.uuidString.lowercased()) }
        try await commit(write, for: profile)
        try check(profile, ticket)
        guard isCurrent() else { throw CancellationError() }
        didChange()
        return signals.count
    }

    func importLibrary(for profile: UUID) async throws -> Int {
        try check(profile)
        guard access.enabled else { throw Problem.disabled }
        guard imports[profile] == nil, writes[profile] == nil else { throw Problem.busy }
        let ticket = UUID()
        imports[profile] = ticket
        defer { if imports[profile] == ticket { imports[profile] = nil } }

        var status = access.status()
        if status == .notDetermined {
            status = await access.request()
            try check(profile, ticket)
        }
        try authorize(status)
        let signals: [MusicSignal]
        do {
            signals = try await access.source.signals()
        } catch {
            try check(profile, ticket)
            throw Problem.readFailed
        }
        try check(profile, ticket)
        guard let store = try await Self.open(databaseURL(), create: true) else { throw Problem.storage }
        try check(profile, ticket)
        try authorize(access.status())
        let write = Task { try await store.save(music: signals, profile: profile.uuidString.lowercased()) }
        try await commit(write, for: profile)
        try check(profile, ticket)
        didChange()
        return signals.count
    }

    func forget(for profile: UUID) async throws {
        try check(profile)
        try await erase(profile)
        if activeProfile() == profile { didChange() }
    }

    func profileRemoved(_ profile: UUID) async {
        do {
            try await erase(profile)
        } catch {
            Logger(subsystem: "com.fastio.app", category: "Recs").error("Could not remove a deleted profile’s music import.")
        }
    }

    private func check(_ profile: UUID, _ ticket: UUID? = nil) throws {
        guard !Task.isCancelled, activeProfile() == profile else { throw CancellationError() }
        if let ticket, imports[profile] != ticket { throw CancellationError() }
    }

    private func authorize(_ status: MusicAuthorization.Status) throws {
        switch status {
        case .authorized: return
        case .restricted: throw Problem.restricted
        case .denied, .notDetermined: throw Problem.denied
        @unknown default: throw Problem.disabled
        }
    }

    private func erase(_ profile: UUID) async throws {
        // Invalidate suspended reads first. A save already submitted to SQLite
        // must finish before deletion, even if the sheet closes meanwhile.
        imports[profile] = nil
        let previous = writes[profile]
        let url = databaseURL()
        let write = Task {
            _ = await previous?.result
            if let store = try await Self.open(url, create: false) {
                try await store.forgetMusic(profile: profile.uuidString.lowercased())
            }
        }
        try await commit(write, for: profile)
    }

    private func commit(_ write: Task<Void, Error>, for profile: UUID) async throws {
        musicExportRevision = UUID()
        writes[profile] = write
        defer { if writes[profile] == write { writes[profile] = nil } }
        try await write.value
    }

    private nonisolated static func open(_ url: URL, create: Bool) async throws -> RecsStore? {
        guard create || FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try RecsStore(at: url)
    }
}
