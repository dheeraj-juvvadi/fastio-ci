import SwiftUI

struct CloudTimeline: View {
    @ObservedObject var model: CloudWorkspace
    let width: CGFloat
    let short: Bool
    @Environment(\.screenIsActive) private var active
    private var compact: Bool { width < 1040 }
    private var narrow: Bool { width < 660 }
    private var plan: CloudSlotPlan { model.board.slots }
    private var labelWidth: CGFloat { narrow ? 86 : compact ? 106 : 128 }
    private var rowHeight: CGFloat { short ? 49 : 56 }
    private var visibleRows: Int { min(plan.lanes.count, short ? 2 : 3) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if plan.lanes.isEmpty {
                Text(plan.incomplete ? "Slot activity unavailable" : "No reported slot activity")
                    .foregroundStyle(CloudStyle.secondary).frame(height: 48)
            } else if active && model.live {
                TimelineView(.periodic(from: .now, by: 60)) { tick in
                    plot(CloudWindow(now: tick.date, range: model.range, compact: compact))
                }
            } else {
                plot(CloudWindow(now: model.board.sampledAt, range: model.range, compact: compact))
            }
            if !plan.queue.isEmpty { queue }
            if active && model.live && model.loaded {
                EpisodeAutomationCloudQueue(model: model, labelWidth: labelWidth)
            }
            footer
        }
        .padding(.horizontal, narrow ? 12 : 16).padding(.vertical, short ? 10 : 13)
        .cloudPanel()
    }

    private var header: some View {
        HStack(spacing: 9) {
            Text("Slots").font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Text(plan.summary).font(CloudStyle.mono).foregroundStyle(CloudStyle.secondary).lineLimit(1)
            if !narrow && !plan.queue.isEmpty {
                Text("·  \(plan.queue.count) queued").font(CloudStyle.small).foregroundStyle(CloudStyle.muted)
            }
            Spacer(minLength: 2)
            HStack(spacing: 2) {
                ForEach(CloudRange.allCases, id: \.self) { range in
                    CloudSegmentButton(title: "\(range.hours(compact: compact))h",
                                       selected: range == model.range, compact: narrow, small: true) {
                        if model.range != range { model.range = range }
                    }
                }
            }
            .padding(2).background(.white.opacity(0.05), in: Capsule())
            .accessibilityLabel("Timeline range")
        }
        .help("Lanes are assigned from reported TorBox activity. Slot numbers are local to this view.")
    }

    private func plot(_ window: CloudWindow) -> some View {
        let height = CGFloat(visibleRows) * rowHeight
        return GeometryReader { proxy in
            let track = max(1, proxy.size.width - labelWidth)
            let nowX = CGFloat(window.fraction(window.now)) * track
            VStack(spacing: 0) {
                ruler(window, width: track, nowX: nowX)
                    .padding(.leading, labelWidth)
                ZStack(alignment: .topLeading) {
                    ForEach(window.ticks, id: \.self) { tick in
                        CloudStyle.hairline.frame(width: 1, height: height)
                            .offset(x: labelWidth + CGFloat(window.fraction(tick)) * track)
                    }
                    if plan.lanes.count > visibleRows {
                        ScrollView(.vertical) { lanes(window, width: track) }
                            .frame(height: height)
                    } else {
                        lanes(window, width: track)
                    }
                    Theme.lamp.frame(width: 1, height: height)
                        .offset(x: labelWidth + nowX).allowsHitTesting(false).accessibilityHidden(true)
                }
                .frame(width: proxy.size.width, height: height, alignment: .topLeading)
            }
        }
        .frame(height: height + 20)
    }

    private func ruler(_ window: CloudWindow, width: CGFloat, nowX: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            ForEach(window.ticks, id: \.self) { tick in
                let x = CGFloat(window.fraction(tick)) * width
                let origin = min(max(0, width - 42), max(0, x - 21))
                if abs(origin + 21 - nowX) > 50 && (!narrow || tick == window.start || tick == window.end) {
                    Text(CloudText.time(tick)).font(CloudStyle.small)
                        .foregroundStyle(CloudStyle.muted).offset(x: origin)
                }
            }
            Text(CloudText.time(window.now)).font(CloudStyle.small.weight(.medium))
                .offset(x: nowX + 48 < width ? nowX + 4 : max(0, nowX - 42))
                .accessibilityLabel("Now, \(CloudText.time(window.now))")
        }
        .frame(width: width, height: 20, alignment: .leading)
    }

    private func lanes(_ window: CloudWindow, width: CGFloat) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(plan.lanes) { lane in
                HStack(spacing: 0) {
                    laneLabel(lane).frame(width: labelWidth, alignment: .leading)
                    ZStack(alignment: .leading) {
                        ForEach(lane.runs) { run in
                            if let span = window.span(run), let job = model.board.byID[run.id] {
                                let start = CGFloat(span.start) * width
                                let available = CGFloat(span.end - span.start) * width
                                let length = min(width - start, max(run.ended == nil ? 7 : 1, available - 3))
                                CloudRunButton(job: job, run: run, width: max(1, length),
                                               projection: CGFloat(span.forecast) * width,
                                               linked: model.board.links[run.id] != nil,
                                               selected: model.selection.id == run.id) {
                                    model.pick(run.id, reveal: true)
                                }
                                .offset(x: start)
                            }
                        }
                    }
                    .frame(width: width, height: rowHeight, alignment: .leading)
                    .clipped()
                }
                .frame(height: rowHeight)
                .overlay(alignment: .top) { CloudStyle.hairline.frame(height: 1) }
            }
        }
    }

    @ViewBuilder private func laneLabel(_ lane: CloudSlotPlan.Lane) -> some View {
        let job = lane.occupant.flatMap { model.board.byID[$0] }
        VStack(alignment: .leading, spacing: 1) {
            Text("Slot \(lane.id)").font(CloudStyle.small).foregroundStyle(CloudStyle.muted)
            if let job {
                Button { model.pick(job.id, reveal: true) } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(job.title).font(CloudStyle.body.weight(.medium))
                        HStack(spacing: 4) {
                            if job.phase == .downloading {
                                Circle().fill(Theme.lamp).frame(width: 6, height: 6)
                            } else if job.phase == .stalled {
                                Image(systemName: "exclamationmark.triangle").font(.system(size: 10))
                            }
                            Text(laneStatus(job)).font(CloudStyle.small)
                        }.foregroundStyle(CloudStyle.secondary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).help("\(job.title) · \(job.status)")
            } else {
                Text(plan.incomplete || plan.capacity == nil ? "Unknown" : "Free")
                    .font(CloudStyle.caption).foregroundStyle(CloudStyle.secondary)
            }
        }.lineLimit(1).padding(.trailing, 9)
    }

    private func laneStatus(_ job: CloudJob) -> String {
        if job.phase == .downloading, let speed = job.item.activity.speed {
            return DownloadFormat.bytes(speed) + "/s"
        }
        return job.status
    }

    private var queue: some View {
        HStack(spacing: 0) {
            Text("Queued · \(plan.queue.count)").font(CloudStyle.small).foregroundStyle(CloudStyle.secondary)
                .frame(width: labelWidth, alignment: .leading)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 6) {
                    ForEach(plan.queue, id: \.self) { id in
                        if let job = model.board.byID[id] {
                            Button { model.pick(id, reveal: true) } label: {
                                HStack(spacing: 7) {
                                    CloudPoster(job: job, width: 15, height: 22)
                                    Text(job.title).lineLimit(1).font(CloudStyle.caption)
                                }
                                .padding(.leading, 4).padding(.trailing, 9).frame(height: 30)
                                .background(model.selection.id == id ? CloudStyle.selected : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 8))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 8)
                                        .strokeBorder(model.selection.id == id ? CloudStyle.ink : .white.opacity(0.3),
                                                      style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                }
                            }
                            .buttonStyle(.plain).accessibilityLabel("Queued, \(job.title)")
                            .accessibilityAddTraits(model.selection.id == id ? .isSelected : [])
                        }
                    }
                }
            }.frame(height: 31)
        }
    }

    @ViewBuilder private var footer: some View {
        if let id = plan.stalled, let job = model.board.byID[id] {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle").font(CloudStyle.caption)
                Text(stallSummary(job)).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
                if job.isMutable {
                    CloudButton(title: narrow ? "Remove" : "Remove \(job.media.title)", style: .destructive, small: true) {
                        model.request(.delete, job: job)
                    }
                    .disabled(!model.mayWrite)
                    .frame(maxWidth: narrow ? 80 : 250, alignment: .trailing)
                } else {
                    CloudButton(title: "Review", style: .quiet, small: true) { model.pick(id, reveal: true) }
                }
            }
            .font(CloudStyle.caption).foregroundStyle(CloudStyle.secondary)
            .padding(.top, 5)
            .overlay(alignment: .top) { CloudStyle.hairline.frame(height: 1) }
        } else if plan.omittedLanes > 0 || plan.omittedRuns > 0 {
            Text("Additional downloads appear in the list.").font(CloudStyle.small).foregroundStyle(CloudStyle.secondary)
        } else if plan.used == 0 && !plan.incomplete && plan.capacity != nil &&
                    plan.queue.isEmpty && model.board.extras.queueFailures.isEmpty {
            Text("No active downloads · Queue empty").font(CloudStyle.small).foregroundStyle(CloudStyle.muted)
        }
    }

    private func stallSummary(_ job: CloudJob) -> String {
        let slot = plan.slotByID[job.id].map { "Slot \($0)" } ?? job.title
        var facts = [slot, job.status]
        if !plan.incomplete, let capacity = plan.capacity, plan.used >= capacity,
           let first = plan.queue.first, let waiting = model.board.byID[first], !narrow {
            facts.append("\(waiting.title) is waiting for a slot")
        }
        return facts.joined(separator: " · ")
    }
}

