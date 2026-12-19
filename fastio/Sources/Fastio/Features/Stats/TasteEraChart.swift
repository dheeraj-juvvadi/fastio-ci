import SwiftUI

/// Keep the number of paths bounded for long series. Small histories have one
/// mark per finish. For larger histories the visible legend states the scale.
struct TasteChartScale {
    let columns: Int
    let unit: Int

    init(peak: Int) {
        unit = max(1, (peak + 98) / 99)
        let marks = (peak + unit - 1) / unit
        columns = min(9, max(3, (marks + 10) / 11))
    }

    func marks(_ count: Int) -> Int { (count + unit - 1) / unit }

    static func window(count: Int, selected: Int, capacity: Int) -> Range<Int> {
        guard count > 0, capacity > 0 else { return 0..<0 }
        let offset = max(0, min(count - capacity, selected - capacity / 2))
        return offset..<min(count, offset + capacity)
    }
}

struct TasteEraChart: View {
    let model: TasteModel
    let width: CGFloat
    @FocusState private var focused: Bool

    var body: some View {
        let eras = model.eras
        let index = model.selected
        if eras.indices.contains(index) {
            let item = eras[index]
            let capacity = min(7, max(3, Int(width / 48)))
            let range = TasteChartScale.window(count: eras.count, selected: index, capacity: capacity)
            let scale = TasteChartScale(peak: eras[range].map(\.watches).max() ?? 1)
            VStack(alignment: .leading, spacing: 12) {
                if model.mode == .overview { headline(item) }
                chart(eras, index: index, range: range, scale: scale)
                if range.count < eras.count {
                    pager(range, count: eras.count)
                }
                readout(item, eras: eras, scale: scale)
            }
        }
    }

    private func headline(_ item: TasteInterval) -> some View {
        let stacked = width < 640
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .bottom, spacing: 20))
        return layout {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    if item.current {
                        Circle().fill(Theme.lamp).frame(width: 7, height: 7).accessibilityHidden(true)
                    }
                    Text(item.current ? "Current era" : "Past era").foregroundStyle(Theme.ink2)
                }
                Text(item.label).jbs(min(62, max(36, width * 0.05)), .bold)
                    .tracking(-1.6).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
            if stacked {
                Text("\(item.watches) \(item.unit) · \(item.range)").monospacedDigit()
            } else {
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(item.watches.formatted()).jbs(min(60, width * 0.05), .semibold)
                            .tracking(-1.5).monospacedDigit()
                        Text(item.unit).jbs(17).foregroundStyle(Theme.ink2)
                    }
                    Text(item.range).foregroundStyle(Theme.ink2)
                }
                .fixedSize()
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func chart(_ eras: [TasteInterval], index: Int, range: Range<Int>, scale: TasteChartScale) -> some View {
        HStack(alignment: .bottom, spacing: width < 640 ? 4 : 12) {
            ForEach(range, id: \.self) { position in
                TasteEraColumn(item: eras[position], scale: scale, selected: index == position, width: width) {
                    model.select(position)
                    focused = true
                }
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.leftArrow) { model.select(index - 1); return .handled }
        .onKeyPress(.rightArrow) { model.select(index + 1); return .handled }
        .onKeyPress(.home) { model.select(0); return .handled }
        .onKeyPress(.end) { model.select(eras.count - 1); return .handled }
        .fFocusRing(RoundedRectangle(cornerRadius: 8), isFocused: focused)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Viewing eras")
        .accessibilityHint("Use left and right arrows to select a period.")
    }

    private func pager(_ range: Range<Int>, count: Int) -> some View {
        HStack(spacing: 12) {
            Droplet(icon: "chevron.left", size: 32, accessibilityTitle: "Show earlier eras") {
                model.select(max(0, range.lowerBound - 1))
            }
            .disabled(range.lowerBound == 0)
            Text("Eras \(range.lowerBound + 1)–\(range.upperBound) of \(count)")
                .monospacedDigit().foregroundStyle(Theme.ink2)
            Droplet(icon: "chevron.right", size: 32, accessibilityTitle: "Show later eras") {
                model.select(min(count - 1, range.upperBound))
            }
            .disabled(range.upperBound == count)
        }
    }

    private func readout(_ item: TasteInterval, eras: [TasteInterval], scale: TasteChartScale) -> some View {
        let layout = width < 920 ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 16))
        return layout {
            detail(item, eras: eras).fixedSize(horizontal: false, vertical: true)
            if width >= 920 { Spacer(minLength: 0) }
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 2).frame(width: 18, height: 7).accessibilityHidden(true)
                Text(scale.unit == 1 ? "One mark per film or episode in an era" : "Up to \(scale.unit) films or episodes per mark")
                    .font(FFont.caption)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Theme.ink2)
    }

    private func detail(_ item: TasteInterval, eras: [TasteInterval]) -> Text {
        if model.mode == .wrapped {
            let span = item.days == 1 ? "1 day" : "\(item.days) days"
            return Text("\(item.label) · \(item.watches) \(item.unit) in \(span) · \(item.range)")
        }
        if !item.examples.isEmpty { return Text("Includes · \(item.examples.joined(separator: " · "))") }
        let episodes = eras.filter(\.series).reduce(0) { $0 + $1.watches }
        let films = eras.filter { !$0.series }.reduce(0) { $0 + $1.watches }
        return Text("\(eras.count) \(eras.count == 1 ? "era" : "eras") · \(films) films and \(episodes) episodes")
    }
}

