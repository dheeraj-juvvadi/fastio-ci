// Native browse chrome for the Nuvio desktop interface. See Notices/NuvioDesktop.
import AppKit
import SwiftUI

/// These destinations share a 48 dp first line so going between Library,
/// Downloads and the calendar never moves the window controls.
struct NuvioBrowseHeader<Trailing: View>: View {
    let title: String
    let scale: CGFloat
    var back: (() -> Void)? = nil
    var topBar = false
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 2 * scale) {
            if let back {
                NuvioBrowseIcon(symbol: "arrow.backward", title: "Back", scale: scale, primary: true, action: back)
                    .padding(.trailing, 6 * scale)
            }
            Text(NuvioText.string(title))
                .font(NuvioDesktop.font(38 * scale, .bold)).tracking(-1.2 * scale)
                .lineLimit(1).minimumScaleFactor(0.60)
                .foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            NuvioBrowseFullscreen(scale: scale)
            trailing()
        }
        .frame(height: 48 * scale)
        .padding(.horizontal, 16 * scale)
        .padding(.top, (topBar ? 92 : 10) * scale)
    }
}

struct NuvioBrowseFullscreen: View {
    let scale: CGFloat
    var body: some View {
        NuvioBrowseIcon(symbol: "viewfinder", title: "Toggle full screen", scale: scale, primary: true) {
            // Sheets belong to their presenting window. Toggling a sheet
            // rather than the document leaves fullscreen inaccessible.
            let window = NSApp.keyWindow
            (window?.sheetParent ?? window)?.toggleFullScreen(nil)
        }
    }
}

struct NuvioBrowseIcon: View {
    let symbol: String
    let title: String
    let scale: CGFloat
    var primary = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: (primary ? 21 : 19) * scale, weight: primary ? .regular : .semibold))
                .foregroundStyle(primary || hovering ? Theme.ink : Theme.ink3)
                .frame(width: 48 * scale, height: 48 * scale)
                .background(hovering ? Theme.fill2 : Color.clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { if hovering != $0 { hovering = $0 } }
        .help(NuvioText.string(title))
        .accessibilityLabel(NuvioText.string(title))
    }
}

/// Custom rows keep the active value visible even in long provider menus.
/// Leave keyboard focus and outside-click dismissal to the native popover.
struct NuvioBrowseChoice: View {
    let title: String
    let label: String
    let selected: String?
    let options: [DiscoverChipOption]
    let scale: CGFloat
    var enabled = true
    var fill = false
    let select: (String) -> Void

    @State private var expanded = false
    @State private var hovering = false
    @Environment(\.artworkIsVisible) private var visible

    private var available: Bool { enabled && !options.isEmpty }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 12 * scale, style: .circular) }

    var body: some View {
        Button { expanded = true } label: {
            HStack(spacing: 8 * scale) {
                Text(label).font(NuvioDesktop.font(14 * scale).weight(.medium)).lineLimit(1)
                if fill { Spacer(minLength: 0) }
                Image(systemName: "chevron.down")
                    .font(.system(size: 11 * scale, weight: .semibold))
                    .foregroundStyle(Theme.ink3)
            }
            .foregroundStyle(available ? Theme.ink : Theme.ink3)
            .padding(.horizontal, 12 * scale)
            .frame(height: 34 * scale)
            .background(hovering || expanded ? Theme.raised2 : Theme.surface, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain).disabled(!available)
        .onHover { if hovering != $0 { hovering = $0 } }
        .accessibilityLabel(NuvioText.string(title))
        .accessibilityValue(label)
        .help(label)
        .onChange(of: visible) { _, value in if value == false { expanded = false } }
        .onChange(of: available) { _, value in if !value { expanded = false } }
        .popover(isPresented: $expanded, arrowEdge: .bottom) {
            NuvioBrowseOptions(options: options, selected: selected, scale: scale) { key in
                expanded = false
                if options.contains(where: { $0.key == key }) { select(key) }
            }
        }
    }
}

private struct NuvioBrowseOptions: View {
    let options: [DiscoverChipOption]
    let selected: String?
    let scale: CGFloat
    let select: (String) -> Void
    @FocusState private var focused: String?
    @State private var hovered: String?

    private var width: CGFloat {
        let longest = options.map { $0.label.count }.max() ?? 0
        return max(180, min(360, CGFloat(longest) * 8.5 + 68)) * scale
    }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(options) { option in
                        row(option).id(option.key)
                    }
                }
            }
            .frame(width: width, height: CGFloat(min(7, options.count)) * 48 * scale)
            .scrollBounceBehavior(.basedOnSize)
            .padding(.vertical, 8 * scale)
            .background(Theme.raised2)
            .onAppear {
                let initial = selected.flatMap { key in options.first { $0.key == key } } ?? options.first
                guard let initial else { return }
                scroll.scrollTo(initial.key, anchor: .center)
                focused = initial.key
            }
            .onMoveCommand { direction in
                guard direction == .up || direction == .down, !options.isEmpty else { return }
                let current = options.firstIndex { $0.key == focused } ?? 0
                let next = min(options.count - 1, max(0, current + (direction == .up ? -1 : 1)))
                scroll.scrollTo(options[next].key)
                focused = options[next].key
            }
        }
    }

    private func row(_ option: DiscoverChipOption) -> some View {
        let active = selected == option.key
        let highlighted = (hovered ?? focused) == option.key
        return Button { select(option.key) } label: {
            HStack(spacing: 12 * scale) {
                Text(option.label).font(NuvioDesktop.font(14 * scale, active ? .semibold : .regular))
                    .lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                if active { Image(systemName: "checkmark").font(.system(size: 15 * scale, weight: .semibold)) }
            }
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 16 * scale).frame(height: 48 * scale)
            .background(highlighted ? Theme.fill2 : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).focused($focused, equals: option.key).focusEffectDisabled()
        .onHover { inside in
            if inside { hovered = option.key }
            else if hovered == option.key { hovered = nil }
        }
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct NuvioBrowseCard: View {
    let title: String
    let message: String
    let scale: CGFloat
    var symbol: String? = nil
    var actionLabel: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8 * scale) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 28 * scale)).foregroundStyle(Theme.ink3)
                    .accessibilityHidden(true).padding(.bottom, 8 * scale)
            }
            Text(title).font(NuvioDesktop.font(18 * scale, .semibold))
                .foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
            Text(message).font(NuvioDesktop.font(15 * scale)).foregroundStyle(Theme.ink3)
                .fixedSize(horizontal: false, vertical: true)
            if let action, let actionLabel {
                Button(action: action) {
                    NuvioBrowsePrimaryLabel(title: actionLabel, scale: scale)
                }.buttonStyle(.plain).padding(.top, 8 * scale)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18 * scale)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 20 * scale, style: .circular))
    }
}

struct NuvioBrowsePrimaryLabel: View {
    let title: String
    let scale: CGFloat
    var body: some View {
        Text(NuvioText.string(title)).font(NuvioDesktop.font(16 * scale, .semibold))
            .foregroundStyle(Theme.onSecondary)
            .lineLimit(1).minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, minHeight: 52 * scale)
            .background(Theme.accentFill, in: RoundedRectangle(cornerRadius: 16 * scale, style: .circular))
            .contentShape(Rectangle())
    }
}
