// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// See fastio/Notices/NuvioDesktop. ProfileSelectionScreen.kt and ProfileMeshBackground.kt.
import SwiftUI

struct NuvioProfileAvatar: View {
    let profile: Profile
    let size: CGFloat
    var color: Color { Color(hex: profile.avatarColorHex) }

    var body: some View {
        ZStack {
            Circle().fill(color.opacity(0.15))
            if let source = ProfileAssetURL.validated(profile.avatarURL ?? ""), let url = URL(string: source) {
                AsyncImage(url: url) { phase in
                    if let image = phase.image { image.resizable().scaledToFill() }
                    else { initial }
                }
            } else { initial }
        }
        .frame(width: size, height: size).clipShape(Circle()).accessibilityLabel(profile.name)
    }

    private var initial: some View {
        Circle().strokeBorder(color.opacity(0.40), lineWidth: size * 0.02)
            .overlay {
                if let initial = profile.name.first {
                    Text(String(initial).uppercased()).font(NuvioDesktop.font(size * 0.38, .bold)).foregroundStyle(color)
                } else {
                    Image(systemName: "person.fill").font(.system(size: size * 0.46)).foregroundStyle(color)
                }
            }
    }
}

struct NuvioProfileMetrics: Equatable {
    let scale: CGFloat
    let tablet: Bool
    let cells: Int
    let width: CGFloat
    let columns: Int

    init(size: CGSize, profiles: Int, editing: Bool) {
        scale = NuvioDesktop.scale(width: size.width, height: size.height)
        tablet = size.width / scale >= 768
        cells = profiles + (editing && profiles < Profile.maxProfiles ? 1 : 0)
        columns = tablet ? max(1, cells) : (size.width >= 368 ? 2 : 1)
        let row = CGFloat(columns * 150 + (columns - 1) * 20 + 8) * scale
        width = max(1, min(row, size.width - 48 * scale))
    }

    static func delay(index: Int) -> Double { 0.15 + Double(index) * 0.08 }
}

struct NuvioProfileChooser: View {
    typealias Item = ProfilePickerState.Item
    @Binding var state: ProfilePickerState
    let perform: (ProfilePickerState.Action) -> Void
    @ObservedObject private var settings = Settings.shared
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @FocusState private var focus: Item?
    @FocusState private var manageFocus: Bool
    @State private var hover: UUID?
    @State private var appeared = false

    private var profiles: [Profile] { settings.profiles }
    private var items: [Item] {
        if state.editing { return ProfilePickerState.items(profiles) }
        return profiles.map { .profile($0.id) }
    }

    private var colorProfile: Profile? {
        if let hover, let selected = profiles.first(where: { $0.id == hover }) { return selected }
        return settings.activeProfile ?? profiles.first
    }

