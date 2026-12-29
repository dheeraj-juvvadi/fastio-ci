// Nuvio Desktop 0.1.45-beta, GPL-3.0. SwiftUI adaptation by Fastio, 2026-12-26.
// See fastio/Notices/NuvioDesktop. Components.kt, AuthScreen.kt, PartyScreen.kt.
import SwiftUI

/// One title row for the independent full-window destinations. Embedded
/// settings own their own chrome and scale the content once at the root.
struct NuvioFormHeader: View {
    let title: String
    let dp: CGFloat
    var showsFullscreen = true
    let back: () -> Void

    var body: some View {
        HStack(spacing: 8 * dp) {
            Button(action: back) {
                Image(systemName: "arrow.backward")
                    .font(.system(size: 21 * dp, weight: .medium))
                    .frame(width: 48 * dp, height: 48 * dp)
                    .contentShape(Circle())
            }
            .accessibilityLabel(NuvioText.string("Back"))
            .help(NuvioText.string("Back"))
            Text(NuvioText.string(title))
                .font(NuvioDesktop.font(38 * dp, .bold))
                .tracking(-1.3 * dp)
                .lineLimit(1).minimumScaleFactor(0.55)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
            if showsFullscreen {
                Button {
                    guard !IsolatedRun.isActive, !SnapshotHarness.isActive else { return }
                    NSApp.keyWindow?.toggleFullScreen(nil)
                } label: {
                    Image(systemName: "viewfinder")
                        .font(.system(size: 23 * dp, weight: .medium))
                        .frame(width: 48 * dp, height: 48 * dp)
                        .contentShape(Circle())
                }
                .accessibilityLabel(NuvioText.string("Fullscreen"))
                .help("Toggle full screen")
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.ink)
        .padding(.horizontal, 16 * dp)
        .padding(.top, 10 * dp)
        .padding(.bottom, 4 * dp)
        .background(Theme.canvas)
    }
}

struct NuvioFormButtonStyle: ButtonStyle {
    let height: CGFloat
    var secondary = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        Face(label: configuration.label, height: height, secondary: secondary,
             enabled: enabled, pressed: configuration.isPressed, highContrast: contrast == .increased)
    }

    private struct Face: View {
        let label: ButtonStyleConfiguration.Label
        let height: CGFloat
        let secondary: Bool
        let enabled: Bool
        let pressed: Bool
        let highContrast: Bool
        @State private var hovered = false
        @Environment(\.isFocused) private var focused

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: height * 0.28, style: .circular)
            let highlight = enabled && (hovered || focused)
            let border = highContrast ? 0.38 : (highlight ? 0.24 : 0.09)
            let fill = secondary ? Color.white.opacity(highlight ? 0.10 : 0.05) : Theme.accent
            let text = secondary ? Theme.ink : Theme.onSecondary
            label
                .multilineTextAlignment(.center)
                .foregroundStyle(text)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: height)
                .background(fill, in: shape)
                .overlay {
                    shape.strokeBorder(secondary ? Color.white.opacity(border) : .clear, lineWidth: 1.4)
                }
                .contentShape(shape)
                .opacity(!enabled ? (highContrast ? 0.62 : 0.38) : pressed ? 0.75 : 1)
                .brightness(highlight && !secondary ? -0.06 : 0)
                .fFocusRing(shape, isFocused: focused)
                .onHover { inside in hovered = inside }
        }
    }
}
