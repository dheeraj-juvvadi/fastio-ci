import SwiftUI

struct CloudJobList: View {
    @ObservedObject var model: CloudWorkspace
    let width: CGFloat
    @FocusState.Binding var searchFocused: Bool
    @Environment(\.screenIsActive) private var active
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var compact: Bool { width < 700 }
    private var stacked: Bool { width < 525 }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if stacked {
                segments
                HStack(spacing: 6) { search; filter }
            } else {
                HStack(spacing: compact ? 6 : 12) {
                    segments
                    Spacer(minLength: 0)
                    search.frame(maxWidth: compact ? 164 : 240)
                    filter
                }
            }
            if model.rows.ids.isEmpty && !model.filtering {
                empty
            } else {
                listing
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var segments: some View {
        HStack(spacing: 2) {
            ForEach(CloudSegment.allCases, id: \.self) { segment in
                CloudSegmentButton(title: segment.rawValue, count: model.rows.counts[segment] ?? 0,
                                   selected: model.query.segment == segment, compact: compact) {
                    var next = model.query
                    next.segment = segment
                    model.filter(next)
                }
            }
        }
        .padding(2).background(.white.opacity(0.055), in: Capsule())
        .accessibilityElement(children: .contain).accessibilityLabel("Job filters")
    }

    private var filter: some View {
        Menu {
            Section("Provider") {
                Button { changeProvider(nil) } label: { choice("All providers", model.query.provider == nil) }
                ForEach(model.settings.cloudProviders, id: \.self) { provider in
                    Button { changeProvider(provider) } label: { choice(provider.title, model.query.provider == provider) }
                }
            }
            Section("Download type") {
                Button { changeKind(nil) } label: { choice("All types", model.query.kind == nil) }
                ForEach(kinds, id: \.self) { kind in
                    Button { changeKind(kind) } label: { choice(kind.title, model.query.kind == kind) }
                }
            }
        } label: {
            Image(systemName: model.query.kind == nil && model.query.provider == nil
                       ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                .font(.system(size: 15)).foregroundStyle(CloudStyle.secondary).frame(width: 28, height: 30)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Filter provider and download type")
        .help([model.query.provider?.title ?? "All providers", model.query.kind?.title ?? "All types"].joined(separator: " · "))
    }

    @ViewBuilder private func choice(_ name: String, _ on: Bool) -> some View {
        if on { Label(name, systemImage: "checkmark") } else { Text(name) }
    }

    private var kinds: [LibraryCloudKind] {
        model.query.provider?.kinds ?? model.settings.cloudProviders.flatMap(\.kinds)
    }

    private func changeProvider(_ provider: LibraryCloudProvider?) {
        var next = model.query
        next.provider = provider
        next.kind = nil
        model.filter(next)
    }

    private func changeKind(_ kind: LibraryCloudKind?) {
        var next = model.query
        next.kind = kind
        model.filter(next)
    }

    private var search: some View {
        HStack(spacing: 6) {
            Button { searchFocused = true } label: {
                Image(systemName: "magnifyingglass").foregroundStyle(CloudStyle.secondary)
            }
            .buttonStyle(.plain).accessibilityLabel("Find in Cloud")
            .keyboardShortcut(active && model.review == nil ? KeyboardShortcut("f", modifiers: .command) : nil)
            TextField("Search", text: Binding(get: { model.query.text }, set: { value in
                var next = model.query
                next.text = value
                model.filter(next)
            }))
            .focused($searchFocused)
            .textFieldStyle(.plain)
            .accessibilityLabel("Search cloud files and tags")
            .onSubmit { searchFocused = false }
            if !model.query.text.isEmpty {
                Button {
                    var next = model.query
                    next.text = ""
                    model.filter(next)
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(CloudStyle.secondary)
                }.buttonStyle(.plain).accessibilityLabel("Clear search")
            } else if !compact || stacked {
                Text("⌘F").font(CloudStyle.small).foregroundStyle(CloudStyle.muted).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 11).frame(height: 32)
        .background(.white.opacity(0.055), in: Capsule())
        .overlay { Capsule().strokeBorder(searchFocused ? CloudStyle.secondary : .clear) }
    }

    private var listing: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.rows.sections) { section in
                        HStack(spacing: 4) {
                            Text("\(section.id.rawValue) · \(section.jobs.count)").font(CloudStyle.caption)
                            Spacer()
                            if let bytes = section.size { Text(DownloadFormat.bytes(bytes)).font(CloudStyle.small) }
                        }
                        .foregroundStyle(CloudStyle.secondary).padding(.vertical, 9).padding(.trailing, 8)
                        .accessibilityAddTraits(.isHeader)
                        ForEach(section.jobs) { job in
                            CloudJobRow(job: job, selected: model.selection.id == job.id,
                                        linked: model.board.links[job.id] != nil, width: width,
                                        now: model.board.sampledAt) { model.pick(job.id) }
                                .id(job.id)
                        }
                    }
                }
            }
            .focusable()
            .focusEffectDisabled()
            .onChange(of: model.reveal) { _, request in
                guard let request, model.rows.offsets[request.id] != nil else { return }
                if reduceMotion { proxy.scrollTo(request.id, anchor: .center) }
                else { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(request.id, anchor: .center) } }
            }
        }
    }

    @ViewBuilder private var empty: some View {
        if model.query != CloudQuery() {
            CloudPlaceholder(title: "No matching files", symbol: "magnifyingglass", actionTitle: "Clear filters") {
                model.filter(.init())
            }
        } else if !model.board.failures.isEmpty {
            CloudPlaceholder(title: "Couldn’t load your library", symbol: "exclamationmark.icloud", actionTitle: "Refresh") {
                model.refresh()
            }
        } else if model.torbox {
            CloudPlaceholder(title: "Drop to add", message: "Magnet  ·  .torrent  ·  NZB  ·  Link",
                             symbol: "tray.and.arrow.down", actionTitle: "Add") { model.review = .init() }
                .overlay {
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(.white.opacity(0.2), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                }
        } else {
            CloudPlaceholder(title: "No files in this view")
        }
    }
}

