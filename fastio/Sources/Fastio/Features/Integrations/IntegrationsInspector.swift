import SwiftUI

struct IntegrationsInspector: View {
    let timeline: IntegrationsTimeline?
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            IntegrationsHeading(title: timeline?.heading ?? "Scrobbles") {
                if let timeline, !timeline.recent.isEmpty {
                    Text(summary(timeline)).monospacedDigit()
                        .foregroundStyle(SettingsLedgerStyle.muted)
                }
            }
            if let timeline, !timeline.recent.isEmpty {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(timeline.lanes) { lane in
                        laneView(lane, in: timeline)
                    }
                }
                axis(timeline)
                let amount = expanded ? timeline.recent.count : min(8, timeline.recent.count)
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(timeline.recent.prefix(amount)) { event in eventRow(event) }
                    if timeline.recent.count > 8 {
                        Button(expanded ? "Show less" : "Show all \(timeline.recent.count) entries") {
                            expanded.toggle()
                        }
                        .buttonStyle(.plain).foregroundStyle(SettingsLedgerStyle.secondary)
                        .padding(.vertical, 12)
                    }
                }
            } else {
                Text(timeline == nil ? "Loading scrobbles…" : "No scrobbles recorded for this profile in this session.")
                    .foregroundStyle(SettingsLedgerStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 14).overlay(alignment: .top) { divider }
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(SettingsLedgerStyle.ink)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func summary(_ timeline: IntegrationsTimeline) -> String {
        let noun = timeline.sent == 1 ? "event" : "events"
        let pending = timeline.pending == 0 ? "" : " · \(timeline.pending) pending"
        return "\(timeline.sent) \(noun) sent · \(timeline.failed) failed" + pending
    }

    private var divider: some View {
        Rectangle().fill(SettingsLedgerStyle.line).frame(height: 1)
    }

    private func laneView(_ lane: IntegrationsTimeline.Lane, in timeline: IntegrationsTimeline) -> some View {
        let ink = SettingsLedgerStyle.ink
        let warning = Theme.lamp
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(lane.title).fontWeight(.medium).lineLimit(1).help(lane.title)
                Spacer(minLength: 8)
                if let percent = lane.percent {
                    Text("\(percent)%").monospacedDigit().foregroundStyle(SettingsLedgerStyle.secondary)
                }
            }
            Canvas { context, size in
                let usable = max(0, size.width - 6)
                func x(_ date: Date) -> CGFloat { 3 + usable * timeline.fraction(date) }
                for interval in lane.intervals {
                    let left = x(interval.start)
                    let width = max(1, x(interval.end) - left)
                    let box = CGRect(x: left, y: 3, width: width, height: 6)
                    context.fill(Path(roundedRect: box, cornerRadius: 3), with: .color(ink))
                }
                for event in lane.marks {
                    let center = x(event.at)
                    if event.outcome != .sent {
                        let dot = Path(ellipseIn: CGRect(x: center - 3, y: 3, width: 6, height: 6))
                        if event.outcome == .failed {
                            context.fill(dot, with: .color(warning))
                        } else {
                            context.stroke(dot, with: .color(ink), lineWidth: 1)
                        }
                    } else if event.action == .stop {
                        context.fill(Path(CGRect(x: center - 1, y: 0, width: 2, height: 12)), with: .color(ink))
                    } else {
                        context.fill(Path(ellipseIn: CGRect(x: center - 3, y: 3, width: 6, height: 6)), with: .color(ink))
                    }
                }
            }
            .frame(height: 12).accessibilityHidden(true)
        }
        .padding(.vertical, 10)
        .frame(minHeight: 56)
        .overlay(alignment: .top) { divider }
        .accessibilityElement(children: .combine)
    }

    private func axis(_ timeline: IntegrationsTimeline) -> some View {
        GeometryReader { geometry in
            let ticks = timeline.visibleTicks(width: Double(geometry.size.width))
            ForEach(ticks, id: \.self) { tick in
                Text(Self.time(tick)).font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(SettingsLedgerStyle.muted)
                    .position(x: min(max(19, geometry.size.width * timeline.fraction(tick)),
                                     max(19, geometry.size.width - 19)), y: 12)
            }
        }
        .frame(height: 48).accessibilityHidden(true)
    }

    private func eventRow(_ event: IntegrationsEvent) -> some View {
        HStack(spacing: 12) {
            Text(Self.time(event.at)).font(.system(size: 12, design: .monospaced))
                .foregroundStyle(SettingsLedgerStyle.secondary)
            Text(eventDescription(event)).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(eventDescription(event))
            IntegrationsStatus(event.provider.displayName, event.outcome == .sent ? .on :
                event.outcome == .pending ? .off : .issue)
        }
        .padding(.vertical, 5).frame(minHeight: 40)
        .overlay(alignment: .top) { divider }
        .accessibilityElement(children: .combine)
    }

    private func eventDescription(_ event: IntegrationsEvent) -> String {
        var parts = [event.action.rawValue.capitalized, event.title]
        if event.action == .stop, let percent = event.percent { parts.append("\(percent)%") }
        if event.deliveries > 1 {
            parts.append(event.deliveries == 2 ? "1 update" : "\(event.deliveries - 1) updates")
        }
        if event.outcome == .failed { parts.append("Failed") }
        if event.outcome == .pending { parts.append("Pending") }
        return parts.joined(separator: " · ")
    }

    static func time(_ date: Date) -> String {
        let time = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", time.hour ?? 0, time.minute ?? 0)
    }
}
