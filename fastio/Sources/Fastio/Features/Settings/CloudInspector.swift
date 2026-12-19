import SwiftUI

struct CloudInspector: View {
    @ObservedObject var model: CloudWorkspace
    let compact: Bool
    let shortcuts: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch model.selection.panel {
            case .doctor: CloudDoctor(model: model)
            case .tidy: CloudTidyView(model: model)
            case .send: CloudSendView(model: model)
            case .item:
                if let job = model.selected {
                    CloudItemInspector(model: model, job: job, compact: compact, shortcuts: shortcuts).id(job.id)
                } else {
                    CloudDoctor(model: model)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .transition(.opacity)
        .animation(reduceMotion ? nil : .timingCurve(0.32, 0.72, 0, 1, duration: 0.2), value: model.selection.panel)
    }
}

private struct CloudItemInspector: View {
    @ObservedObject var model: CloudWorkspace
    let job: CloudJob
    let compact: Bool
    let shortcuts: Bool
    private var info: CloudActivity { job.item.activity }
    private var file: LibraryCloudFile? { model.selectedFile }
    private var link: CloudTransfer? { file.flatMap { model.board.links[job.id]?[$0.id] } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            heading.padding(.bottom, 10)
            if job.item.files.count > 1 { CloudFileChooser(model: model, job: job).padding(.bottom, 8) }
            if let link { CloudLinkRow(model: model, transfer: link, shortcuts: shortcuts).padding(.bottom, 6) }
            if job.phase == .downloading || job.phase == .stalled { progress }
            facts
            actions.padding(.top, 10)
            downloads
        }
        .padding(12).cloudPanel()
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let url = job.media.backdrop {
                GeometryReader { proxy in
                    CachedImage(url: url, targetSize: proxy.size, diskOnly: true,
                                placeholder: { fallback }, failure: { fallback })
                        .id(url).frame(width: proxy.size.width, height: proxy.size.height)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .accessibilityHidden(true)
                }
                .frame(height: compact ? 96 : 118)
            }
            HStack(alignment: .top, spacing: 10) {
                if job.media.backdrop == nil, job.media.poster != nil {
                    CloudPoster(job: job, width: 45, height: 67)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(job.title).font(CloudStyle.heading).tracking(-0.3).lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                    Text([job.facts.isEmpty ? nil : job.facts, job.sizeLabel].compactMap { $0 }.joined(separator: "  "))
                        .font(CloudStyle.mono).foregroundStyle(CloudStyle.secondary).lineLimit(2)
                }
            }.padding(.horizontal, 4)
        }
    }

    private var fallback: some View {
        ZStack {
            CloudStyle.block
            if job.media.poster != nil { CloudPoster(job: job, width: 54, height: 81) }
            else { Image(systemName: job.media.show ? "tv" : "film").foregroundStyle(CloudStyle.secondary) }
        }
    }

    @ViewBuilder private var progress: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let fraction = info.fraction {
                    Text(CloudText.percent(fraction)).font(.system(size: 27, weight: .semibold)).monospacedDigit()
                }
                if let size = job.size, let bytes = info.received, bytes > 0, bytes <= size {
                    Text("\(DownloadFormat.bytes(bytes)) of \(DownloadFormat.bytes(size))")
                        .font(CloudStyle.small).foregroundStyle(CloudStyle.secondary).lineLimit(2)
                } else if let size = job.size, let value = CloudText.transferBytes(size, info.fraction) {
                    Text("≈\(DownloadFormat.bytes(value)) of \(DownloadFormat.bytes(size))")
                        .font(CloudStyle.small).foregroundStyle(CloudStyle.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            if let fraction = info.fraction { CloudBar(progress: fraction) }
            if let samples = model.speeds[job.id], samples.count > 1 {
                CloudSpeedLine(samples: samples).frame(height: compact ? 38 : 52)
            }
        }
        .padding(.horizontal, 4).padding(.bottom, 8)
    }

    @ViewBuilder private var facts: some View {
        let slot = model.board.slots.slotByID[job.id].map { "Slot \($0)" }
        CloudFact(label: "Source", value: "\(job.item.kind.provider.title) · \(job.item.kind.title)")
        if !job.item.ready || job.phase == .seeding || job.media.watched != nil {
            CloudFact(label: "Status", value: job.phase == .stalled ? "Stalled · \(job.status)" : job.status)
        }
        if job.phase == .downloading, let eta = info.eta {
            CloudFact(label: "Estimated", value: "~\(CloudText.duration(eta)) left · \(CloudText.time(model.board.sampledAt.addingTimeInterval(eta)))")
        }
        if let expiry = info.expires, job.item.ready {
            CloudFact(label: "Cache until", value: expiry.formatted(date: .abbreviated, time: .shortened))
        }
        if job.item.ready, let run = info.run, run.end <= model.board.sampledAt {
            let times = CloudText.time(run.start) + "–" + CloudText.time(run.end)
            CloudFact(label: "Ran", value: [slot, times, CloudText.duration(run.duration)].compactMap { $0 }.joined(separator: " · "))
        } else if let date = info.created {
            CloudFact(label: "Added", value: [slot, date.formatted(date: .abbreviated, time: .shortened)].compactMap { $0 }.joined(separator: " · "))
        } else if let slot {
            CloudFact(label: "Slot", value: slot)
        }
        if let tags = job.tagLabel { CloudFact(label: "Tags", value: tags) }
        CloudFact(label: "Release", value: job.item.name)
        if let file, job.item.files.count == 1 && file.name != job.item.name {
            CloudFact(label: "File", value: file.name)
        }
        if let file, file.infected {
            CloudFact(label: "Blocked", value: "Flagged by the provider", symbol: "exclamationmark.triangle")
        }
    }

    private var actions: some View {
        HStack(spacing: compact ? 4 : 6) {
            if job.item.ready {
                CloudButton(title: "Play", icon: "play.fill", key: compact ? nil : "↵", style: .primary,
                            small: compact) { model.play() }
                    .disabled(file.map { job.item.canPlay($0) } != true || model.busy != nil || model.filtering)
                    .keyboardShortcut(shortcuts ? KeyboardShortcut(.return, modifiers: []) : nil)
                if job.item.kind.provider == .torbox {
                    CloudButton(title: "Send to", icon: "square.and.arrow.up", small: compact) { model.panel(.send) }
                        .disabled(!job.isMutable || job.item.files.isEmpty)
                        .help(job.isMutable ? "Choose a transfer destination" : "TorBox did not provide a stable download identity.")
                }
            } else if let recovery = [CloudControl.reannounce, .resume, .start].first(where: { $0.supports(job.item) }) {
                CloudButton(title: recovery.title, icon: "arrow.clockwise", style: .primary, small: compact) {
                    model.request(recovery, job: job)
                }.disabled(!job.isMutable || !model.mayWrite)
            } else if job.occupiesSlot {
                CloudButton(title: "Refresh", icon: "arrow.clockwise", small: compact) { model.refresh() }
                    .disabled(model.loading || model.busy != nil)
            }
            Spacer(minLength: 0)
            if job.item.kind.provider == .torbox {
                CloudButton(title: "Remove", key: compact ? nil : "⌫", style: .destructive, small: compact) {
                    model.request(.delete, job: job)
                }.disabled(!job.isMutable || !model.mayWrite)
                    .help(job.isMutable ? "Remove from TorBox" : "No stable TorBox ID or creation details.")
            }
        }
    }

    @ViewBuilder private var downloads: some View {
        if job.item.ready && !job.downloadable.isEmpty {
            HStack(spacing: 6) {
                if let file, job.downloadIDs.contains(file.id) {
                    CloudButton(title: "Download", icon: "arrow.down.to.line", style: .quiet, small: true) {
                        model.download(job, files: [file])
                    }
                }
                if job.downloadable.count > 1 {
                    CloudButton(title: "Download \(job.downloadable.count) videos", style: .quiet, small: true) {
                        model.download(job, files: job.downloadable)
                    }
                }
            }.padding(.top, 6).disabled(model.busy != nil)
        }
    }
}

