import SwiftUI

struct ConnectionSpeedChart: View {
    typealias F = ConnectionLedgerFormat
    let report: ConnectionLedgerReport
    let inspected: PlaybackSpeedPlay?
    @Binding var range: ConnectionLedgerRange
    @Binding var selection: UUID?
    let clear: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                ConnectionHeading("Speed")
                Spacer(minLength: 8)
                Picker("Speed history", selection: $range) {
                    ForEach(ConnectionLedgerRange.allCases, id: \.self) { option in
                        Text(option.rawValue).tag(option)
                    }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .accessibilityLabel("Speed history range")
            }.frame(minHeight: 32)
            if let median = report.median {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(F.number(median))
                        .font(.system(size: 44, weight: .semibold)).tracking(-1.3)
                        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                    Text("Mbps").font(.system(size: 20, weight: .medium))
                        .foregroundStyle(SettingsLedgerStyle.secondary)
                    Spacer(minLength: 4)
                    Text("Median of \(F.plays(report.measured))")
                        .foregroundStyle(SettingsLedgerStyle.secondary)
                        .multilineTextAlignment(.trailing)
                }
                .padding(.vertical, 16)
                .accessibilityElement(children: .combine)
                .help("Median download speed during playback. The player’s traffic may include preloading.")

                ConnectionSpeedPlot(report: report, bitrate: inspected?.bitrateMbps, selection: $selection)
                    .id(report.range)
                    .padding(.bottom, 20)
            } else {
                Text(report.plays.isEmpty ? "No plays in this period" : "No speed reading yet")
                    .font(.system(size: 22, weight: .semibold)).tracking(-0.35)
                    .padding(.top, 20)
                Text("Speed comes from active downloads during playback. Cached video alone gives no reading.")
                    .foregroundStyle(SettingsLedgerStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8).padding(.bottom, 20)
            }

            if !report.plays.isEmpty {
                summary("Stalls", detail: report.stalls == 0 ? "None observed" : "\(report.stalls) in \(F.plays(report.stalledPlays))",
                        value: F.plays(report.plays.count) + " total", warning: report.stalls > 0)
                if let play = report.slowest, let speed = play.medianMbps {
                    summary("Slowest play", detail: F.date(play.startedAt), value: F.speed(speed))
                }
                if let seconds = report.medianStart {
                    summary("Player start", detail: "Median to first frame", value: F.seconds(seconds))
                }
            }
            if let problem = report.problem {
                Text(problemText(problem)).foregroundStyle(SettingsLedgerStyle.ink)
                    .fixedSize(horizontal: false, vertical: true).padding(.vertical, 10)
                    .accessibilityLabel("History issue. \(problemText(problem))")
            }
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("On this Mac · Up to 128 plays over 30 days")
                    .foregroundStyle(SettingsLedgerStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if report.canClear {
                    Button("Clear history…", action: clear).buttonStyle(.borderless).fixedSize()
                }
            }
            .font(.system(size: 12))
            .padding(.vertical, 12)
            .connectionRule()
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func summary(_ label: String, detail: String, value: String, warning: Bool = false) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                Text(label).foregroundStyle(SettingsLedgerStyle.secondary)
                    .frame(width: 100, alignment: .leading)
                fact(detail, warning: warning).fixedSize()
                Spacer(minLength: 4)
                Text(value).font(ConnectionLedgerStyle.mono).fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(label).foregroundStyle(SettingsLedgerStyle.secondary)
                    Spacer()
                    Text(value).font(ConnectionLedgerStyle.mono)
                }
                fact(detail, warning: warning)
            }.padding(.vertical, 8)
        }
        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
        .connectionRule()
        .accessibilityElement(children: .combine)
    }

    private func fact(_ text: String, warning: Bool) -> some View {
        HStack(spacing: 6) {
            if warning { Circle().fill(ConnectionLedgerStyle.lamp).frame(width: 6, height: 6).accessibilityHidden(true) }
            Text(text).monospacedDigit()
        }
    }

    private func problemText(_ problem: PlaybackSpeedSnapshot.Problem) -> String {
        switch problem {
        case .read: "Saved history couldn’t be read. New readings stay in memory until you clear history."
        case .write: "Recent readings couldn’t be saved to this Mac."
        case .clear: "History couldn’t be cleared. Try again."
        }
    }
}

private struct ConnectionSpeedPlot: View {
    typealias F = ConnectionLedgerFormat
    let report: ConnectionLedgerReport
    let bitrate: Double?
    @Binding var selection: UUID?
    @State private var hovered: UUID?
    @Environment(\.colorSchemeContrast) private var contrast
    private let height: CGFloat = 180
    private let labelHeight: CGFloat = 24

