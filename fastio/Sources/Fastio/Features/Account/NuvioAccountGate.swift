// Nuvio Desktop 0.1.45-beta, GPL-3.0. SwiftUI adaptation by Fastio, 2026-12-26.
// See fastio/Notices/NuvioDesktop. AuthScreen.kt.
import SwiftUI

/// AuthScreen has a second width-based scale inside the desktop density.
struct NuvioAuthLayout: Equatable {
    let large: Bool
    let dp: CGFloat
    let scale: CGFloat
    let pane: CGFloat
    let inset: CGFloat
    let brandInset: CGFloat

    init(_ size: CGSize) {
        dp = NuvioDesktop.scale(width: size.width, height: size.height)
        let width = max(0, size.width) / dp
        large = width >= 900
        let zoom = large ? min(1.32, max(1, width / 1194)) : 1
        scale = dp * zoom
        let normalPane = min(720 * zoom, max(460 * zoom, width * 0.30))
        pane = (large ? (width < 1100 ? 460 : normalPane) : width) * dp
        inset = large ? min(96 * dp, max(48 * dp, pane * 0.14)) : min(30 * dp, pane / 8)
        brandInset = min(128 * scale, max(56 * scale, size.width * 0.055))
    }

    var fieldHeight: CGFloat { (large ? 58 : 56) * scale }
    var buttonHeight: CGFloat { (large ? 56 : 54) * scale }
    var formWidth: CGFloat { max(0, min(pane - 2 * inset, large ? pane : 342 * dp)) }
}

struct NuvioAccountGate: View {
    let firstRun: Bool
    let hasLocalProfiles: Bool
    let useLocalProfiles: () -> Void
    let openSetup: () -> Void

    private enum Panel: String, Identifiable {
        case server, link
        var id: String { rawValue }
    }
    @ObservedObject private var auth = AuthStore.shared
    @State private var panel: Panel?
    @State private var formRevision = 0
    @State private var customServer: String?

