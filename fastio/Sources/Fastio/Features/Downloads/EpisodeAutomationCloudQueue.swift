import Combine
import SwiftUI

/// Local review blocks follow the provider queue. They are never inserted
/// into CloudBoard.byID or CloudSlotPlan, which are authoritative server data.
struct EpisodeAutomationCloudQueue: View {
    @ObservedObject var model: CloudWorkspace
    let labelWidth: CGFloat
    @State private var copies: [EpisodeAutomationCopy] = []
    @State private var revision = UUID()
    @State private var approval: Approval?
    @State private var checking: Task<Void, Never>?

    private struct Approval: Identifiable {
        let id = UUID()
        let copy: EpisodeAutomationCopy
        let file: EpisodeAutomationQueue.File
        let owner: EpisodeAutomationScope
    }

    private struct Refresh: Equatable {
        let sampledAt: Date
        let revision: UUID
    }

    var body: some View {
        HStack(spacing: 0) {
            if !copies.isEmpty {
                Text("Copies · \(copies.count)").font(CloudStyle.small).foregroundStyle(CloudStyle.secondary)
                    .frame(width: labelWidth, alignment: .leading)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 6) {
                        ForEach(copies) { copy in
                            Button { check(copy) } label: {
                                HStack(spacing: 8) {
                                    Text(copy.title).lineLimit(1).frame(maxWidth: 152)
                                    Text(copy.detail).monospacedDigit().foregroundStyle(CloudStyle.secondary)
                                }
                                .font(CloudStyle.caption).padding(.horizontal, 9).frame(height: 30)
                                .overlay {
                                    RoundedRectangle(cornerRadius: 8)
                                        .strokeBorder(.white.opacity(0.3), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                }
                            }
                            .buttonStyle(.plain).disabled(checking != nil || model.loading || model.busy != nil)
                            .help("Review \(copy.title) · \(copy.detail) after regular downloads")
                            .accessibilityLabel("Queued for review, \(copy.title), \(copy.detail)")
                        }
                    }
                }
                .frame(height: 31)
                .onReceive(DownloadManager.shared.$activeID.removeDuplicates().dropFirst()) { _ in revision = UUID() }
            }
        }
        .task(id: Refresh(sampledAt: model.board.sampledAt, revision: revision)) { await reload() }
        .onReceive(NotificationCenter.default.publisher(for: EpisodeAutomation.changed)) { note in
            if note.object as? UUID == model.scope.profile { revision = UUID() }
        }
        .onDisappear {
            checking?.cancel()
            checking = nil
            approval = nil
        }
        .alert(item: $approval) { request in
            Alert(title: Text("Save a separate copy?"),
                  message: Text("\(request.copy.title) · \(request.copy.detail)\n\(DownloadFormat.bytes(request.file.bytes)) more on this Mac. The original stays in Downloads."),
                  primaryButton: .default(Text("Save copy")) { check(request.copy, approved: request) },
                  secondaryButton: .cancel())
        }
    }

    @MainActor private func currentOwner() -> EpisodeAutomationScope? {
        guard model.current, !IsolatedRun.isActive,
              let owner = EpisodeAutomationScope.current(Settings.shared),
              owner.profile == model.scope.profile, let account = owner.account,
              account == model.scope.account(for: .torbox) else { return nil }
        return owner
    }

    @MainActor private func reload() async {
        guard let owner = currentOwner(),
              (try? await EpisodeAutomationStore.shared.preferences(owner.profile).betterCopies) == true,
              !Task.isCancelled, currentOwner() == owner else {
            if !Task.isCancelled && !copies.isEmpty { copies = [] }
            return
        }
        let manager = DownloadManager.shared
        guard manager.profileID == owner.profile else { return }
        let next = await EpisodeAutomationStore.shared.copies(scope: owner, downloads: manager.items, now: Date())
        guard !Task.isCancelled, currentOwner() == owner else { return }
        if next != copies { copies = next }
    }

    /// Both the initial review and the final approval must still identify the
    /// same profile, account, source, saved original, provider file and queue.
    @MainActor private func check(_ copy: EpisodeAutomationCopy, approved: Approval? = nil) {
        guard checking == nil, let owner = currentOwner(), model.busy == nil, !model.loading,
              model.review == nil, model.confirmation == nil, approved == nil || approved?.owner == owner else { return }
        if let until = model.cooldownUntil, until > Date() {
            model.show("TorBox asked to wait. Review the copy after the cooldown.")
            return
        }
        let manager = DownloadManager.shared
        guard manager.profileID == owner.profile else { return }
        let board = model.board
        let items = manager.items
        let active = manager.activeID
        let playing = PlayerBridge.shared.isRunning
        checking = Task { @MainActor in
            defer { checking = nil }
            let review = await EpisodeAutomationStore.shared.review(copy, scope: owner, board: board,
                downloads: items, activeID: active, playing: playing, now: Date())
            guard !Task.isCancelled, currentOwner() == owner, manager.profileID == owner.profile else { return }
            guard model.board.sampledAt == board.sampledAt, !model.loading, model.busy == nil,
                  model.cooldownUntil.map({ $0 <= Date() }) ?? true,
                  model.review == nil, model.confirmation == nil else {
                model.show("Cloud changed. Review this copy again.")
                return
            }
            switch review {
            case .stale:
                model.show("This copy is no longer available. Check the episode’s sources again.")
                revision = UUID()
            case .held(let reason): model.show(reason.rawValue)
            case .ready(let file):
                guard manager.activeID == nil, !PlayerBridge.shared.isRunning, manager.items == items,
                      let original = items.first(where: { $0.id == copy.original }),
                      (try? OfflinePlaybackCoordinator.localFile(original, rootURL: manager.rootURL)) != nil,
                      let job = model.board.byID[file.jobID], let member = job.fileIndex[file.fileID],
                      Date().timeIntervalSince(copy.source.checkedAt) < CacheKind.checkCached.ttl,
                      Date().timeIntervalSince(board.sampledAt) < 120 else {
                    model.show("Downloads changed. Check this copy again.")
                    revision = UUID()
                    return
                }
                if let approved {
                    guard approved.file == file, approved.copy == copy else {
                        model.show("The file changed. Review this copy again.")
                        return
                    }
                    // Existing cloud downloads resolve a known locator only.
                    // The hash-only enqueue path can create a torrent.
                    guard let account = owner.account, account == model.scope.account(for: .torbox),
                          job.item.hash?.lowercased() == copy.source.hash, job.item.canPlay(member) else { return }
                    let added = manager.enqueueLibraryFiles(job.item, selected: [member.id], account: account,
                                                           episodeCopy: copy)
                    model.show(added == 1 ? "Added a separate copy to Downloads." : "No copy added. Review Downloads again.")
                    revision = UUID()
                } else {
                    model.pick(job.id, reveal: true)
                    model.pickFile(member.id)
                    approval = Approval(copy: copy, file: file, owner: owner)
                }
            }
        }
    }
}