    private var scale: Double {
        let highest = max(1, report.maximum, bitrate ?? 0)
        let step = pow(10.0, floor(log10(highest)) - 1) * 2
        let top = ceil(highest / step) * step
        return top.isFinite ? top : highest
    }

    var body: some View {
        let top = scale
        VStack(alignment: .leading, spacing: 4) {
            Text(F.number(top)).font(ConnectionLedgerStyle.mono)
                .foregroundStyle(SettingsLedgerStyle.muted).accessibilityHidden(true)
            GeometryReader { proxy in
                let width = proxy.size.width / CGFloat(max(1, report.groups.count))
                ScrollView(.horizontal) {
                    HStack(alignment: .bottom, spacing: 0) {
                        ForEach(report.groups) { group in
                            column(group, proposed: width, top: top)
                        }
                    }
                    .overlay {
                        if let bitrate, bitrate > 0 {
                            GeometryReader { plot in
                                let y = 12 + height * (1 - CGFloat(bitrate / top))
                                Path { line in
                                    line.move(to: CGPoint(x: 0, y: y))
                                    line.addLine(to: CGPoint(x: plot.size.width, y: y))
                                }
                                .stroke(SettingsLedgerStyle.secondary, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                            }
                            .allowsHitTesting(false)
                        }
                    }
                }
                .defaultScrollAnchor(.trailing)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
            .frame(height: 12 + height + labelHeight + 6)

            if let bitrate, bitrate > 0 {
                HStack(spacing: 8) {
                    Path { line in
                        line.move(to: CGPoint(x: 0, y: 4))
                        line.addLine(to: CGPoint(x: 18, y: 4))
                    }
                    .stroke(SettingsLedgerStyle.secondary, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    .frame(width: 18, height: 8)
                    Text("\(F.speed(bitrate)) · Selected stream estimate")
                }
                .font(ConnectionLedgerStyle.mono).foregroundStyle(SettingsLedgerStyle.secondary)
            }
            if report.stalledPlays > 0 {
                HStack(spacing: 6) {
                    Circle().fill(ConnectionLedgerStyle.lamp).frame(width: 6, height: 6)
                    Text("Playback stalled")
                }
                .font(.system(size: 12)).foregroundStyle(SettingsLedgerStyle.secondary)
            }
        }
    }

    private func column(_ group: ConnectionLedgerReport.Group, proposed: CGFloat, top: Double) -> some View {
        let compact = report.range == .month
        let gap: CGFloat = compact ? 2 : 4
        let count = CGFloat(group.plays.count)
        let minimum = max(compact ? 14 : 48, count * (compact ? 11 : 16) + (compact ? 4 : 10))
        let width = max(proposed, minimum)
        let available = width - (compact ? 4 : 10) - max(0, count - 1) * gap
        let barWidth = min(18, available / max(1, count))
        return VStack(spacing: 0) {
            HStack(alignment: .bottom, spacing: gap) {
                ForEach(group.plays) { play in
                    if let mbps = play.medianMbps {
                        bar(play, mbps: mbps, width: barWidth, top: top)
                    }
                }
            }
            .frame(width: width, height: height + 12, alignment: .bottom)
            Group {
                if compact {
                    let day = Calendar.current.component(.day, from: group.id)
                    Text(day == 1 || day.isMultiple(of: 5) ? String(day) : "")
                } else {
                    Text(group.label)
                }
            }
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(SettingsLedgerStyle.secondary)
            .frame(width: width, height: labelHeight)
            .accessibilityHidden(true)
        }
    }

    private func bar(_ play: PlaybackSpeedPlay, mbps: Double, width: CGFloat, top: Double) -> some View {
        let label = "\(F.date(play.startedAt)) · \(F.speed(mbps)) · \(F.stalls(play.stalls))"
        let highlighted = selection == play.id || hovered == play.id
        let opacity = highlighted ? 0.7 : (contrast == .increased ? 0.48 : 0.22)
        let fill = play.stalls > 0 ? SettingsLedgerStyle.ink : Color.white.opacity(opacity)
        return Button {
            if selection != play.id { selection = play.id }
        } label: {
            UnevenRoundedRectangle(topLeadingRadius: 3, topTrailingRadius: 3)
                .fill(fill)
                .frame(width: width, height: max(1, height * CGFloat(mbps / top)))
                .overlay(alignment: .top) {
                    if play.stalls > 0 {
                        Circle().fill(ConnectionLedgerStyle.lamp).frame(width: 6, height: 6).offset(y: -10)
                    }
                }
                .frame(width: width, height: height + 12, alignment: .bottom)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside && hovered != play.id { hovered = play.id }
            else if !inside && hovered == play.id { hovered = nil }
        }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityHint("Show this play in Buffering doctor")
        .accessibilityAddTraits(selection == play.id ? .isSelected : [])
    }
}
