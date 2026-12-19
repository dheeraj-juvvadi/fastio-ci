import FastioRecs
import Foundation
import Observation

/// Ephemeral Fastio identity only. A user who entered the app offline can
/// import locally, but signing in or changing users invalidates that selection.
struct MusicExportOwner: Equatable {
    let profile: UUID
    let generation: Int
    let account: String?
    let anonymous: Bool

    @MainActor static func current() -> Self? {
        guard let owner = Settings.shared.stremioImportOwner else { return nil }
        return Self(owner: owner, auth: AuthStore.shared.state)
    }

    init?(owner: StremioImportOwner, auth: AuthState) {
        profile = owner.id
        generation = owner.generation
        switch auth {
        case .loading:
            return nil
        case .unauthenticated:
            account = nil
            anonymous = false
        case .authenticated(let id, _, let isAnonymous):
            guard !id.isEmpty else { return nil }
            account = id
            anonymous = isAnonymous
        }
    }
}

struct MusicExportReview {
    let profile: UUID
    let revision: UUID
    let preview: MusicExportPreview
    var signals: [MusicSignal] { preview.signals }

    fileprivate init(profile: UUID, revision: UUID, preview: MusicExportPreview) {
        self.profile = profile
        self.revision = revision
        self.preview = preview
    }
}

/// One session per visible sheet. Only the confirmation action submits a save.
/// Cancelling an older read must never clear or replace a newer preview.
@MainActor @Observable
final class MusicExportSession {
    enum Phase {
        case choose, picking, reading, review(MusicExportReview), saving, failure(MusicExportIssue)
    }

    private struct Selection {
        let id = UUID()
        let owner: MusicExportOwner
        let revision: UUID
    }

    private let current: @MainActor () -> MusicExportOwner?
    private let read: @MainActor (URL) async throws -> MusicExportPreview
    @ObservationIgnored private var selection: Selection?
    private(set) var phase: Phase = .choose

    init(current: @escaping @MainActor () -> MusicExportOwner? = { MusicExportOwner.current() },
         read: @escaping @MainActor (URL) async throws -> MusicExportPreview = { try await MusicExportFile.read($0) }) {
        self.current = current
        self.read = read
    }

    var busy: Bool {
        switch phase {
        case .choose, .failure: false
        case .picking, .reading, .review, .saving: true
        }
    }

    func begin(profile: UUID, connection: MusicLibraryConnection) -> Bool {
        guard !busy else { return false }
        guard let owner = current(), owner.profile == profile else {
            fail(.changed)
            return false
        }
        selection = Selection(owner: owner, revision: connection.musicExportRevision)
        phase = .picking
        return true
    }

    func cancel() {
        guard busy else { return }
        selection = nil
        phase = .choose
    }

    func pickerFailed() {
        guard case .picking = phase else { return }
        fail(.unreadable)
    }

    func prepare(_ url: URL, connection: MusicLibraryConnection) async {
        guard !Task.isCancelled, case .picking = phase, let selected = selection else { return }
        guard matches(selected), selected.revision == connection.musicExportRevision else { return fail(.changed) }
        phase = .reading
        do {
            let preview = try await read(url)
            guard selection?.id == selected.id else { return }
            guard matches(selected), selected.revision == connection.musicExportRevision else { return fail(.changed) }
            phase = .review(MusicExportReview(profile: selected.owner.profile, revision: selected.revision, preview: preview))
        } catch {
            guard selection?.id == selected.id else { return }
            if error is CancellationError { cancel() }
            else { fail(error as? MusicExportIssue ?? .unreadable) }
        }
    }

    func confirm(connection: MusicLibraryConnection) async -> Int? {
        guard !Task.isCancelled, case .review(let review) = phase, let selected = selection else { return nil }
        guard matches(selected), selected.revision == connection.musicExportRevision else {
            fail(.changed)
            return nil
        }
        phase = .saving
        do {
            let count = try await connection.saveExport(review) { self.matches(selected) }
            guard selection?.id == selected.id else { return nil }
            guard matches(selected) else { fail(.changed); return nil }
            selection = nil
            phase = .choose
            return count
        } catch {
            guard selection?.id == selected.id else { return nil }
            if error is CancellationError { fail(.changed) }
            else if error as? MusicLibraryConnection.Problem == .busy { fail(.busy) }
            else { fail(.storage) }
            return nil
        }
    }

    private func matches(_ selected: Selection) -> Bool {
        !Task.isCancelled && selection?.id == selected.id && current() == selected.owner
    }

    private func fail(_ issue: MusicExportIssue) {
        selection = nil
        if case .failure(let previous) = phase, previous == issue { return }
        phase = .failure(issue)
    }
}