private struct CloudRunButton: View {
    let job: CloudJob
    let run: CloudRun
    let width: CGFloat
    let projection: CGFloat
    let linked: Bool
    let selected: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .leading) {
                background
                HStack(spacing: 6) {
                    if width >= 26 { CloudPoster(job: job, width: 20, height: 28) }
                    if width >= 68 {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(job.title).font(CloudStyle.caption.weight(.medium))
                                .foregroundStyle(selected || run.ended == nil ? CloudStyle.ink : CloudStyle.secondary)
                            Text(detail).font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(CloudStyle.muted)
                        }
                        .lineLimit(1)
                        Spacer(minLength: 0)
                        if width >= 126 && (linked || job.phase == .stalled) {
                            Image(systemName: linked ? "link" : "exclamationmark.triangle").font(CloudStyle.small)
                        }
                    }
                }
                .padding(.leading, 4).padding(.trailing, width < 68 ? 0 : 7)
            }
            .frame(width: width, height: 36, alignment: .leading)
            .overlay(alignment: .bottomLeading) {
                if run.ended == nil, let fraction = job.item.activity.fraction, job.phase == .downloading {
                    CloudBar(progress: fraction)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(selected ? CloudStyle.ink : .white.opacity(hovering ? 0.4 : 0.09),
                                  lineWidth: selected ? 1.5 : 1)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: selected)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { if hovering != $0 { hovering = $0 } }
        .help("\(job.title) · \(detail)")
        .accessibilityLabel("\(job.title), \(detail)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var background: some View {
        ZStack(alignment: .trailing) {
            (selected ? CloudStyle.selected : CloudStyle.block)
            if job.phase == .stalled || projection > 0 {
                let stalled = job.phase == .stalled
                Canvas { context, size in
                    var path = Path()
                    let step: CGFloat = stalled ? 11 : 5
                    for x in stride(from: -size.height, to: size.width, by: step) {
                        path.move(to: CGPoint(x: x, y: size.height))
                        path.addLine(to: CGPoint(x: x + (stalled ? size.height : 0), y: 0))
                    }
                    context.stroke(path, with: .color(.white.opacity(stalled ? 0.045 : 0.09)), lineWidth: stalled ? 5 : 2)
                }
                .frame(width: stalled ? width : min(width, projection))
                .background(.black.opacity(0.25))
                .accessibilityHidden(true)
            }
        }
    }

    private var detail: String {
        if let end = run.ended { return CloudText.time(run.started) + "–" + CloudText.time(end) }
        if job.phase == .stalled {
            if let date = job.item.activity.created { return "Added \(CloudText.time(date)) · \(job.status)" }
            return job.status
        }
        if let eta = job.item.activity.eta, job.phase == .downloading {
            let percent = job.item.activity.fraction.map(CloudText.percent) ?? job.phase.rawValue
            return "\(percent) · ~\(CloudText.duration(eta))"
        }
        return job.status
    }
}
