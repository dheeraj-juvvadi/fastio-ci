import SwiftUI

/// Desktop service pages can have flush headings and deliberately mixed case.
/// The alternate Fastio ledger keeps its own sections and control styles.
struct ServiceSection<Content: View>: View {
    let title: String
    var flush = false
    var uppercase = true
    var caption: String? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                ServiceHeading(title: title, uppercase: uppercase)
                if let caption {
                    Text(NuvioText.string(caption))
                        .font(NuvioDesktop.font(12)).tracking(0.4)
                        .foregroundStyle(Theme.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, flush ? 0 : 24)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(SettingsRowHighlight(title: title))
    }
}

struct ServiceHeading: View {
    let title: String
    var uppercase = true

    var body: some View {
        let label = NuvioText.string(title)
        Text(uppercase ? label.uppercased() : label)
            .font(NuvioDesktop.font(12, .bold)).tracking(0.864)
            .foregroundStyle(Theme.ink3).accessibilityAddTraits(.isHeader)
    }
}

struct ServiceCard<Content: View>: View {
    var padding: CGFloat = 18
    var spacing: CGFloat = 12
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) { content() }
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 24))
            .foregroundStyle(Theme.ink).font(NuvioDesktop.font(15))
    }
}

struct ServiceNote: View {
    let text: String

    var body: some View {
        Text(NuvioText.string(text))
            .font(NuvioDesktop.font(12)).tracking(0.4).lineSpacing(2)
            .foregroundStyle(Theme.ink3)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ServiceTextField: View {
    let title: String
    @Binding var text: String
    var secret = false
    var filled = true
    @State private var revealing = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if secret && !revealing {
                    SecureField("", text: $text)
                } else {
                    TextField("", text: $text)
                }
            }
            .textFieldStyle(.plain).focused($focused)
            .accessibilityLabel(NuvioText.string(title))
            .overlay(alignment: .leading) {
                if text.isEmpty {
                    Text(NuvioText.string(title)).foregroundStyle(Theme.ink3)
                        .lineLimit(1).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            if secret {
                ServiceIconButton(symbol: revealing ? "eye.slash" : "eye",
                                  title: (revealing ? "Hide " : "Show ") + title) {
                    revealing.toggle()
                }
            }
        }
        .font(NuvioDesktop.font(15)).foregroundStyle(Theme.ink)
        .padding(.leading, 16).padding(.trailing, secret ? 6 : 16).frame(minHeight: 56)
        .background(filled ? Theme.raised : Color.clear, in: RoundedRectangle(cornerRadius: filled ? 12 : 5))
        .overlay {
            RoundedRectangle(cornerRadius: filled ? 12 : 5)
                .strokeBorder(focused ? Theme.focusRing : Theme.ink.opacity(0.12), lineWidth: focused ? 2 : 1)
                .allowsHitTesting(false)
        }
        .onDisappear { revealing = false }
    }
}

struct ServicePrimaryButton: View {
    let title: String
    var branded = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(NuvioText.string(title)).font(NuvioDesktop.font(15, .semibold))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16).padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: branded ? 48 : 52)
                .contentShape(Rectangle())
        }
        .buttonStyle(ServicePrimaryStyle(branded: branded))
    }
}

private struct ServicePrimaryStyle: ButtonStyle {
    let branded: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: branded ? 28 : 16)
        configuration.label
            .foregroundStyle(branded ? .black : Theme.palette.onSecondary)
            .background(branded ? .white : Theme.accent, in: shape)
            .overlay { shape.fill(.black.opacity(configuration.isPressed ? 0.19 : hovering ? 0.07 : 0)) }
            .opacity(enabled ? 1 : 0.38)
            .onHover { hovering = $0 }
            .fFocusRing(shape, isFocused: focused)
    }
}

struct ServiceIconButton: View {
    let symbol: String
    let title: String
    var destructive = false
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 17, weight: .medium))
                .foregroundStyle(destructive ? Color(hex: "E76C92") : Theme.ink)
                .frame(width: 40, height: 40)
                .background(Theme.ink.opacity(hovered ? 0.08 : 0), in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovered = $0 }
        .accessibilityLabel(title).help(title)
    }
}

/// The same handle works with drag, keyboard and VoiceOver. The drag carries a
/// page-local token, never a manifest URL, account value or collection payload.
struct ServiceMoveHandle: View {
    let title: String
    let token: String
    let up: Bool
    let down: Bool
    let move: (Int) -> Void

    var body: some View {
        Menu {
            Button("Move up") { move(-1) }.disabled(!up)
            Button("Move down") { move(1) }.disabled(!down)
        } label: {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 18, weight: .medium)).foregroundStyle(Theme.ink3)
                .frame(width: 40, height: 40).contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Reorder \(title)").help("Drag to reorder or choose a direction")
        .accessibilityAdjustableAction { direction in
            if direction == .increment && down { move(1) }
            if direction == .decrement && up { move(-1) }
        }
        .draggable(token) {
            Text(title).font(NuvioDesktop.font(15, .semibold))
                .padding(12).background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

struct ServiceDropTarget: ViewModifier {
    let namespace: UUID
    let move: (String) -> Bool
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .overlay {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(Theme.accent.opacity(targeted ? 0.8 : 0), lineWidth: 2)
                    .allowsHitTesting(false)
            }
            .dropDestination(for: String.self) { items, _ in
                let prefix = namespace.uuidString + "/"
                guard items.count == 1, let item = items.first, item.hasPrefix(prefix) else { return false }
                return move(String(item.dropFirst(prefix.count)))
            } isTargeted: { targeted = $0 }
    }
}
