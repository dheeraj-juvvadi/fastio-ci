import SwiftUI

// SwiftUI port of Rare UI's delete-button (https://rareui.com).
// Copyright (c) 2026 Swami Malode. Licence notice: RareUINotice.swift.

/// The bin glyph on a 24-point grid. `wallTop` animates: the walls sink a
/// little while the lid is open.
private struct BinBody: Shape {
    var wallTop: CGFloat

    var animatableData: CGFloat {
        get { wallTop }
        set { wallTop = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        var path = Path()
        path.move(to: CGPoint(x: 19 * s, y: wallTop * s))
        path.addLine(to: CGPoint(x: 19 * s, y: 20 * s))
        path.addArc(tangent1End: CGPoint(x: 19 * s, y: 22 * s), tangent2End: CGPoint(x: 17 * s, y: 22 * s), radius: 2 * s)
        path.addLine(to: CGPoint(x: 7 * s, y: 22 * s))
        path.addArc(tangent1End: CGPoint(x: 5 * s, y: 22 * s), tangent2End: CGPoint(x: 5 * s, y: 20 * s), radius: 2 * s)
        path.addLine(to: CGPoint(x: 5 * s, y: wallTop * s))
        return path
    }
}

/// The lid and its handle; rotates about the hinge at (3, 6).
private struct BinLid: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        var path = Path()
        path.move(to: CGPoint(x: 3 * s, y: 6 * s))
        path.addLine(to: CGPoint(x: 21 * s, y: 6 * s))
        path.move(to: CGPoint(x: 8 * s, y: 6 * s))
        path.addLine(to: CGPoint(x: 8 * s, y: 4 * s))
        path.addArc(tangent1End: CGPoint(x: 8 * s, y: 2 * s), tangent2End: CGPoint(x: 10 * s, y: 2 * s), radius: 2 * s)
        path.addLine(to: CGPoint(x: 14 * s, y: 2 * s))
        path.addArc(tangent1End: CGPoint(x: 16 * s, y: 2 * s), tangent2End: CGPoint(x: 16 * s, y: 4 * s), radius: 2 * s)
        path.addLine(to: CGPoint(x: 16 * s, y: 6 * s))
        return path
    }
}

private struct CheckGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        var path = Path()
        path.move(to: CGPoint(x: 4 * s, y: 12.5 * s))
        path.addLine(to: CGPoint(x: 9.5 * s, y: 18 * s))
        path.addLine(to: CGPoint(x: 20 * s, y: 7 * s))
        return path
    }
}

private struct CrossGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        var path = Path()
        path.move(to: CGPoint(x: 6 * s, y: 6 * s))
        path.addLine(to: CGPoint(x: 18 * s, y: 18 * s))
        path.move(to: CGPoint(x: 18 * s, y: 6 * s))
        path.addLine(to: CGPoint(x: 6 * s, y: 18 * s))
        return path
    }
}

/// One round button in the confirm / keep tray.
private struct TrayCircle<Glyph: Shape>: View {
    let label: String
    let glyph: Glyph
    let tint: Color
    let diameter: CGFloat
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            glyph
                .stroke(tint, style: StrokeStyle(lineWidth: diameter * 0.075, lineCap: .round, lineJoin: .round))
                .frame(width: diameter * 0.5, height: diameter * 0.5)
                .frame(width: diameter, height: diameter)
                .background(hovered ? Theme.ink.opacity(0.16) : Theme.fill2, in: Circle())
                .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(FPressStyle())
        .onHover { hovered = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

/// A bin that opens a small confirm / keep tray in place of a dialog. The lid
/// lifts and the tray opens beside it. Confirming draws a check. Escape keeps.
struct DeleteButton: View {
    /// What deleting does, for the tooltip and VoiceOver: "Delete Dune".
    let label: String
    var size: CGFloat = 32
    let onConfirm: () -> Void
    var onCancel: () -> Void = {}

    @Environment(\.motionPolicy) private var motion
    @State private var open = false
    @State private var status: Status = .idle
    @State private var drawn: CGFloat = 0
    @State private var reset: Task<Void, Never>?

    private enum Status { case idle, deleted, kept }

    private var circle: CGFloat { (size * 0.75).rounded() }
    private var gap: CGFloat { (size * 0.1875).rounded() }
    /// Circles inset by the same margin as the tile, so the radii stay concentric.
    private var tray: CGFloat { circle * 2 + gap + (size - circle) }
    private var icon: CGFloat { (size * 0.5).rounded() }
    private var stroke: StrokeStyle { StrokeStyle(lineWidth: size / 20, lineCap: .round, lineJoin: .round) }

    var body: some View {
        HStack(spacing: 0) {
            trigger
            if open {
                trayView.transition(motion.allowsMotion ? .opacity : .identity)
            }
        }
        .frame(width: open ? size + tray : size, height: size, alignment: .leading)
        .clipShape(Capsule())
        .contentShape(Capsule())
        .fGlass(Capsule())   // same glass as the Droplets it sits beside
        .animation(motion.movement(Motion.snap), value: open)
        .onDisappear { reset?.cancel(); status = .idle; open = false }
        .onKeyPress(.escape) {
            guard open else { return .ignored }
            resolve(.kept)
            return .handled
        }
        .accessibilityElement(children: .contain)
    }

    private var trigger: some View {
        Button {
            if open { resolve(.kept) }
            else {
                reset?.cancel()
                status = .idle
                open = true
            }
        } label: {
            ZStack {
                if status == .deleted {
                    CheckGlyph()
                        .trim(from: 0, to: drawn)
                        .stroke(Theme.lamp, style: StrokeStyle(lineWidth: size / 16, lineCap: .round, lineJoin: .round))
                        .frame(width: icon, height: icon)
                        .transition(.opacity)
                        .onAppear {
                            drawn = 0
                            withAnimation(motion.movement(Motion.snap)) { drawn = 1 }
                        }
                } else {
                    ZStack {
                        BinBody(wallTop: open && motion.allowsMotion ? 13.5 : 6)
                            .stroke(style: stroke)
                        BinLid()
                            .stroke(style: stroke)
                            .rotationEffect(.degrees(open && motion.allowsMotion ? -35 : 0),
                                            anchor: UnitPoint(x: 3.0 / 24, y: 6.0 / 24))
                    }
                    .frame(width: icon, height: icon)
                    .transition(.opacity)
                }
            }
            .frame(width: size, height: size)
            .contentShape(Rectangle())
            .animation(motion.fade(0.09), value: status)
        }
        .buttonStyle(FPressStyle())
        .foregroundStyle(Theme.ink2)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityValue(status == .deleted ? "Deleted" : status == .kept ? "Kept" : "")
    }

    private var trayView: some View {
        HStack(spacing: gap) {
            TrayCircle(label: "Confirm: \(label)", glyph: CheckGlyph(), tint: Theme.lamp, diameter: circle) {
                resolve(.deleted)
            }
            TrayCircle(label: "Keep", glyph: CrossGlyph(), tint: Theme.ink2, diameter: circle) {
                resolve(.kept)
            }
        }
        .frame(width: tray, height: size)
        .background(motion.opaqueSurfaces ? Theme.surface : Color.black.opacity(0.3), in: Capsule())
    }

    private func resolve(_ next: Status) {
        open = false
        status = next
        reset?.cancel()
        if next == .deleted {
            onConfirm()
        } else {
            onCancel()
        }
        reset = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(next == .deleted ? 1400 : 600))
            guard !Task.isCancelled else { return }
            status = .idle
        }
    }
}
