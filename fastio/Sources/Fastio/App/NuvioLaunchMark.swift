// Nuvio Desktop 0.1.45-beta, GPL-3.0. Adapted by Fastio, 2026-12-26.
// See fastio/Notices/NuvioDesktop. LaunchScreen.kt, LaunchAnimation.kt and splash.json.
import SwiftUI

struct NuvioBrandMark: View {
    let height: CGFloat
    var body: some View {
        HStack(spacing: height * 0.17) {
            FastioMark(size: height)
            Text("Fastio").font(NuvioDesktop.font(height * 0.91, .bold)).tracking(-height * 0.035)
                .foregroundStyle(Theme.ink)
        }
        .frame(height: height)
        .accessibilityElement(children: .ignore).accessibilityLabel("Fastio")
    }
}

/// Only the loading phase owns the launch mark. Readiness never waits for it.
/// The flame and the Fastio letters replace the original wordmark artwork.
struct NuvioLaunchMark: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var started = false
    @State private var showActivity = false

    var body: some View {
        GeometryReader { geometry in
            let dp = NuvioDesktop.scale(width: geometry.size.width, height: geometry.size.height)
            ZStack {
                mark
                if showActivity {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .controlSize(.large)
                        .tint(Theme.accent)
                        .scaleEffect(40.0 / 32.0)
                        .frame(width: 40, height: 40)
                        .offset(y: (49 + 40) / 2.0 + 24)
                        .transition(.opacity)
                }
            }
            .frame(width: 220, height: 220)
            .scaleEffect(dp)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: reduced) {
            // Cancelled automatically when the gate is ready. Neither the
            // animation nor the delayed spinner may hold up the next screen.
            guard !showActivity else { return }
            do { try await Task.sleep(for: .milliseconds(reduced ? 700 : 1900)) }
            catch { return }
            guard !Task.isCancelled else { return }
            withAnimation(NuvioDesktop.tween(300, reduced: reduced)) { showActivity = true }
        }
        .accessibilityElement(children: .ignore).accessibilityLabel("Starting Fastio")
    }

    private var mark: some View {
        ZStack {
            if reduced {
                NuvioBrandMark(height: 49)
            } else {
                ZStack {
                    FastioMark(size: 42)
                        .modifier(NuvioSymbolMotion(frame: started ? 72 : 0))
                    HStack(spacing: -1) {
                        ForEach(Array("Fastio".enumerated()), id: \.offset) { index, letter in
                            let frame = [31, 35, 39, 41, 43, 46][index]
                            Text(String(letter))
                                .font(NuvioDesktop.font(39, .bold)).foregroundStyle(Theme.ink)
                                .opacity(started ? 1 : 0)
                                .animation(.linear(duration: 1 / 60).delay(Double(frame) / 60), value: started)
                        }
                    }
                    .offset(x: 26)
                }
                .frame(width: 220, height: 220)
                .onAppear {
                    guard !started else { return }
                    withAnimation(.linear(duration: 1.2)) { started = true }
                }
            }
        }
    }
}

private struct NuvioSymbolMotion: AnimatableModifier {
    var frame: CGFloat
    var animatableData: CGFloat {
        get { frame }
        set { frame = newValue }
    }

    func body(content: Content) -> some View {
        let pose = NuvioLaunchPose.at(frame: frame)
        return content.scaleEffect(pose.scale).offset(x: pose.offset)
    }
}

struct NuvioLaunchPose {
    let scale: CGFloat
    let offset: CGFloat

    static func at(frame: CGFloat) -> Self {
        let t = min(71, max(0, frame.isFinite ? frame : 0))
        let i = Int(t)
        let j = min(71, i + 1)
        let f = t - CGFloat(i)
        let scale = sizes[i] + (sizes[j] - sizes[i]) * f
        let x = positions[i] + (positions[j] - positions[i]) * f
        return Self(scale: scale / 100, offset: (x - 768) * 220 / 1536)
    }
    private static let positions: [CGFloat] = [
        717.5, 718.18, 720.08, 722.99, 726.72, 731.06, 735.94, 740.82,
        745.7, 750.24, 754.78, 758.51, 761.42, 763.32, 764.0, 763.73,
        762.83, 761.93, 760.7, 759.47, 758.24, 757.01, 756.505, 756.0,
        758.5, 764.45, 771.55, 777.5, 780.0, 774.22, 759.77, 741.0,
        713.88, 675.01, 629.69, 583.22, 540.89, 508.0, 480.91, 453.3,
        426.43, 401.6, 380.06, 363.1, 351.99, 348.0, 348.19, 348.835,
        349.48, 350.57, 351.66, 352.75, 353.84, 354.93, 356.02, 356.665,
        357.31, 357.323, 357.335, 357.348, 357.361, 357.373, 357.386, 357.399,
        357.411, 357.424, 357.437, 357.449, 357.462, 357.475, 357.487, 357.5,
    ]
    private static let sizes: [CGFloat] = [
        324.9, 324.21, 322.31, 319.46, 315.94, 312.0, 306.6, 298.9,
        289.47, 278.86, 267.62, 256.38, 245.65, 236.0, 226.62, 216.55,
        206.115, 195.68, 185.57, 176.14, 167.73, 160.67, 155.31, 152.0,
        150.33, 149.29, 148.37, 147.0, 144.36, 140.995, 137.63, 134.02,
        130.305, 126.59, 123.05, 119.81, 117.0, 114.37, 111.63, 108.89,
        106.27, 103.88, 101.82, 100.22, 99.17, 98.8, 98.863, 98.927,
        98.99, 99.13, 99.27, 99.41, 99.55, 99.69, 99.787, 99.883,
        99.98, 99.981, 99.983, 99.984, 99.985, 99.987, 99.988, 99.989,
        99.991, 99.992, 99.993, 99.995, 99.996, 99.997, 99.999, 100.0,
    ]
}