    var body: some View {
        GeometryReader { proxy in
            let layout = NuvioProfileMetrics(size: proxy.size, profiles: profiles.count, editing: state.editing)
            let dp = layout.scale
            ZStack {
                NuvioProfileBackdrop(profile: settings.activeProfile, color: Color(hex: colorProfile?.avatarColorHex ?? "1E88E5"),
                                     opaque: opaque, reduced: reduced)
                ScrollView {
                    VStack(spacing: 0) {
                        heading(layout)
                        choices(layout)
                        manage(dp).padding(.top, (layout.tablet ? 28 : 48) * dp)
                    }
                    .padding(.top, layout.tablet ? 0 : 60)
                    .padding(.bottom, layout.tablet ? 0 : 32)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: layout.tablet ? .center : .top)
                }
                .scrollIndicators(.hidden)
                .disabled(state.challenge != nil)
                .accessibilityHidden(state.challenge != nil)
                if let challenge = state.challenge, let profile = profiles.first(where: challenge.matches) {
                    pin(challenge, profile: profile, dp: dp)
                }
                if state.challenge != nil || state.editing {
                    NuvioControllerHints(tab: .home, context: state.challenge != nil ? .pin : .profile, scale: dp)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .allowsHitTesting(false)
                }
            }
        }
        .foregroundStyle(Theme.ink).preferredColorScheme(.dark)
        .onAppear {
            reconcile()
            if !appeared { appeared = true }
        }
        .onChange(of: profiles) { _, _ in reconcile() }
        .onChange(of: state.challenge?.id) { _, id in
            if id == nil { reconcile() }
            else if hover != nil { hover = nil }
        }
        .onChange(of: focus) { _, item in
            if let item, state.challenge == nil && state.selection != item { state.selection = item }
        }
        .onKeyPress(characters: .decimalDigits, phases: .down) { key in
            guard state.challenge == nil, key.modifiers.intersection([.command, .option, .control, .shift]).isEmpty,
                  let item = ProfilePickerState.shortcut(key.characters, profiles: profiles) else { return .ignored }
            choose(item)
            return .handled
        }
        .onKeyPress("e") {
            guard state.challenge == nil else { return .ignored }
            toggleEdit()
            return .handled
        }
        .onExitCommand(perform: back)
    }

    private func heading(_ layout: NuvioProfileMetrics) -> some View {
        let dp = layout.scale
        return VStack(spacing: (layout.tablet ? 22 : 18) * dp) {
            NuvioBrandMark(height: (layout.tablet ? 42 : 34) * dp)
            Text(NuvioText.string("Who's watching?")).font(NuvioDesktop.font(30 * dp, .bold))
                .accessibilityAddTraits(.isHeader)
        }
        .padding(.bottom, (layout.tablet ? 28 : 48) * dp)
        .opacity(appeared || reduced ? 1 : 0).offset(y: appeared || reduced ? 0 : 20)
        .animation(NuvioDesktop.tween(600, reduced: reduced), value: appeared)
    }

    @ViewBuilder private func choices(_ layout: NuvioProfileMetrics) -> some View {
        let dp = layout.scale
        if layout.tablet {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 20 * dp) {
                        tiles(layout)
                    }
                    .padding(.horizontal, 4 * dp)
                    .padding(.vertical, 5 * dp)
                }
                .frame(width: layout.width)
                .scrollIndicators(.hidden)
                .onChange(of: focus) { _, next in
                    if let next {
                        withAnimation(NuvioDesktop.tween(220, reduced: reduced)) { proxy.scrollTo(next, anchor: .center) }
                    }
                }
            }
        } else {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(150 * dp), spacing: 20 * dp), count: layout.columns),
                      alignment: .center, spacing: 20 * dp) { tiles(layout) }
            .frame(width: layout.width)
        }
    }

    private func tiles(_ layout: NuvioProfileMetrics) -> some View {
        let choices = items
        return ForEach(Array(choices.enumerated()), id: \.element) { index, item in
            let profile = profiles.first { item == .profile($0.id) }
            Button { choose(item) } label: {
                NuvioProfileTile(profile: profile, editing: state.editing, scale: layout.scale)
            }
            .buttonStyle(NuvioProfilePress())
            .focusEffectDisabled().focused($focus, equals: item)
            .fFocusRing(RoundedRectangle(cornerRadius: 20 * layout.scale), isFocused: focus == item)
            .onHomeHover { inside in
                guard let id = profile?.id, state.challenge == nil else { return }
                if inside && hover != id { hover = id }
                else if !inside && hover == id { hover = nil }
            }
            .onKeyPress(.return) { choose(item); return .handled }
            .onMoveCommand { direction in move(direction, index: index, layout: layout) }
            .accessibilityLabel(profile?.name ?? "Add profile")
            .accessibilityValue(profile?.isLocked == true ? "PIN required" : "")
            .accessibilityIdentifier(profile == nil ? "profile-picker-add" : "profile-picker-\(index + 1)")
            .modifier(NuvioProfileEntrance(index: index, reduced: reduced))
            .id(item)
        }
    }

    private func manage(_ dp: CGFloat) -> some View {
        Button(action: toggleEdit) {
            Text(NuvioText.string(state.editing ? "Done" : "Manage Profiles")).font(NuvioDesktop.font(15 * dp, .semibold))
                .foregroundStyle(state.editing ? Theme.accent : Theme.ink2)
                .padding(.horizontal, 24 * dp).padding(.vertical, 10 * dp)
                .background(state.editing ? Theme.accent.opacity(0.15) : Color.clear, in: Capsule())
                .overlay { Capsule().strokeBorder(state.editing ? Theme.accent.opacity(0.4) : Theme.ink2.opacity(0.3), lineWidth: dp) }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain).focusEffectDisabled().focused($manageFocus).fFocusRing(Capsule(), isFocused: manageFocus)
        .onKeyPress(.upArrow) { focus = state.selection ?? items.first; return .handled }
        .opacity(appeared || reduced ? 1 : 0)
        .animation(NuvioDesktop.tween(500, reduced: reduced)?.delay(0.3), value: appeared)
    }

    private func pin(_ challenge: ProfilePickerState.Challenge, profile: Profile, dp: CGFloat) -> some View {
        ZStack {
            Color.black.opacity(0.72).ignoresSafeArea().onTapGesture(perform: back)
            GeometryReader { proxy in
                ScrollView {
                    pinContents(challenge, profile: profile, dp: dp)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .transition(.opacity)
    }

    private func pinContents(_ challenge: ProfilePickerState.Challenge, profile: Profile, dp: CGFloat) -> some View {
        VStack(spacing: 0) {
                Text(NuvioText.string("Enter PIN")).font(NuvioDesktop.font(30 * dp, .bold))
                    .accessibilityAddTraits(.isHeader)
                Text(profile.name).font(NuvioDesktop.font(16 * dp)).foregroundStyle(Theme.ink2)
                    .lineLimit(2).multilineTextAlignment(.center).padding(.top, 4 * dp)
                ProfilePickerPIN(profile: profile, number: (profiles.firstIndex(of: profile) ?? 0) + 1,
                                 onSubmit: { digits in
                    guard !Task.isCancelled, state.challenge?.id == challenge.id,
                          let current = profiles.first(where: challenge.matches) else { return false }
                    let verified = try await ProfileChoice.verify(current, pin: digits)
                    guard !Task.isCancelled,
                          let action = state.complete(challenge.id, accepted: verified, in: profiles) else { return false }
                    perform(action)
                    return true
                }, onCancel: back, layout: .dialog(dp))
                .id(challenge.id)
            }
            .padding(28 * dp).frame(maxWidth: 350 * dp)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 24 * dp))
            .overlay(alignment: .topTrailing) {
                Button(action: back) {
                    Image(systemName: "xmark").font(.system(size: 13 * dp, weight: .semibold))
                        .frame(width: 36 * dp, height: 36 * dp).contentShape(Circle())
                }
                .buttonStyle(.plain).foregroundStyle(Theme.ink3)
                .accessibilityLabel("Cancel PIN entry")
                .padding(8 * dp)
            }
    }

    private func move(_ direction: MoveCommandDirection, index: Int, layout: NuvioProfileMetrics) {
        let next: Int
        switch direction {
        case .up: next = index - layout.columns
        case .down: next = index + layout.columns
        case .left: next = index - 1
        case .right: next = index + 1
        @unknown default: return
        }
        let choices = items
        if choices.indices.contains(next) { focus = choices[next] }
        else if direction == .down { manageFocus = true }
    }

    private func choose(_ item: Item) {
        guard state.challenge == nil, item != .add || state.editing else { return }
        if let action = state.choose(item, in: profiles) { perform(action) }
    }

    private func reconcile() {
        state.reconcile(profiles, active: settings.activeProfileID)
        guard state.challenge == nil else { return }
        if !state.editing && state.selection == .add { state.selection = items.first }
        if focus != state.selection { focus = state.selection }
    }

    private func toggleEdit() {
        guard state.challenge == nil else { return }
        state.editing.toggle()
        reconcile()
    }

    private func back() {
        if state.challenge != nil { state.cancelPIN() }
        else if state.editing { toggleEdit() }
    }
}

