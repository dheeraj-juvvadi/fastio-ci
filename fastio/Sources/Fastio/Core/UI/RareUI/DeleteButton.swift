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

/// Press feedback: 0.96 on a stiff spring, back on release.
private struct DeletePressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .animation(.interpolatingSpring(mass: 0.5, stiffness: 520, damping: 18), value: configuration.isPressed)
    }
}

/// Timings from the original, on its curve cubic-bezier(0.32, 0.72, 0, 1).
private enum DeleteTiming {
    static func ease(_ duration: Double) -> Animation { .timingCurve(0.32, 0.72, 0, 1, duration: duration) }
    static let width = ease(0.62)
    static let walls = ease(0.56)
    static let lid = Animation.timingCurve(0.34, 1.1, 0.64, 1, duration: 0.6)
    static let panelIn = ease(0.44).delay(0.14)
    static let panelOut = ease(0.3)
    static let swap = ease(0.22)
    static let settle = ease(0.45)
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
                .animation(.easeOut(duration: 0.15), value: hovered)
        }
        .buttonStyle(DeletePressStyle())
        .onHover { hovered = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

/// A bin that opens a small confirm / keep tray in place of a dialog. The lid
/// lifts and the tray slides out beside it; confirming draws a check, keeping
/// gives the bin a small nod. Escape keeps.
struct DeleteButton: View {
    /// What deleting does, for the tooltip and VoiceOver: "Delete Dune".
    let label: String
    var size: CGFloat = 32
    let onConfirm: () -> Void
    var onCancel: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var open = false
    @State private var status: Status = .idle
    @State private var settle: CGFloat = 1
    @State private var drawn: CGFloat = 0
    @State private var reset: Task<Void, Never>?

    private enum Status { case idle, deleted, kept }

    private var circle: CGFloat { (size * 0.75).rounded() }
    private var gap: CGFloat { (size * 0.1875).rounded() }
    /// Circles inset by the same margin as the tile, so the radii stay concentric.
    private var tray: CGFloat { circle * 2 + gap + (size - circle) }
    private var icon: CGFloat { (size * 0.5).rounded() }
    private var stroke: StrokeStyle { StrokeStyle(lineWidth: size / 20, lineCap: .round, lineJoin: .round) }

    private func timed(_ animation: Animation) -> Animation? { reduceMotion ? nil : animation }

    var body: some View {
        HStack(spacing: 0) {
            trigger
            if open {
                trayView.transition(.asymmetric(
                    insertion: .opacity.combined(with: .offset(x: -6)).animation(timed(DeleteTiming.panelIn)),
                    removal: .opacity.combined(with: .offset(x: -6)).animation(timed(DeleteTiming.panelOut))
                ))
            }
        }
        .frame(width: open ? size + tray : size, height: size, alignment: .leading)
        .clipShape(Capsule())
        .contentShape(Capsule())
        .fGlass(Capsule())   // same glass as the Droplets it sits beside
        .animation(timed(DeleteTiming.width), value: open)
        .onKeyPress(.escape) {
            guard open else { return .ignored }
            resolve(.kept)
            return .handled
        }
        .accessibilityElement(children: .contain)
    }

    private var trigger: some View {
        Button {
            if open { resolve(.kept) } else { status = .idle; open = true }
        } label: {
            ZStack {
                if status == .deleted {
                    CheckGlyph()
                        .trim(from: 0, to: drawn)
                        .stroke(Theme.lamp, style: StrokeStyle(lineWidth: size / 16, lineCap: .round, lineJoin: .round))
                        .frame(width: icon, height: icon)
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                        .onAppear {
                            drawn = 0
                            withAnimation(timed(DeleteTiming.settle)) { drawn = 1 }
                        }
                } else {
                    ZStack {
                        BinBody(wallTop: open ? 13.5 : 6)
                            .stroke(style: stroke)
                            .animation(timed(DeleteTiming.walls), value: open)
                        BinLid()
                            .stroke(style: stroke)
                            .rotationEffect(.degrees(open ? -35 : 0), anchor: UnitPoint(x: 3.0 / 24, y: 6.0 / 24))
                            .animation(timed(DeleteTiming.lid), value: open)
                    }
                    .frame(width: icon, height: icon)
                    .scaleEffect(settle)
                    .transition(.opacity)
                }
            }
            .frame(width: size, height: size)
            .animation(timed(DeleteTiming.swap), value: status)
        }
        .buttonStyle(DeletePressStyle())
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
        .background(Color.black.opacity(0.3), in: Capsule())
    }

    private func resolve(_ next: Status) {
        open = false
        status = next
        reset?.cancel()
        if next == .deleted {
            onConfirm()
        } else {
            if !reduceMotion {
                withAnimation(DeleteTiming.ease(0.2)) { settle = 0.86 } completion: {
                    withAnimation(DeleteTiming.ease(0.25)) { settle = 1 }
                }
            }
            onCancel()
        }
        reset = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(next == .deleted ? 1400 : 600))
            guard !Task.isCancelled else { return }
            status = .idle
        }
    }
}
