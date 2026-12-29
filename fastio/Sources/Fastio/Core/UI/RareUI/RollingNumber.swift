import SwiftUI

// SwiftUI port of Rare UI's animated-counter (https://rareui.com).
// Copyright (c) 2026 Swami Malode. Licence notice: RareUINotice.swift.

/// Text whose digits roll like an odometer. Each column spins the short way
/// to its new face on a lightly bouncy spring, turning up when the number
/// grows and down when it shrinks; separators and units fade in and out.
/// Pass the text already formatted: "42%", "1,204", "3.2 MB/s".
struct RollingNumber: View {
    let text: String
    var size: CGFloat = 14
    var weight: JBSWeight = .regular
    var duration: Double = 0.6

    @Environment(\.motionPolicy) private var motion
    @State private var mounted = false

    private struct Cell: Identifiable {
        let id: Int          // place counted from the right, so "99" → "100" adds a column on the left
        let char: Character
        var digit: Int? { char.wholeNumberValue }
    }

    private var cells: [Cell] {
        let chars = Array(text)
        return chars.enumerated().map { Cell(id: chars.count - 1 - $0.offset, char: $0.element) }
    }

    /// The digits read as one number; only its rise or fall matters.
    private var value: Double {
        Double(text.filter { $0.isNumber || $0 == "." }) ?? 0
    }

    private var spring: Animation? {
        motion.movement(.spring(duration: max(0.01, min(duration, 60)), bounce: 0.18))
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(cells) { cell in
                Group {
                    if motion.allowsMotion, let digit = cell.digit {
                        DigitWheel(digit: digit, value: value, rollIn: mounted,
                                   size: size, weight: weight, spring: spring)
                    } else {
                        Text(String(cell.char)).jbs(size, weight).monospacedDigit()
                            .frame(height: (size * 1.5).rounded())
                    }
                }
                .transition(motion.allowsMotion ? .opacity.animation(motion.fade(0.18)) : .identity)
            }
        }
        .animation(spring, value: text.count)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
        .onChange(of: motion.allowsMotion, initial: true) { _, enabled in mounted = enabled }
    }
}

/// One odometer column: the faces 0–9 and a trailing 0, so the wrap from 9
/// back to 0 lands on an identical face.
private struct DigitWheel: View {
    let digit: Int
    let value: Double
    let rollIn: Bool
    let size: CGFloat
    let weight: JBSWeight
    let spring: Animation?

    @State private var position: Double = 0
    @State private var goal: Int = 0
    @State private var placed = false

    private var line: CGFloat { (size * 1.5).rounded() }

    var body: some View {
        ZStack {
            // The widest face sets the width, for fonts without tabular figures.
            ForEach(0..<10, id: \.self) { Text("\($0)").jbs(size, weight).hidden() }
        }
        .frame(height: line)
        .overlay(alignment: .top) {
            VStack(spacing: 0) {
                ForEach(0..<11, id: \.self) { face in
                    Text("\(face % 10)").jbs(size, weight).frame(height: line)
                }
            }
            .modifier(WheelOffset(position: position, line: line))
        }
        .clipped()
        .mask(Self.fade)
        .onAppear {
            guard !placed else { return }
            placed = true
            if rollIn {
                // A place that appears later starts from 0 and rolls in.
                aim(at: digit, rising: true)
            } else {
                goal = digit
                position = Double(digit)
            }
        }
        .onChange(of: value) { old, new in aim(at: digit, rising: new >= old) }
    }

    /// Re-aim only when the face changed. Going down turns the wheel down.
    private func aim(at face: Int, rising: Bool) {
        guard Self.mod(goal, 10) != face else { return }
        goal = rising ? goal + Self.mod(face - goal, 10) : goal - Self.mod(goal - face, 10)
        withAnimation(spring) { position = Double(goal) }
    }

    private static func mod(_ n: Int, _ m: Int) -> Int { ((n % m) + m) % m }

    /// Eased rather than a straight ramp; a linear fade reads as a hard edge.
    private static let fade = LinearGradient(stops: [
        .init(color: .black.opacity(0), location: 0),
        .init(color: .black.opacity(0.06), location: 0.055),
        .init(color: .black.opacity(0.5), location: 0.11),
        .init(color: .black.opacity(0.94), location: 0.165),
        .init(color: .black, location: 0.22),
        .init(color: .black, location: 0.78),
        .init(color: .black.opacity(0.94), location: 0.835),
        .init(color: .black.opacity(0.5), location: 0.89),
        .init(color: .black.opacity(0.06), location: 0.945),
        .init(color: .black.opacity(0), location: 1),
    ], startPoint: .top, endPoint: .bottom)
}

/// Offsets the face stack by the wheel's position, wrapped into 0..<10 on
/// every animation frame so a long spin never runs off the stack.
private struct WheelOffset: ViewModifier, Animatable {
    var position: Double
    let line: CGFloat

    var animatableData: Double {
        get { position }
        set { position = newValue }
    }

    func body(content: Content) -> some View {
        let wrapped = position.truncatingRemainder(dividingBy: 10)
        content.offset(y: -CGFloat(wrapped < 0 ? wrapped + 10 : wrapped) * line)
    }
}
