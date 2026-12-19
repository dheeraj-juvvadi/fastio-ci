import SwiftUI

private struct CloudPanelHeading: View {
    @ObservedObject var model: CloudWorkspace
    let title: String
    var fact: String?
    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(CloudStyle.body.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let fact { Text(fact).font(CloudStyle.small).foregroundStyle(CloudStyle.secondary) }
            if model.selection.panel != .item {
                CloudButton(title: "", icon: "xmark", style: .quiet, small: true) { model.panel(.item) }
                    .accessibilityLabel("Close \(title)")
            }
        }.padding(.horizontal, 4).padding(.bottom, 6)
    }
}

struct CloudDoctor: View {
    @ObservedObject var model: CloudWorkspace
    private var board: CloudBoard { model.board }
    private var account: CloudExtras.AccountState { board.extras.account }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            CloudPanelHeading(model: model, title: "Doctor", fact: issueText)
            if model.torbox {
                accountRows
                CloudFact(label: "Slots", value: board.slots.summary)
                CloudFact(label: "Queue", value: board.extras.queueFailures.isEmpty
                          ? "\(board.slots.queue.count) queued" : "Partial · \(board.slots.queue.count) known")
                ForEach(board.issueIDs, id: \.self) { id in
                    if let job = board.byID[id] { problem(job) }
                }
                ForEach(board.extras.queueFailures, id: \.self) { kind in
                    CloudFact(label: "Queue", value: kind.title + " unavailable", symbol: "exclamationmark.triangle")
                }
            }
            ForEach(board.failures, id: \.self) { kind in
                CloudFact(label: kind.provider.title, value: "\(kind.title) unavailable", symbol: "exclamationmark.triangle")
            }
            CloudFact(label: board.failures.isEmpty ? "Stored" : "Known",
                      value: [board.stored == 1 ? "1 item" : "\(board.stored) items", board.storedSize.map(DownloadFormat.bytes)]
                        .compactMap { $0 }.joined(separator: " · "))
            if model.torbox {
                if board.extras.transfersFailed {
                    CloudFact(label: "Transfers", value: "Unavailable", symbol: "exclamationmark.triangle")
                } else {
                    Button { model.panel(.send) } label: {
                        CloudFact(label: "Transfers", value: "\(board.linkCount) links · \(board.activeTransferIDs.count) active · \(board.failedTransferCount) failed",
                                  symbol: "chevron.right")
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("Show transfers, \(board.linkCount) links")
                }
                if let bytes = board.extras.plan?.lifetimeBytes {
                    CloudFact(label: "Lifetime", value: DownloadFormat.bytes(bytes) + " downloaded")
                }
                if model.live {
                    CloudFact(label: "API limit", value: model.cooldownUntil.map {
                        "Backoff until \(CloudText.time($0))"
                    } ?? "No local backoff")
                }
            }
            HStack {
                Text("Checked \(CloudText.time(board.sampledAt))").font(CloudStyle.small).foregroundStyle(CloudStyle.muted)
                Spacer()
                CloudButton(title: "Refresh", icon: "arrow.clockwise", style: .quiet, small: true) { model.refresh() }
                    .disabled(model.loading || model.busy != nil)
            }.padding(.top, 8)
        }.padding(12).cloudPanel()
    }

    private var issueText: String {
        let count = board.issueCount
        return count == 0 ? "No issues found" : "\(count) to review"
    }

    @ViewBuilder private var accountRows: some View {
        switch account {
        case .available(let info):
            CloudFact(label: "TorBox", value: "Connected", symbol: "checkmark")
            if let name = info.planName { CloudFact(label: "Plan", value: name) }
            if let expiry = info.expiry, info.plan != 0 {
                CloudFact(label: expiry < board.sampledAt ? "Expired" : "Expires",
                          value: expiry.formatted(date: .abbreviated, time: .omitted))
            }
        case .unauthorized:
            CloudFact(label: "TorBox", value: "Check Connected Services", symbol: "exclamationmark.triangle")
        case .unavailable:
            CloudFact(label: "TorBox", value: "Couldn’t verify account", symbol: "exclamationmark.triangle")
        case .disconnected:
            CloudFact(label: "TorBox", value: "Not checked")
        }
    }

    private func problem(_ job: CloudJob) -> some View {
        HStack(spacing: 4) {
            Button { model.pick(job.id, reveal: true) } label: {
                HStack(spacing: 8) {
                    Text(job.phase.rawValue).font(CloudStyle.caption).foregroundStyle(CloudStyle.secondary)
                        .frame(width: 76, alignment: .leading)
                    Text(job.title).font(CloudStyle.small).lineLimit(1)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help(job.item.name)
            Spacer(minLength: 0)
            if job.isMutable {
                let action: CloudControl = CloudControl.resume.supports(job.item) ? .resume :
                    CloudControl.reannounce.supports(job.item) ? .reannounce : .delete
                CloudButton(title: action.title, style: action == .delete ? .destructive : .quiet, small: true) {
                    model.request(action, job: job)
                }.disabled(!model.mayWrite)
            }
        }
        .frame(minHeight: 35).padding(.leading, 4)
        .overlay(alignment: .top) { CloudStyle.hairline.frame(height: 1) }
    }
}

struct CloudTidyView: View {
    @ObservedObject var model: CloudWorkspace
    @State private var reviewWatched = false
    @State private var selected = Set<String>()
    private var tidy: CloudTidy { model.board.tidy }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            CloudPanelHeading(model: model, title: "Tidy", fact: suggestedSize)
            header("Tag by show")
            if tidy.groups.isEmpty {
                empty("No untagged shows found.")
            } else {
                ForEach(tidy.groups) { group in
                    HStack(spacing: 8) {
                        Image(systemName: "tag").foregroundStyle(CloudStyle.secondary)
                        Text(group.name).lineLimit(2)
                        Spacer(minLength: 2)
                        CloudButton(title: "Tag \(group.ids.count)", small: true) { model.requestTags(group) }
                            .disabled(!model.mayWrite)
                    }
                    .padding(.horizontal, 4).frame(minHeight: 38)
                    .overlay(alignment: .top) { CloudStyle.hairline.frame(height: 1) }
                }
            }
            header("Watched · 7 days or more")
            if tidy.watchedIDs.isEmpty {
                empty("No fully watched downloads matched this profile.")
            } else {
                Toggle("Review watched downloads", isOn: $reviewWatched)
                    .toggleStyle(.checkbox).padding(.horizontal, 4).padding(.vertical, 8)
                    .onChange(of: reviewWatched) { _, enabled in
                        if !enabled && !selected.isEmpty { selected.removeAll() }
                    }
                if reviewWatched {
                    ForEach(tidy.watchedIDs, id: \.self) { id in
                        if let job = model.board.byID[id] { watchedRow(job) }
                    }
                    HStack {
                        if selected.count >= CloudImport.maxEntries {
                            Text("12 at a time").font(CloudStyle.small).foregroundStyle(CloudStyle.secondary)
                        }
                        Spacer()
                        CloudButton(title: removeLabel, style: .destructive, small: true) {
                            model.requestCleanup(selected)
                        }.disabled(selected.isEmpty || !model.mayWrite)
                    }.padding(.top, 8)
                }
            }
        }
        .padding(12).cloudPanel()
        .onChange(of: model.board.sampledAt) { _, _ in
            guard !selected.isEmpty else { return }
            let retained = selected.intersection(tidy.eligibleIDs)
            if selected != retained { selected = retained }
        }
    }

    private var suggestedSize: String? {
        guard !tidy.watchedIDs.isEmpty, let bytes = tidy.eligibleBytes else { return nil }
        return DownloadFormat.bytes(bytes) + " eligible"
    }

    private var removeLabel: String {
        guard !selected.isEmpty else { return "Remove selected" }
        var sum = CloudByteTotal()
        for id in selected { sum.add(model.board.byID[id]?.size) }
        return ["Remove \(selected.count)", sum.bytes.map(DownloadFormat.bytes)].compactMap { $0 }.joined(separator: " · ")
    }

    private func header(_ text: String) -> some View {
        Text(text).font(CloudStyle.caption).foregroundStyle(CloudStyle.secondary)
            .padding(.leading, 4).padding(.top, 12).padding(.bottom, 7)
    }

    private func empty(_ text: String) -> some View {
        Text(text).font(CloudStyle.caption).padding(4).fixedSize(horizontal: false, vertical: true)
    }

    private func watchedRow(_ job: CloudJob) -> some View {
        Toggle(isOn: Binding(get: { selected.contains(job.id) }, set: { checked in
            if checked && selected.count < CloudImport.maxEntries { selected.insert(job.id) }
            else if !checked { selected.remove(job.id) }
        })) {
            HStack(spacing: 7) {
                CloudPoster(job: job, width: 22, height: 33)
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.title).lineLimit(1)
                    if let date = job.media.watched {
                        Text("Watched \(date.formatted(date: .abbreviated, time: .omitted))")
                            .font(CloudStyle.small).foregroundStyle(CloudStyle.muted).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if let size = job.sizeLabel { Text(size).font(CloudStyle.small) }
            }
        }
        .toggleStyle(.checkbox)
        .disabled(!selected.contains(job.id) && selected.count >= CloudImport.maxEntries)
        .frame(minHeight: 43)
        .overlay(alignment: .top) { CloudStyle.hairline.frame(height: 1) }
        .help(job.item.name)
    }
}