    var body: some View {
        GeometryReader { proxy in
            let layout = NuvioAuthLayout(proxy.size)
            HStack(spacing: 0) {
                if layout.large {
                    brand(layout)
                        .padding(.horizontal, layout.brandInset)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if !layout.large {
                            VStack(spacing: 14 * layout.dp) {
                                NuvioBrandMark(height: 38 * layout.dp)
                                Text(NuvioText.string("Watch your library, anywhere"))
                                    .font(NuvioDesktop.font(14 * layout.dp)).foregroundStyle(Theme.ink3)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.bottom, 64 * layout.dp)
                        }
                        NuvioCredentialForm(layout: layout, showLink: { panel = .link })
                            .id(formRevision)
                    }
                    .frame(width: layout.formWidth, alignment: .leading)
                    .padding(.top, (layout.large ? 24 : 64) * layout.dp)
                    .padding(.bottom, (layout.large ? 24 : 40) * layout.dp)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height,
                           alignment: layout.large ? .center : .top)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(width: layout.pane)
                .background(Color.white.opacity(layout.large ? 0.022 : 0))
                .overlay(alignment: .leading) {
                    if layout.large {
                        Rectangle().fill(.white.opacity(0.07)).frame(width: layout.dp).allowsHitTesting(false)
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .background { backdrop(proxy.size, large: layout.large) }
            .overlay(alignment: .topLeading) { options(layout.dp) }
        }
        .foregroundStyle(Theme.ink)
        .preferredColorScheme(.dark)
        .task(id: panel) {
            guard panel == nil, !SnapshotHarness.isActive, !IsolatedRun.isActive else { return }
            let server = await BackendConfiguration.shared.current()
            guard !Task.isCancelled else { return }
            customServer = server.isCustom ? URL(string: server.normalizedBackendURL)?.host : nil
        }
        .sheet(item: $panel, onDismiss: stopLink) { destination in
            switch destination {
            case .link:
                OnboardingDeviceLink { panel = nil }
                    .preferredColorScheme(.dark)
            case .server:
                VStack(alignment: .trailing, spacing: 12) {
                    AccountServerSection()
                    Button(NuvioText.string("Done")) { panel = nil }.keyboardShortcut(.cancelAction)
                }
                .padding(24).frame(width: 480)
                .foregroundStyle(Theme.ink).background(Theme.canvas).preferredColorScheme(.dark)
            }
        }
        .onDisappear { if panel == .link { stopLink() } }
    }

    private func stopLink() {
        if !auth.state.isLoggedIn && auth.deviceLink != .idle { auth.cancelDeviceLink() }
    }

    private func options(_ dp: CGFloat) -> some View {
        HStack(spacing: 8 * dp) {
            Menu {
                Button(NuvioText.string("Server options")) {
                    guard !SnapshotHarness.isActive, !IsolatedRun.isActive else { return }
                    // Never carry drafts across a server selection.
                    formRevision += 1
                    auth.errorMessage = nil
                    panel = .server
                }
                if hasLocalProfiles && !firstRun {
                    Button("Use profiles on this Mac", action: useLocalProfiles)
                }
                if !firstRun { Button("Guided setup", action: openSetup) }
            } label: {
                Image(systemName: "ellipsis").rotationEffect(.degrees(90))
                    .font(.system(size: 19 * dp, weight: .bold))
                    .frame(width: 40 * dp, height: 40 * dp)
                    .contentShape(Circle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(NuvioText.string("Server options"))
            .help("Server options, profiles and guided setup")
            if let customServer {
                Text(customServer).font(NuvioDesktop.font(13 * dp)).foregroundStyle(Theme.ink2)
                    .lineLimit(1).truncationMode(.middle).privacySensitive()
            }
            if firstRun {
                Button("Guided setup", action: openSetup)
                    .buttonStyle(.plain)
                    .font(NuvioDesktop.font(14 * dp, .semibold))
                    .accessibilityHint("Set up your account, profile, sources and tracking in four steps.")
            }
        }
        .padding(.leading, 12 * dp).padding(.top, 8 * dp)
        .disabled(auth.isBusy)
    }

    private func brand(_ layout: NuvioAuthLayout) -> some View {
        let scale = layout.scale
        return VStack(alignment: .leading, spacing: 0) {
            NuvioBrandMark(height: 60 * scale)
            Text(NuvioText.string("Watch your library, anywhere"))
                .font(NuvioDesktop.font(40 * scale, .semibold)).tracking(-1.2 * scale)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 440 * scale, alignment: .leading)
                .padding(.top, 32 * scale)
            Text(NuvioText.string("Sign up to sync your data across devices"))
                .font(NuvioDesktop.font(17 * scale)).foregroundStyle(Theme.ink3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 400 * scale, alignment: .leading)
                .padding(.top, 18 * scale)
        }
    }

    private func backdrop(_ size: CGSize, large: Bool) -> some View {
        let width = max(1, size.width), height = max(1, size.height)
        let radians = CGFloat(large ? 122 : 148) * .pi / 180
        let x = sin(radians), y = -cos(radians)
        let radius = (abs(width * x) + abs(height * y)) * 0.5
        let dx = x * radius / width, dy = y * radius / height
        return LinearGradient(stops: [
            .init(color: Color(hex: "21113B"), location: 0),
            .init(color: Color(hex: "21113B"), location: large ? 0.14 : 0.12),
            .init(color: Color(hex: "1A0E2F"), location: large ? 0.26 : 0.24),
            .init(color: Color(hex: "130A23"), location: large ? 0.36 : 0.34),
            .init(color: Color(hex: "0A060F"), location: large ? 0.48 : 0.44),
            .init(color: Color(hex: "050408"), location: large ? 0.60 : 0.58),
            .init(color: .black, location: large ? 0.70 : 0.64),
            .init(color: .black, location: 1)
        ], startPoint: UnitPoint(x: 0.5 - dx, y: 0.5 - dy),
           endPoint: UnitPoint(x: 0.5 + dx, y: 0.5 + dy))
    }
}
