// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// PosterCustomizationSettingsPage.kt. See fastio/Notices/NuvioDesktop.
import SwiftUI

/// Compose FlowRow uses the natural width of each translated label.
struct NuvioPresetFlow: Layout {
    struct Plan: Equatable {
        let size: CGSize
        let boxes: [CGRect]

        init(width: CGFloat?, sizes: [CGSize], gap: CGFloat = 8) {
            let limit = width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? CGFloat.greatestFiniteMagnitude
            var x: CGFloat = 0
            var y: CGFloat = 0
            var rowHeight: CGFloat = 0
            var widest: CGFloat = 0
            var frames = [CGRect]()
            for size in sizes {
                let cellWidth = min(size.width, limit)
                if x > 0 && x + cellWidth > limit {
                    y += rowHeight + gap
                    rowHeight = 0
                    x = 0
                }
                let cell = CGRect(x: x, y: y, width: cellWidth, height: size.height)
                frames.append(cell)
                rowHeight = max(rowHeight, size.height)
                widest = max(widest, cell.maxX)
                x = cell.maxX + gap
            }
            boxes = frames
            self.size = CGSize(width: widest, height: y + rowHeight)
        }
    }

    private func plan(_ width: CGFloat?, subviews: Subviews) -> Plan {
        let sizes = subviews.map { cell in
            let ideal = cell.sizeThatFits(.unspecified)
            if let width, width > 0, width < ideal.width {
                return cell.sizeThatFits(ProposedViewSize(width: width, height: nil))
            }
            return ideal
        }
        return Plan(width: width, sizes: sizes)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        plan(proposal.width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = plan(bounds.width, subviews: subviews).boxes
        for (cell, frame) in zip(subviews, frames) {
            cell.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

struct NuvioPosterOptionRow<Value: Hashable>: View {
    let title: String
    let options: [(String, Value)]
    @Binding var value: Value

    var body: some View {
        let name = options.first { $0.1 == value }?.0 ?? "Custom"
        VStack(alignment: .leading, spacing: 10) {
            Text("\(NuvioText.string(title)) (\(NuvioText.string(name)))")
                .font(NuvioDesktop.font(15).weight(.medium)).foregroundStyle(Theme.ink)
            NuvioPresetFlow {
                ForEach(options, id: \.1) { name, choice in
                    NuvioChoiceChip(label: name, selected: value == choice) {
                        if choice != value { value = choice }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(SettingsRowHighlight(title: title))
    }
}

/// The same outlined control is used on Home, Details, posters and depth.
struct NuvioChoiceChip: View {
    let label: String
    let selected: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .circular)
        Button(action: action) {
            HStack(spacing: 5) {
                if differentiate && selected {
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).accessibilityHidden(true)
                }
                Text(NuvioText.string(label)).font(NuvioDesktop.font(14, .semibold))
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(selected ? Theme.ink : contrast == .increased ? Theme.ink2 : Theme.ink3)
            .padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 34)
            .background(selected ? Theme.accent.opacity(0.14) : hovering ? Theme.fill : .clear, in: shape)
            .overlay {
                shape.strokeBorder(selected ? Theme.focusRing.opacity(0.80) :
                    contrast == .increased || hovering ? Theme.ink3 : Theme.numeralOutline, lineWidth: selected ? 1.5 : 1)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain).focusEffectDisabled().focused($focused)
        .fFocusRing(shape, isFocused: focused)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .animation(NuvioDesktop.standard(150, reduced: reduced), value: selected)
    }
}
