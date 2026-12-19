import SwiftUI

// MARK: - Shared page chrome

struct ScreenHeader: View {
    let title: String
    var subtitle: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.asTitle)
                .jbs(30, .bold).tracking(-0.6)
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityAddTraits(.isHeader)
            if let subtitle {
                Text(subtitle)
                    .font(FFont.caption)
                    .foregroundStyle(Theme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct EmptyStateView: View {
    let symbol: String
    let title: String
    var message: String? = nil

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(FFont.display.weight(.regular))
                .foregroundStyle(Theme.ink3)
                .accessibilityHidden(true)
            Text(title)
                .font(FFont.section)
                .foregroundStyle(Theme.ink)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            if let message {
                Text(message)
                    .font(FFont.body)
                    .foregroundStyle(Theme.ink2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }
}

/// Standard padded page container for a tab screen.
struct ScreenScaffold<Content: View>: View {
    let header: ScreenHeader
    @ViewBuilder var content: () -> Content

    var body: some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 24) {
                header
                content()
            }
            .padding(.leading, 24)
            .padding(.trailing, geometry.size.width + 76 < 1280 ? 32 : 48)
            .padding(.top, 56)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.canvas)
    }
}

struct ScreenChrome<Trailing: View>: View {
    let title: String
    let subtitle: String?
    let trailing: Trailing

    init(title: String, subtitle: String? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .bottom, spacing: 16) {
                header
                Spacer(minLength: 16)
                FGlassGroup { trailing }
                    .fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 16) {
                header
                FGlassGroup { trailing }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var header: some View {
        ScreenHeader(title: title, subtitle: subtitle)
    }
}

extension ScreenChrome where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil) {
        self.init(title: title, subtitle: subtitle) { EmptyView() }
    }
}

/// Back button for pushed screens. The system one lives in the window
/// toolbar, which `pushedScreenChrome()` hides.
struct BackDroplet: View {
    var action: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Droplet(icon: "chevron.left", size: 36, accessibilityTitle: "Back") {
            if let action { action() } else { dismiss() }
        }
    }
}

extension View {
    /// A pushed screen otherwise brings back the window toolbar as an opaque
    /// band across the top holding the system back button. Pair with a
    /// `BackDroplet` inside the screen.
    func pushedScreenChrome() -> some View {
        navigationBarBackButtonHidden(true)
            .toolbarVisibility(.hidden, for: .windowToolbar)
    }
}
