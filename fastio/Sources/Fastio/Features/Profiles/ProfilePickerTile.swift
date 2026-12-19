import SwiftUI

enum ProfilePickerStyle {
    static let canvas = Color(hex: "0A0A0A")
    static let ink = Color(hex: "EDEDED")
    static let secondary = Color(hex: "A1A1A1")
    static let muted = Color(hex: "8A8A8A")
    static let outline = Color(hex: "6E6E6E")
    static let badge = Color(hex: "171717")
}

struct ProfilePickerKeycap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12, design: .monospaced))
            .foregroundStyle(ProfilePickerStyle.secondary)
            .padding(.horizontal, 5)
            .frame(minWidth: 18, minHeight: 18)
            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 5))
    }
}

struct ProfilePickerTile: View {
    let profile: Profile?
    let fact: ProfilePickerProgress
    let layout: ProfilePickerLayout
    let editing: Bool
    let highlighted: Bool
    let hovering: Bool

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            face
                .accessibilityHidden(true)
                .scaleEffect(hovering && !reduceMotion ? 1.035 : 1)
                .fMotion(Motion.snap, value: hovering)
            Text(profile?.name ?? "Add")
                .font(.system(size: layout.compact ? 18 : 20, weight: .semibold))
                .tracking(-0.4)
                .foregroundStyle(profile == nil ? ProfilePickerStyle.secondary : ProfilePickerStyle.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(minHeight: layout.compact ? 22 : 24)
                .padding(.top, layout.compact ? 12 : 17)
            HStack(spacing: 0) {
                Text(fact.title)
                if let remaining = fact.remaining {
                    Text(" · \(remaining)").layoutPriority(1)
                }
            }
            .font(.system(size: 13))
            .lineLimit(1)
            .minimumScaleFactor(0.92)
            .foregroundStyle(contrast == .increased ? ProfilePickerStyle.ink : ProfilePickerStyle.muted)
            .frame(minHeight: 18)
            .padding(.top, 4)
        }
        .frame(width: layout.cellWidth)
    }

    private var face: some View {
        let size = layout.diameter
        return ZStack {
            if let profile {
                // The shared avatar draws a translucent wash of this same colour.
                // Supplying its solid base here keeps the rail and editor unchanged.
                ProfileAvatarView(profile: profile, size: size)
                    .background(Color(hex: profile.avatarColorHex), in: Circle())
                    .overlay { Circle().strokeBorder(.white.opacity(0.2), lineWidth: 0.5) }
            } else {
                Circle()
                    .strokeBorder(.white.opacity(contrast == .increased ? 0.6 : 0.2))
                    .overlay {
                        Image(systemName: "plus")
                            .font(.system(size: 18, weight: .regular))
                            .foregroundStyle(ProfilePickerStyle.secondary)
                    }
            }
        }
        .frame(width: size, height: size)
        .background {
            if highlighted { Circle().fill(ProfilePickerStyle.canvas).padding(-3) }
        }
        .overlay {
            if highlighted {
                Circle().strokeBorder(ProfilePickerStyle.ink, lineWidth: 2).padding(-5)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let profile, profile.isLocked || editing {
                Image(systemName: profile.isLocked ? "lock" : "pencil")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ProfilePickerStyle.ink)
                    .frame(width: layout.compact ? 28 : 32, height: layout.compact ? 28 : 32)
                    .background(ProfilePickerStyle.badge, in: Circle())
                    .background { Circle().fill(ProfilePickerStyle.canvas).padding(-3) }
            }
        }
    }
}

/// Keep the same field and focus identity when a resize moves a tile to a new
/// row. Measure the tallest item per row so recovery and errors can wrap.
struct ProfilePickerGrid: Layout {
    let layout: ProfilePickerLayout

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let heights = rowHeights(subviews)
        return CGSize(width: layout.pitch * CGFloat(layout.columns),
                      height: heights.reduce(0, +) + CGFloat(max(0, heights.count - 1)) * 28)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let heights = rowHeights(subviews)
        var y = bounds.minY
        for (index, view) in subviews.enumerated() {
            if index > 0, index.isMultiple(of: layout.columns) {
                y += heights[index / layout.columns - 1] + 28
            }
            view.place(at: CGPoint(x: bounds.midX + layout.centerX(at: index), y: y),
                       anchor: .top, proposal: cell)
        }
    }

    private var cell: ProposedViewSize { .init(width: layout.cellWidth, height: nil) }

    private func rowHeights(_ subviews: Subviews) -> [CGFloat] {
        var heights: [CGFloat] = []
        for (index, view) in subviews.enumerated() {
            let row = index / layout.columns
            if row == heights.count { heights.append(0) }
            heights[row] = max(heights[row], view.sizeThatFits(cell).height)
        }
        return heights
    }
}
