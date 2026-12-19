import SwiftUI

/// Eighteen weeks of watching at a glance: one column per week, one cell per
/// day, brighter where more titles or episodes were played. The grid ripples
/// in column by column when it first appears; hovering a day names it below.
/// Inspired by Rare UI's github-activity study; drawn and timed for Fastio.
struct WatchActivityGrid: View {
    let dates: [Date]
    var weeks = 18

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false
    @State private var hovered: Date?

    private let cell: CGFloat = 11
    private let gap: CGFloat = 3
    private var calendar: Calendar { Calendar.current }

    private var counts: [Date: Int] {
        var out: [Date: Int] = [:]
        for date in dates { out[calendar.startOfDay(for: date), default: 0] += 1 }
        return out
    }

    /// Columns of seven days, oldest first, ending with the current week.
    private var columns: [[Date]] {
        let today = calendar.startOfDay(for: Date())
        guard let thisWeek = calendar.dateInterval(of: .weekOfYear, for: today)?.start,
              let first = calendar.date(byAdding: .weekOfYear, value: -(weeks - 1), to: thisWeek) else { return [] }
        return (0..<weeks).map { week in
            (0..<7).compactMap { day in calendar.date(byAdding: .day, value: week * 7 + day, to: first) }
        }
    }

    var body: some View {
        let counts = self.counts
        let columns = self.columns
        let today = calendar.startOfDay(for: Date())
        let active = counts.keys.filter { day in columns.first?.first.map { day >= $0 } ?? false }.count
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: gap) {
                ForEach(Array(columns.enumerated()), id: \.offset) { index, days in
                    VStack(spacing: gap) {
                        ForEach(days, id: \.self) { day in
                            square(day, count: counts[day] ?? 0, future: day > today)
                        }
                    }
                    .scaleEffect(shown ? 1 : 0.6)
                    .opacity(shown ? 1 : 0)
                    .animation(reduceMotion ? .easeOut(duration: 0.12)
                               : .spring(duration: 0.45, bounce: 0.25).delay(Double(index) * 0.022),
                               value: shown)
                }
            }
            caption(active: active, counts: counts)
        }
        .onAppear { shown = true }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Watched on \(active) days in the last \(weeks) weeks")
    }

    private func square(_ day: Date, count: Int, future: Bool) -> some View {
        let level = count == 0 ? 0 : min(4, count)
        let opacity = [0.0, 0.32, 0.52, 0.76, 1.0][level]
        return RoundedRectangle(cornerRadius: 3, style: .continuous)
            .fill(level == 0 ? Theme.fill2 : Theme.lamp.opacity(opacity))
            .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous)
                .stroke(Theme.ink.opacity(hovered == day ? 0.7 : 0), lineWidth: 1))
            .frame(width: cell, height: cell)
            .opacity(future ? 0.25 : 1)
            .onHover { inside in
                withAnimation(.easeOut(duration: 0.12)) {
                    if inside { hovered = day } else if hovered == day { hovered = nil }
                }
            }
    }

    private func caption(active: Int, counts: [Date: Int]) -> some View {
        let text: String
        if let hovered {
            let count = counts[hovered] ?? 0
            let day = hovered.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
            text = count == 0 ? "\(day) · nothing watched" : "\(day) · \(count) \(count == 1 ? "title" : "titles")"
        } else {
            text = active == 0 ? "Nothing watched in the last \(weeks) weeks" : "Watched on \(active) days in the last \(weeks) weeks"
        }
        return Text(text)
            .jbs(12, .regular)
            .foregroundStyle(Theme.ink3)
            .monospacedDigit()
            .contentTransition(reduceMotion ? .identity : .numericText())
            .id(hovered == nil)
            .transition(.opacity.combined(with: .offset(y: 4)))
            .animation(.easeOut(duration: 0.15), value: hovered)
    }
}
