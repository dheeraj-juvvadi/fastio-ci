import SwiftUI

struct StremioImportOwner: Equatable { let id: UUID; let generation: Int }

@MainActor
final class StremioImportSession: ObservableObject {
    @Published private(set) var pairing: StremioImportClient.Pairing?
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    private let client: StremioImportClient
    private let owner: () -> StremioImportOwner?
    private let localVideos: (String) -> [Video]
    private let apply: (StremioLibraryImport, UUID) throws -> (Int, Int)
    private var selected: StremioImportOwner?
    private var attempt = UUID()
    /// Held only while this sheet is open, including a retry of a failed download.
    private var approval: String?

    init(client: StremioImportClient = StremioImportClient(),
         owner: @escaping () -> StremioImportOwner? = { Settings.shared.stremioImportOwner },
         localVideos: @escaping (String) -> [Video] = { Settings.shared.home.seriesMetadata[$0]?.videos ?? [] },
         apply: @escaping (StremioLibraryImport, UUID) throws -> (Int, Int) = { snapshot, id in
             guard LibraryStore.fileURL == ProfileLibraryStorage.file("library", profileID: id),
                   WatchHistory.shared.fileURL == Settings.historyFile(profileKey: id.uuidString) else {
                 throw StremioImportError.notReady
             }
             let added = LibraryStore.shared.importMissing(snapshot.library)
             return (added, WatchHistory.shared.mergeRemote(snapshot.progress))
         }) {
        self.client = client; self.owner = owner; self.localVideos = localVideos; self.apply = apply
    }

    func cancel() {
        attempt = UUID()
        selected = nil
        approval = nil
        pairing = nil
        message = nil
        busy = false
    }

    private func check(_ job: UUID, _ target: StremioImportOwner) throws {
        try Task.checkCancellation()
        guard attempt == job else { throw CancellationError() }
        guard owner() == target else { throw StremioImportError.changedProfile }
    }

    func begin() async {
        cancel()
        guard let target = owner() else { message = StremioImportError.notReady.localizedDescription; return }
        selected = target
        let job = attempt
        busy = true
        defer { if job == attempt { busy = false } }
        do {
            let next = try await client.pair()
            try check(job, target)
            pairing = next
        } catch { failed(error, job: job) }
    }

    func importLibrary() async {
        guard let target = selected, let pairing, !busy else { return }
        let job = attempt
        busy = true
        message = "Reading your Stremio library…"
        defer { if job == attempt { busy = false } }
        do {
            try check(job, target)
            if approval == nil {
                let granted = try await client.approve(pairing.code)
                try check(job, target)
                approval = granted
            }
            guard let approval else { throw StremioImportError.approval }
            let (records, skipped) = try await client.library(approval)
            try check(job, target)
            var snapshot = StremioLibraryImport()
            snapshot.skipped = skipped
            for (position, record) in records.enumerated() {
                if position.isMultiple(of: 32) { await Task.yield(); try check(job, target) }
                var videos = localVideos(record._id)
                if videos.isEmpty && record.needsEpisodes {
                    message = "Matching episodes for title \(position + 1) of \(records.count)…"
                    videos = (try? await client.videos(record._id)) ?? []
                    try check(job, target)
                }
                snapshot.append(record, videos: videos)
            }
            try check(job, target)
            let (added, progress) = try apply(snapshot, target.id)
            cancel()
            var summary = "\(added) saved titles added · \(progress) history entries updated."
            if snapshot.unmappedSeries > 0 {
                summary += " Episode history could not be fully matched for \(snapshot.unmappedSeries) series."
            }
            if snapshot.skipped > 0 { summary += " \(snapshot.skipped) unsupported records skipped." }
            message = summary
        } catch { failed(error, job: job) }
    }

    private func failed(_ error: Error, job: UUID) {
        guard job == attempt else { return }
        if case StremioImportError.changedProfile = error { cancel() }
        if !(error is CancellationError) {
            message = (error as? StremioImportError)?.localizedDescription ?? StremioImportError.unavailable.localizedDescription
        }
    }
}

struct StremioImportSheet: View {
    @StateObject private var session = StremioImportSession()
    @ObservedObject private var settings = Settings.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Import from Stremio").font(FFont.page)
                Spacer()
                Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close Stremio import") { dismiss() }
            }
            Text("Bring saved titles, watched episodes and resume positions into \(settings.activeProfile?.name ?? "this profile"). Newer Fastio progress takes priority.").font(FFont.body)
            if let pair = session.pairing {
                Text("Link this code in your Stremio browser account, then choose Import library.").font(FFont.caption)
                HStack {
                    Text(pair.code).font(.system(.title, design: .monospaced).bold()).textSelection(.enabled)
                    Spacer()
                    Button("Open Stremio") { openURL(pair.link) }
                }
            } else {
                Text("Sign in on Stremio’s website. Access lasts for this import. Missing IMDb episode lists are read from Stremio’s Cinemeta catalog.").font(FFont.caption).foregroundStyle(Theme.ink2)
            }
            if let message = session.message { Text(message).font(FFont.caption).foregroundStyle(Theme.ink2) }
            HStack {
                if session.busy { ProgressView().controlSize(.small) }
                Spacer()
                if session.pairing != nil {
                    Button("New code") { Task { await session.begin() } }
                    PillButton(title: "Import library", height: 34, isOn: true) { Task { await session.importLibrary() } }
                } else {
                    PillButton(title: "Get linking code", height: 34, isOn: true) { Task { await session.begin() } }
                }
            }.disabled(session.busy)
        }
        .padding(24).frame(width: 460).foregroundStyle(Theme.ink).artContext(false)
        .onDisappear { session.cancel() }
        .onChange(of: settings.activeProfileID) { _, _ in session.cancel(); dismiss() }
    }
}
