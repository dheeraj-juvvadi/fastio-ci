import SwiftUI
import AppKit

struct CloudConfirmation: Identifiable {
    struct Change {
        let job: CloudJob
        let command: CloudCommand
    }

    let id = UUID()
    let title: String
    let detail: String
    let action: String
    let destructive: Bool
    let changes: [Change]
    var cleanup = false
}

extension CloudWorkspace {
    func download(_ job: CloudJob, files: [LibraryCloudFile]) {
        guard current, busy == nil, let account = scope.account(for: job.item.kind.provider),
              board.byID[job.id]?.item == job.item, !files.isEmpty else { return }
        let count = DownloadManager.shared.enqueueLibraryFiles(job.item, selected: Set(files.map(\.id)), account: account)
        show(count == 0 ? "Already in Downloads." : count == 1 ? "Added one video to Downloads." : "Added \(count) videos to Downloads.")
    }

    func play() {
        guard current, busy == nil, !filtering, !loading, let job = selected, let file = selectedFile,
              job.item.canPlay(file), let account = scope.account(for: job.item.kind.provider) else { return }
        show(nil)
        busy = "Opening \(file.name)…"
        actionTask = Task { @MainActor [weak self] in
            guard let self, self.current, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self.busy = nil } }
            do {
                let url = try await self.client.playbackURL(item: job.item, fileID: file.id,
                                                             key: self.settings.apiKey(for: job.item.kind.provider.rawValue))
                guard !Task.isCancelled, self.current, self.selection.id == job.id, self.selection.fileID == file.id,
                      let safeURL = CloudLibraryClient.mediaURL(url.absoluteString), safeURL.user == nil,
                      safeURL.password == nil else { return }
                var captions: CloudCaptionSource?
                if job.item.kind == .torrent, let id = file.providerID.flatMap(Int.init) {
                    captions = CloudCaptionSource(torrentID: job.item.providerID, videoID: id, account: account,
                                                  knownFiles: job.item.captions)
                }
                PlayerBridge.shared.play(stream: Stream(url: safeURL.absoluteString), title: file.name,
                                         cloudCaptions: captions)
            } catch {
                guard !Task.isCancelled, self.current else { return }
                self.show("Couldn’t open the selected file. Refresh and try again.")
            }
        }
    }

    func useLink(_ transfer: CloudTransfer, open: Bool) {
        guard current, let url = transfer.link, !torboxKey.isEmpty,
              !url.absoluteString.contains(torboxKey),
              board.extras.transfers.contains(transfer) else { return }
        if open {
            if !NSWorkspace.shared.open(url) { show("Couldn’t open the transfer link.") }
        } else {
            NSPasteboard.general.clearContents()
            show(NSPasteboard.general.setString(url.absoluteString, forType: .string) ? "Copied link." : "Couldn’t copy the link.")
        }
    }

    func request(_ control: CloudControl, job: CloudJob) {
        guard current, mayWrite, job.isMutable, control.supports(job.item) else { return }
        let detail: String
        switch control {
        case .delete:
            detail = job.item.activity.inQueue
                ? "Remove “\(job.title)” from the TorBox queue? This can’t be undone."
                : "Permanently remove “\(job.item.name)” and all its files from TorBox? This can’t be undone."
        case .resume: detail = "Resume “\(job.title)” on TorBox?"
        case .reannounce: detail = "Ask TorBox to look for new peers for “\(job.title)”?"
        case .start: detail = "Start “\(job.title)” now? This can use a download slot."
        }
        confirmation = CloudConfirmation(title: "\(control.title) download?", detail: detail, action: control.title,
                                         destructive: control == .delete,
                                         changes: [.init(job: job, command: .control(control))])
    }

    func requestSend(_ destination: CloudDestination) {
        guard current, mayWrite, let job = selected, job.isMutable, job.item.ready, let file = selectedFile,
              destination.unavailableReason(file: file) == nil else { return }
        confirmation = CloudConfirmation(
            title: "Send to \(destination.title)?",
            detail: "TorBox will upload “\(file.name)” without a \(destination.title) login. Anyone with the resulting link may access the file.",
            action: "Send file", destructive: false, changes: [.init(job: job, command: .send(destination, file))])
    }

    func requestTags(_ group: CloudTidy.Group) {
        guard current, mayWrite, board.tidy.groups.contains(group) else { return }
        let changes = group.ids.compactMap { id -> CloudConfirmation.Change? in
            guard let job = board.byID[id] else { return nil }
            return .init(job: job, command: .tag(group.name))
        }
        guard !changes.isEmpty else { return }
        let count = changes.count == 1 ? "one TorBox download" : "\(changes.count) TorBox downloads"
        confirmation = CloudConfirmation(
            title: "Tag by show?", detail: "Add “\(group.name)” to \(count). Existing tags will be kept.",
            action: "Apply tag", destructive: false, changes: changes)
    }

    func requestCleanup(_ ids: Set<String>) {
        guard current, mayWrite, !ids.isEmpty, ids.count <= CloudImport.maxEntries,
              ids.isSubset(of: board.tidy.eligibleIDs) else { return }
        let changes = ids.sorted().compactMap { id -> CloudConfirmation.Change? in
            guard let job = board.byID[id] else { return nil }
            return .init(job: job, command: .control(.delete))
        }
        guard changes.count == ids.count else { return }
        let names = changes.map { "• " + $0.job.item.name }.joined(separator: "\n")
        let title = changes.count == 1 ? "Remove watched download?" : "Remove \(changes.count) watched downloads?"
        confirmation = CloudConfirmation(
            title: title,
            detail: "TorBox will permanently remove every file in the selection.\n\n\(names)",
            action: "Remove from TorBox", destructive: true, changes: changes, cleanup: true)
    }

    func confirm(_ prompt: CloudConfirmation) {
        guard current, busy == nil, !loading, !filtering, torbox, !prompt.changes.isEmpty else { return }
        if confirmation != nil { confirmation = nil }
        let changes = prompt.changes
        show(nil)
        busy = prompt.action + "…"
        actionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var completed = 0
            do {
                for change in changes {
                    try Task.checkCancellation()
                    if changes.count > 1 { self.busy = "\(prompt.action) · \(completed + 1) of \(changes.count)" }
                    guard self.current, self.board.byID[change.job.id]?.item == change.job.item else {
                        throw CloudRequestError.changed
                    }
                    if prompt.cleanup {
                        let allowed = await self.projector.stillWatched(change.job, media: self.profileMedia(), now: Date())
                        guard allowed else { throw CloudRequestError.changed }
                    }
                    try await self.client.perform(change.command, item: change.job.item, key: self.torboxKey) { [weak self] in
                        await self?.current == true
                    }
                    completed += 1
                }
                guard self.current, !Task.isCancelled else { return }
                self.show(changes.count == 1 ? "TorBox accepted the request." : "TorBox accepted \(completed) changes.")
            } catch {
                guard self.current, !Task.isCancelled else { return }
                let reason = (error as? CloudRequestError ?? .unconfirmed).message
                self.show(changes.count == 1 ? reason : "\(completed) of \(changes.count) confirmed. \(reason)")
            }
            self.busy = nil
            self.refresh()
        }
    }

    func submitReview(queued: Bool) {
        guard current, mayWrite, let batch = review, !batch.entries.isEmpty else { return }
        if queued && board.extras.plan?.supportsQueue(at: Date()) != true {
            show("Queue only requires a current paid plan. Refresh to check your account.")
            return
        }
        review = nil
        show(nil)
        busy = queued ? "Queuing…" : "Adding…"
        actionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var accepted = 0
            do {
                for entry in batch.entries {
                    guard self.current, !Task.isCancelled else { return }
                    if batch.entries.count > 1 {
                        self.busy = "\(queued ? "Queuing" : "Adding") · \(accepted + 1) of \(batch.entries.count)"
                    }
                    try await self.client.add(entry, queued: queued, key: self.torboxKey)
                    accepted += 1
                }
                guard self.current, !Task.isCancelled else { return }
                self.show(accepted == 1 ? "TorBox accepted one item." : "TorBox accepted \(accepted) items.")
            } catch {
                guard self.current, !Task.isCancelled else { return }
                let reason = (error as? CloudRequestError ?? .unconfirmed).message
                self.show("\(accepted) of \(batch.entries.count) confirmed. \(reason)")
            }
            self.busy = nil
            self.refresh()
        }
    }
}

extension CloudProjector {
    func stillWatched(_ job: CloudJob, media: CloudProfileMedia, now: Date) -> Bool {
        let latest = CloudJob(item: job.item, profile: CloudProfileIndex(media))
        return CloudTidy(jobs: [latest], now: now).watchedIDs == [job.id] && latest.media.watched == job.media.watched
    }
}