private struct TasteEraColumn: View {
    let item: TasteInterval
    let scale: TasteChartScale
    let selected: Bool
    let width: CGFloat
    let select: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: select) {
            VStack(spacing: 8) {
                Spacer(minLength: 0)
                Text(item.watches.formatted()).font(FFont.body.weight(.semibold)).monospacedDigit()
                marks
                Rectangle().fill(selected ? Theme.lamp : Theme.ink.opacity(0.12)).frame(height: 2)
                Text(width < 640 ? item.months.replacingOccurrences(of: "–", with: "\n") : item.months)
                    .font(FFont.caption).monospacedDigit()
                    .lineLimit(width < 640 ? 2 : 1, reservesSpace: true)
                    .minimumScaleFactor(0.78)
                if width >= 790 {
                    Text(item.label).font(FFont.body.weight(.semibold))
                        .lineLimit(width < 1140 ? 2 : 1, reservesSpace: true)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            .frame(height: width < 790 ? 196 : 224)
            .padding(.vertical, 4)
            .foregroundStyle(selected || hover ? Theme.ink : Theme.ink2)
            .contentShape(Rectangle())
            .background(hover ? Theme.fill : .clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hover = $0 }
        .accessibilityLabel("\(item.label), \(item.range), \(item.watches) \(item.unit)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help("\(item.label) · \(item.range) · \(item.watches) \(item.unit)")
    }

    private var marks: some View {
        let count = scale.marks(item.watches)
        let columns = scale.columns
        let rows = (count + columns - 1) / columns
        let gap: CGFloat = width < 640 ? 2 : 4
        let ink = selected ? Theme.ink : hover ? Theme.ink2 : Theme.ink.opacity(0.39)
        return Canvas { context, size in
            let cell = (size.width + gap) / CGFloat(columns)
            let markWidth = max(1, cell - gap)
            var path = Path()
            for mark in 0..<count {
                let x = CGFloat(mark % columns) * cell
                let y = size.height - 7 - CGFloat(mark / columns) * (7 + gap)
                path.addRoundedRect(in: CGRect(x: x, y: y, width: markWidth, height: 7),
                                    cornerSize: CGSize(width: min(2, markWidth / 2), height: 2))
            }
            context.fill(path, with: .color(ink))
        }
        .frame(height: max(1, CGFloat(rows) * (7 + gap) - gap))
        .padding(.horizontal, width < 640 ? 2 : 12)
        .accessibilityHidden(true)
    }
}