private struct CloudJobRow: View {
    let job: CloudJob
    let selected: Bool
    let linked: Bool
    let width: CGFloat
    let now: Date
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var detail: String { linked && job.item.ready ? "Link ready" : job.status }

    var body: some View {
        Button(action: action) {
            HStack(spacing: width >= 700 ? 14 : 9) {
                CloudPoster(job: job)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(job.title).font(CloudStyle.body.weight(.medium)).layoutPriority(1)
                        if width >= 490, let year = job.media.year { Text(String(year)).font(CloudStyle.small).foregroundStyle(CloudStyle.muted) }
                    }
                    if let value = job.item.activity.fraction, !job.item.ready, job.phase != .queued {
                        CloudBar(progress: value)
                    } else {
                        Text(width < 435 && job.group != .active ? detail : job.item.name)
                            .font(CloudStyle.small).foregroundStyle(CloudStyle.muted).truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if width >= 435 {
                    HStack(spacing: 5) {
                        indicator
                        Text(detail).font(CloudStyle.caption)
                    }
                    .foregroundStyle(CloudStyle.secondary)
                    .frame(width: width >= 700 ? 150 : 114, alignment: .leading)
                }
                VStack(alignment: .trailing, spacing: 2) {
                    Text(job.sizeLabel ?? "–")
                    if width < 435 && job.group == .active { Text(job.status).font(.system(size: 10)).lineLimit(1) }
                }
                .font(CloudStyle.small).foregroundStyle(CloudStyle.secondary)
                .frame(width: width < 435 ? 94 : 70, alignment: .trailing)
                if width >= 700 {
                    Text(age).font(CloudStyle.small).foregroundStyle(CloudStyle.muted)
                        .frame(width: 50, alignment: .trailing)
                }
            }
            .lineLimit(1).padding(.horizontal, 8).frame(height: 52)
            .background {
                RoundedRectangle(cornerRadius: 12)
                    .fill(.white.opacity(selected ? 0.075 : hovering ? 0.045 : 0))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: selected)
            }
            .overlay(alignment: .bottom) { if !selected { CloudStyle.hairline.frame(height: 1) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { if hovering != $0 { hovering = $0 } }
        .help("\(job.item.name) · \(job.item.kind.provider.title) · \(detail)")
        .accessibilityLabel([job.title, job.item.kind.provider.title, detail, job.sizeLabel].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var indicator: some View {
        if job.phase == .downloading {
            Circle().fill(Theme.lamp).frame(width: 6, height: 6)
        } else if job.phase.needsAttention {
            Image(systemName: "exclamationmark.triangle").font(CloudStyle.small)
        } else if linked {
            Image(systemName: "link").font(CloudStyle.small)
        } else if job.media.watched != nil {
            Image(systemName: "checkmark").font(CloudStyle.small)
        }
    }

    private var age: String {
        guard let created = job.item.activity.created, created <= now else { return "" }
        return CloudText.duration(now.timeIntervalSince(created))
    }
}
