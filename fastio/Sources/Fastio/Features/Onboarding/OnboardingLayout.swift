import SwiftUI

enum OnboardingInk {
    static let canvas = Color(hex: "0A0A0A")
    static let primary = Color(hex: "EDEDED")
    static let secondary = Color(hex: "A1A1A1")
    static let line = Color.white.opacity(0.08)
}

struct OnboardingLayout {
    let wide: Bool
    let leading: CGFloat
    let trailing: CGFloat
    let top: CGFloat
    let controls: CGFloat
    let gap: CGFloat
    let outcome: CGFloat

    init(_ size: CGSize) {
        wide = size.width >= 940
        leading = wide ? min(104, (size.width * 104 / 1440).rounded()) : 24
        trailing = wide ? 40 : 24
        top = wide ? min(150, max(84, size.height / 6)) : 80
        let available = max(0, size.width - leading - trailing)
        controls = wide ? min(520, available * 0.46) : available
        gap = wide ? min(96, available * 0.075) : 32
        outcome = wide ? max(0, available - controls - gap) : available
    }
}

struct OnboardingPage<Controls: View, Outcome: View>: View {
    let step: OnboardingStep
    let back: () -> Void
    @ViewBuilder let controls: () -> Controls
    @ViewBuilder let outcome: () -> Outcome

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let layout = OnboardingLayout(size)
            ZStack(alignment: .topLeading) {
                OnboardingInk.canvas
                if step == .account && layout.wide {
                    OnboardingMosaic()
                        .frame(width: layout.outcome + layout.trailing + 40, height: size.height)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 32) {
                        HStack(alignment: .top, spacing: layout.gap) {
                            VStack(alignment: .leading, spacing: 32) {
                                Text(step.title)
                                    .font(.system(size: layout.wide ? 44 : 36, weight: .semibold))
                                    .tracking(layout.wide ? -1.32 : -0.9)
                                    .frame(height: 48, alignment: .leading)
                                    .accessibilityAddTraits(.isHeader)
                                controls()
                            }
                            .frame(width: layout.controls, alignment: .leading)
                            if step != .account && layout.wide {
                                outcome()
                                    .frame(width: layout.outcome, alignment: .topLeading)
                                    .padding(.top, 96)
                            }
                        }
                        if !layout.wide {
                            if step == .account {
                                OnboardingMosaic().frame(width: layout.outcome, height: 280)
                            } else {
                                outcome().frame(width: layout.outcome, alignment: .leading)
                            }
                        }
                    }
                    .padding(.leading, layout.leading)
                    .padding(.top, layout.top)
                    .padding(.bottom, 52)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .id(step)
                HStack {
                    if step != .account {
                        Button(action: back) {
                            Label("Back", systemImage: "chevron.left")
                                .frame(minHeight: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut("[", modifiers: .command)
                    }
                    Spacer()
                    progress
                }
                .foregroundStyle(OnboardingInk.secondary)
                .padding(.leading, layout.leading)
                .padding(.trailing, layout.trailing)
                .frame(height: 32)
                .padding(.top, layout.wide ? 33 : 20)
            }
            .frame(width: size.width, height: size.height)
            .clipped()
        }
        .foregroundStyle(OnboardingInk.primary)
        .font(.system(size: 13))
        .preferredColorScheme(.dark)
        .onExitCommand { if step != .account { back() } }
    }

    private var progress: some View {
        HStack(spacing: 12) {
            Text("\(step.rawValue) of \(OnboardingStep.allCases.count)")
                .font(.system(size: 12, design: .monospaced))
            HStack(spacing: 6) {
                ForEach(OnboardingStep.allCases, id: \.self) { item in
                    Capsule()
                        .fill(item.rawValue <= step.rawValue ? OnboardingInk.primary : .white.opacity(0.16))
                        .frame(width: item == step ? 18 : 6, height: 6)
                }
            }
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Setup step \(step.rawValue) of \(OnboardingStep.allCases.count)")
    }
}

struct OnboardingRow: View {
    let name: String
    let fact: String
    let action: String
    var mark: String? = nil
    var primary = false
    var plain = false
    let perform: () -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: perform) {
            HStack(spacing: 12) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) {
                        label.frame(width: 200, alignment: .leading)
                        detail.fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        label
                        detail.lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(action)
                    .fontWeight(.medium)
                    .foregroundStyle(primary ? OnboardingInk.canvas : OnboardingInk.primary)
                    .padding(.horizontal, plain ? 0 : 12)
                    .frame(minHeight: 28)
                    .background(primary ? OnboardingInk.primary :
                                    (plain ? .clear : Color.white.opacity(0.10)), in: Capsule())
                    .fixedSize()
            }
            .padding(.vertical, 6)
            .frame(minHeight: 50)
            .overlay(alignment: .top) {
                if !primary { Rectangle().fill(OnboardingInk.line).frame(height: 1) }
            }
            .padding(.horizontal, 16)
            .background {
                let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                shape.fill(.white.opacity(hovering || focused ? 0.08 : primary ? 0.045 : 0))
                    .overlay { shape.strokeBorder(.white.opacity(focused ? 0.78 : primary ? 0.26 : 0)) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .focusEffectDisabled()
        .onHover { if hovering != $0 { hovering = $0 } }
        .accessibilityLabel("\(name), \(action)")
        .accessibilityValue(fact)
        .padding(.horizontal, -16)
    }

    private var label: some View {
        HStack(spacing: 10) {
            if let mark {
                Text(mark).font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(OnboardingInk.canvas)
                    .frame(width: 20, height: 20)
                    .background(OnboardingInk.primary.opacity(0.86), in: .rect(cornerRadius: 6))
                    .accessibilityHidden(true)
            }
            Text(name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
        }
    }

    private var detail: some View {
        Text(fact).monospacedDigit().foregroundStyle(OnboardingInk.secondary)
    }
}

struct OnboardingFact: View {
    let name: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(name).foregroundStyle(OnboardingInk.secondary)
            Spacer(minLength: 4)
            Text(value).monospacedDigit().multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 8)
        .frame(minHeight: 44)
        .overlay(alignment: .top) { Rectangle().fill(OnboardingInk.line).frame(height: 1) }
        .accessibilityElement(children: .combine)
    }
}

struct OnboardingActions: View {
    var title = "Continue"
    var secondary = "Skip"
    var canAdvance = true
    let advance: () -> Void
    let skip: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: advance) {
                Text(title).fontWeight(.medium)
                    .padding(.horizontal, 18).frame(minHeight: 36)
                    .foregroundStyle(OnboardingInk.canvas)
                    .background(OnboardingInk.primary, in: Capsule())
                    .contentShape(Capsule())
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!canAdvance)
            Button(action: skip) {
                Text(secondary).fontWeight(.medium).foregroundStyle(OnboardingInk.secondary)
                    .frame(minHeight: 36).contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
    }
}