struct CloudSendView: View {
    @ObservedObject var model: CloudWorkspace
    @State private var destination = CloudDestination.gofile

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 0) {
                CloudPanelHeading(model: model, title: "Send to")
                if let job = model.selected, job.item.kind.provider == .torbox, job.item.ready {
                    chooser(job)
                } else {
                    Text("Select a ready TorBox file to send.").foregroundStyle(CloudStyle.secondary).padding(4)
                }
            }.padding(12).cloudPanel()
            transfers
        }
        .sheet(item: $model.pixeldrain) { target in
            CloudPixeldrainSheet(model: model, target: target)
        }
    }

    @ViewBuilder private func chooser(_ job: CloudJob) -> some View {
        HStack(spacing: 10) {
            CloudPoster(job: job)
            VStack(alignment: .leading, spacing: 3) {
                Text(job.title).font(CloudStyle.body.weight(.medium)).lineLimit(1)
                if let file = model.selectedFile {
                    Text([file.name, file.size.map(DownloadFormat.bytes)].compactMap { $0 }.joined(separator: " · "))
                        .lineLimit(1).truncationMode(.middle).font(CloudStyle.small).foregroundStyle(CloudStyle.secondary)
                }
            }
            Spacer(minLength: 0)
        }.padding(.bottom, 7)
        if job.item.files.count > 1 { CloudFileChooser(model: model, job: job).id(job.id).padding(.bottom, 6) }
        let pixeldrainReason = CloudPixeldrainTarget.unavailableReason(item: job.item, file: model.selectedFile)
        ForEach(CloudDestination.allCases, id: \.self) { host in
            let reason = host == .pixeldrain ? pixeldrainReason : host.unavailableReason(file: model.selectedFile)
            let selected = host == destination && reason == nil
            let hint = host == .pixeldrain ? "API key required" : (host == .onefichier ? "Under 2 GiB" : "Public link")
            Button { if destination != host { destination = host } } label: {
                HStack(spacing: 8) {
                    Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    Text(host.title).lineLimit(1)
                    Spacer(minLength: 0)
                    Text(reason ?? hint)
                        .font(CloudStyle.small).foregroundStyle(CloudStyle.secondary).lineLimit(1)
                }
                .padding(.horizontal, 7).frame(height: 34)
                .background(.white.opacity(selected ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(reason != nil)
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
        let blocked = destination == .pixeldrain ? pixeldrainReason : destination.unavailableReason(file: model.selectedFile)
        HStack {
            Spacer()
            CloudButton(title: "Send to \(destination.title)" + (destination == .pixeldrain ? "…" : ""),
                        icon: "square.and.arrow.up", style: .primary) {
                if destination == .pixeldrain { model.requestPixeldrain() }
                else { model.requestSend(destination) }
            }.disabled(!model.mayWrite || !job.isMutable || blocked != nil)
        }.padding(.top, 8)
    }

    private var transfers: some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Transfers").font(CloudStyle.body.weight(.semibold))
                Spacer()
                Text(String(model.board.extras.transfers.count)).font(CloudStyle.small)
            }
            if model.board.extras.transfersFailed {
                Text("Couldn’t load transfers. Refresh to try again.").foregroundStyle(CloudStyle.secondary)
            } else if model.board.extras.transfers.isEmpty {
                Text("No transfers reported.").foregroundStyle(CloudStyle.secondary)
            }
            ForEach(model.board.extras.transfers) { transfer in
                transferRow(transfer)
            }
        }.padding(12).cloudPanel()
    }

    private func transferRow(_ transfer: CloudTransfer) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(transfer.name ?? transfer.title).lineLimit(1).truncationMode(.middle)
            HStack(spacing: 6) {
                Text(transfer.title)
                Spacer(minLength: 0)
                Text(transfer.status.capitalized)
                if let progress = transfer.progress, transfer.running { Text(CloudText.percent(progress)) }
            }.font(CloudStyle.small).foregroundStyle(CloudStyle.secondary)
            if transfer.running, let progress = transfer.progress {
                if let size = model.board.sizesByTransfer[transfer.id],
                   let bytes = CloudText.transferBytes(size, progress) {
                    Text("≈\(DownloadFormat.bytes(bytes)) of \(DownloadFormat.bytes(size))").font(CloudStyle.small)
                }
                CloudBar(progress: progress)
            }
            if transfer.link != nil {
                CloudLinkRow(model: model, transfer: transfer, shortcuts: false)
            } else if transfer.status == "completed" {
                Text("No usable link returned.").font(CloudStyle.caption).foregroundStyle(CloudStyle.secondary)
            }
        }.padding(.top, 8)
            .overlay(alignment: .top) { CloudStyle.hairline.frame(height: 1) }
    }
}