private struct NuvioProfileTile: View {
    let profile: Profile?
    let editing: Bool
    let scale: CGFloat

    var body: some View {
        VStack(spacing: 12 * scale) {
            ZStack {
                if let profile {
                    if profile.avatarURL != nil { Circle().fill(Color(hex: profile.avatarColorHex).opacity(0.2)) }
                    NuvioProfileAvatar(profile: profile, size: 100 * scale)
                } else {
                    Circle().strokeBorder(Theme.ink2.opacity(0.4), lineWidth: 2 * scale)
                        .frame(width: 100 * scale, height: 100 * scale)
                        .overlay { Image(systemName: "plus").font(.system(size: 36 * scale)).foregroundStyle(Theme.ink2) }
                }
            }
            .frame(width: 110 * scale, height: 110 * scale)
            .overlay(alignment: .bottomTrailing) {
                if let profile, editing || profile.isLocked {
                    let size: CGFloat = (editing ? 34 : 30) * scale
                    Image(systemName: editing ? "pencil" : "lock.fill").font(.system(size: (editing ? 16 : 14) * scale))
                        .foregroundStyle(editing ? Theme.palette.onSecondary : Theme.ink2)
                        .frame(width: size, height: size)
                        .background(editing ? Theme.accent : Theme.raised, in: Circle())
                        .overlay { Circle().strokeBorder(Theme.canvas, lineWidth: 2 * scale) }
                }
            }
            Text(profile?.name ?? NuvioText.string("Add Profile")).font(NuvioDesktop.font(16 * scale, .semibold))
                .foregroundStyle(Theme.ink).lineLimit(1).truncationMode(.tail)
        }
        .padding(8 * scale).frame(width: 150 * scale).contentShape(RoundedRectangle(cornerRadius: 20 * scale))
    }
}