struct CloudFileChooser: View {
    @ObservedObject var model: CloudWorkspace
    let job: CloudJob
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(job.item.files) { file in
                        Button {
                            model.pickFile(file.id)
                            expanded = false
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: file.infected ? "exclamationmark.triangle" : file.isVideo ? "film" : "doc")
                                Text(file.name).lineLimit(2).truncationMode(.middle)
                                Spacer(minLength: 1)
                                if model.board.links[job.id]?[file.id] != nil {
                                    Image(systemName: "link").accessibilityLabel("Link ready")
                                }
                                if let size = file.size { Text(DownloadFormat.bytes(size)).font(CloudStyle.small) }
                                if file.id == model.selection.fileID { Image(systemName: "checkmark") }
                            }
                            .font(CloudStyle.caption).frame(minHeight: 32).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(file.infected).help(file.name)
                    }
                }
            }
            .frame(height: min(164, CGFloat(job.item.files.count) * 40))
        } label: {
            Text(model.selectedFile?.name ?? "Choose a file · \(job.item.files.count)")
                .lineLimit(1).truncationMode(.middle).font(CloudStyle.caption)
        }
        .padding(8).background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
        .accessibilityLabel("Choose a file")
    }
}

struct CloudLinkRow: View {
    @ObservedObject var model: CloudWorkspace
    let transfer: CloudTransfer
    let shortcuts: Bool
    var body: some View {
        if let link = transfer.link {
            HStack(spacing: 6) {
                Image(systemName: "link").foregroundStyle(CloudStyle.secondary)
                Text(link.host ?? transfer.title).font(CloudStyle.small).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                CloudButton(title: "Copy", icon: "doc.on.doc", key: shortcuts ? "⌘C" : nil, small: true) {
                    model.useLink(transfer, open: false)
                }
                .keyboardShortcut(shortcuts ? KeyboardShortcut("c", modifiers: .command) : nil)
                CloudButton(title: "", icon: "arrow.up.right.square", style: .quiet, small: true) {
                    model.useLink(transfer, open: true)
                }.accessibilityLabel("Open \(transfer.title) link").help("Open link")
            }
            .padding(.leading, 10).padding(.trailing, 5).frame(height: 36)
            .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}

private struct CloudSpeedLine: View {
    let samples: [Int64]
    var body: some View {
        Canvas { context, size in
            guard samples.count > 1 else { return }
            let maximum = CGFloat(max(1, samples.max() ?? 1))
            var path = Path()
            var point = CGPoint.zero
            for (index, value) in samples.enumerated() {
                point = CGPoint(x: 3 + max(0, size.width - 6) * CGFloat(index) / CGFloat(samples.count - 1),
                                y: size.height - 3 - max(0, size.height - 6) * CGFloat(value) / maximum)
                if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            context.stroke(path, with: .color(CloudStyle.secondary), lineWidth: 1.2)
            path.addLine(to: CGPoint(x: point.x, y: size.height))
            path.addLine(to: CGPoint(x: 3, y: size.height))
            path.closeSubpath()
            context.fill(path, with: .color(.white.opacity(0.055)))
            context.fill(Path(ellipseIn: CGRect(x: point.x - 2.5, y: point.y - 2.5, width: 5, height: 5)), with: .color(Theme.lamp))
        }.accessibilityLabel("Recent download speeds, \(samples.count) readings")
    }
}
