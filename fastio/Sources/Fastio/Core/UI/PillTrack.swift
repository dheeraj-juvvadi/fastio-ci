import SwiftUI

/// A row of single-choice pills whose selected fill glides to the new choice
/// instead of blinking off one pill and on at the next. The ink capsule
/// stretches across on a light spring and the labels cross-fade their colour
/// as it passes, so the eye follows the selection.
///
/// Apply to the container that holds the pills, keyed by the selection:
///
///     HStack { ForEach(tabs) { FilterPill(…) } }.pillTrack(selectedTab)
private struct PillTrackModifier<Value: Equatable>: ViewModifier {
    let value: Value
    @Namespace private var track
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .environment(\.fPillTrack, track)
            .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(duration: 0.38, bounce: 0.18),
                       value: value)
    }
}

private struct PillTrackKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    /// Set by `pillTrack(_:)`; selected pills inside draw a shared, gliding fill.
    var fPillTrack: Namespace.ID? {
        get { self[PillTrackKey.self] }
        set { self[PillTrackKey.self] = newValue }
    }
}

extension View {
    /// Lets the selected pill's fill glide between pills when `value` changes.
    func pillTrack<Value: Equatable>(_ value: Value) -> some View {
        modifier(PillTrackModifier(value: value))
    }

    /// The selected fill for one pill. Inside a pill track it is a single
    /// shared capsule, so it moves rather than fades.
    @ViewBuilder
    func pillTrackFill<S: Shape>(_ shape: S, isOn: Bool, track: Namespace.ID?) -> some View {
        if let track {
            background {
                if isOn {
                    shape.fill(Theme.ink).matchedGeometryEffect(id: "fastio-pill-track", in: track)
                }
            }
        } else {
            self
        }
    }
}