private struct NuvioProfilePress: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduced
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed && !reduced ? 0.95 : 1)
    }
}

private struct NuvioProfileEntrance: ViewModifier {
    let index: Int
    let reduced: Bool
    @State private var appeared = false
    func body(content: Content) -> some View {
        let delay = NuvioProfileMetrics.delay(index: index)
        return content
            .opacity(appeared || reduced ? 1 : 0)
            .animation(NuvioDesktop.tween(450, reduced: reduced)?.delay(delay), value: appeared)
            .scaleEffect(appeared || reduced ? 1 : 0.85)
            .offset(y: appeared || reduced ? 0 : 30)
            .animation(NuvioDesktop.tween(500, reduced: reduced)?.delay(delay), value: appeared)
            .onAppear { if !appeared { appeared = true } }
    }
}

private struct NuvioProfileBackdrop: View {
    let profile: Profile?
    let color: Color
    let opaque: Bool
    let reduced: Bool

    var body: some View {
        GeometryReader { geometry in
            let side = max(geometry.size.width, geometry.size.height)
            ZStack {
                Color.black
                if !opaque {
                    RadialGradient(stops: stops(.black.mix(with: color, by: 0.58, in: .perceptual),
                                                [(0, 0.46), (0.38, 0.2), (0.72, 0.05)]),
                                   center: UnitPoint(x: -0.08, y: -0.02), startRadius: 0, endRadius: side * 0.70)
                    RadialGradient(stops: stops(color, [(0, 0.24), (0.44, 0.09), (0.78, 0.02)]),
                                   center: UnitPoint(x: 0.16, y: 0.18), startRadius: 0, endRadius: side * 0.46)
                    RadialGradient(stops: stops(color.mix(with: Theme.accent, by: 0.32, in: .perceptual),
                                                [(0, 0.16), (0.5, 0.05)]),
                                   center: UnitPoint(x: 0.90, y: 0.12), startRadius: 0, endRadius: side * 0.36)
                    RadialGradient(stops: stops(color.mix(with: Theme.accentVariant, by: 0.28, in: .perceptual),
                                                [(0, 0.08), (0.52, 0.03)]),
                                   center: UnitPoint(x: 0.28, y: 0.40), startRadius: 0, endRadius: side * 0.28)
                    if let source = ProfileAssetURL.validated(profile?.backgroundURL ?? ""), let url = URL(string: source) {
                        AsyncImage(url: url) { image in
                            image.resizable().scaledToFill().frame(width: geometry.size.width, height: geometry.size.height)
                                .clipped().overlay(.black.opacity(0.28)).transition(.opacity)
                        } placeholder: { Color.clear }
                    }
                }
            }
            .animation(NuvioDesktop.tween(520, reduced: reduced), value: color)
        }
        .ignoresSafeArea().accessibilityHidden(true).allowsHitTesting(false)
    }

    private func stops(_ color: Color, _ values: [(CGFloat, Double)]) -> [Gradient.Stop] {
        values.map { .init(color: color.opacity($0.1), location: $0.0) } + [.init(color: .clear, location: 1)]
    }
}
