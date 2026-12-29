import SwiftUI

/// Full-window launch picker. The switcher and embedded settings editor keep
/// their own navigation, search targets and confirmation behaviour.
struct ProfilePickerView: View {
    typealias Item = ProfilePickerState.Item
    @Binding var state: ProfilePickerState
    let perform: (ProfilePickerState.Action) -> Void

    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var appearance = AppearanceStore.shared
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var facts: [UUID: ProfilePickerProgress] = [:]
    @State private var hover: Item?
    @FocusState private var focus: Item?
    @AccessibilityFocusState private var reading: Item?

    private var items: [Item] { ProfilePickerState.items(settings.profiles) }
    private var readableProfiles: [Profile] {
        settings.profiles.filter { profile in
            let home = settings.perProfile[profile.id.uuidString]?.home
            return ProfilePickerProgress.privateCaption(for: profile, home: home) == nil
        }
    }
    private var protectedID: UUID? { state.challenge?.profile.id }
    private var selection: Item? { protectedID.map(Item.profile) ?? focus ?? state.selection }

    var body: some View {
        if Theme.isNuvio {
            NuvioProfileChooser(state: $state, perform: perform)
        } else { legacy }
    }

    private var legacy: some View {
        GeometryReader { geometry in
            let layout = ProfilePickerLayout(width: geometry.size.width, height: geometry.size.height,
                                             count: items.count)
            VStack(spacing: 0) {
                choices(layout)
                ProfilePickerFooter(count: settings.profiles.count, editing: state.editing,
                                    prompting: state.challenge != nil,
                                    remember: appearance.settings.rememberLastProfile,
                                    toggleEdit: toggleEdit, back: back)
            }
            .background { backdrop }
        }
        .foregroundStyle(ProfilePickerStyle.ink)
        .preferredColorScheme(.dark)
        .onAppear { reconcile() }
        .onChange(of: settings.profiles) { _, _ in reconcile() }
        .onChange(of: focus) { _, item in
            guard state.challenge == nil, let item, state.selection != item else { return }
            state.selection = item
        }
        .onChange(of: state.challenge?.id) { _, next in
            if next == nil {
                focus = state.selection
                reading = state.selection
            } else if hover != nil {
                hover = nil
            }
        }
        .onKeyPress(characters: .decimalDigits, phases: .down) { press in
            guard state.challenge == nil,
                  press.modifiers.intersection([.command, .option, .control, .shift]).isEmpty,
                  let item = ProfilePickerState.shortcut(press.characters, profiles: settings.profiles)
            else { return .ignored }
            choose(item)
            return .handled
        }
        .onExitCommand(perform: back)
        .task(id: readableProfiles, priority: .utility) {
            await readFacts()
        }
    }

    private func choices(_ layout: ProfilePickerLayout) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                ProfilePickerGrid(layout: layout) {
                    ForEach(Array(items.enumerated()), id: \.element) { index, item in
                        choice(item, index: index, layout: layout)
                            .id(item)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, layout.top)
                .padding(.bottom, 40)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(state.editing ? "Edit profiles" : "Choose a profile")
            }
            // Keep even a keyboard-scrolled tile above AppGate's offline Sign in.
            .padding(.bottom, 44)
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: focus) { _, next in
                if let next { proxy.scrollTo(next) }
            }
            .onChange(of: state.challenge?.id) { _, _ in
                if let selection { proxy.scrollTo(selection) }
            }
            .onChange(of: layout.columns) { _, _ in
                if let selection { proxy.scrollTo(selection) }
            }
        }
    }

    @ViewBuilder
    private func choice(_ item: Item, index: Int, layout: ProfilePickerLayout) -> some View {
        let profile = settings.profiles.first { item == .profile($0.id) }
        let fact = caption(profile)
        let tile = ProfilePickerTile(profile: profile, fact: fact, layout: layout, editing: state.editing,
                                     highlighted: selection == item, hovering: hover == item)
        if let profile, let challenge = state.challenge, challenge.matches(profile) {
            VStack(spacing: 0) {
                tile.accessibilityHidden(true)
                ProfilePickerPIN(profile: profile, number: index + 1,
                                 onSubmit: { try await verify($0, for: challenge) }, onCancel: back)
                    .id(challenge.id)
            }
            .frame(width: layout.cellWidth)
        } else {
            Button { choose(item) } label: {
                VStack(spacing: layout.compact ? 8 : 12) {
                    tile
                    if profile != nil { ProfilePickerKeycap(text: String(index + 1)) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(ProfilePickerButtonStyle())
            .focusable()
            .focused($focus, equals: item)
            .accessibilityFocused($reading, equals: item)
            .focusEffectDisabled()
            .onHover { inside in
                guard state.challenge == nil else { return }
                if inside, hover != item { hover = item }
                if !inside, hover == item { hover = nil }
            }
            .onKeyPress(keys: [.return, .space], phases: .down) { press in
                guard press.modifiers.intersection([.command, .option, .control]).isEmpty else { return .ignored }
                choose(item)
                return .handled
            }
            .onMoveCommand { move($0, from: index, layout: layout) }
            .accessibilityLabel(profile?.name ?? "Add profile")
            .accessibilityValue(accessibilityValue(profile, fact: fact))
            .accessibilityHint(hint(profile, index: index))
            .accessibilityIdentifier(profile == nil ? "profile-picker-add" : "profile-picker-\(index + 1)")
            .help([profile?.name ?? "Add profile", fact.label].filter { !$0.isEmpty }.joined(separator: " · "))
            .disabled(state.challenge != nil)
            .accessibilityHidden(state.challenge != nil)
            .opacity(state.challenge == nil ? 1 : (contrast == .increased ? 0.6 : 0.35))
        }
    }

    private var backdrop: some View {
        let target = state.challenge == nil ? (hover ?? selection) : selection
        return ZStack {
            ProfilePickerStyle.canvas
            if !reduceTransparency, contrast != .increased, case .profile(let id) = target,
               let raw = settings.profiles.first(where: { $0.id == id })?.backgroundURL,
               let source = ProfileAssetURL.validated(raw), let url = URL(string: source) {
                GeometryReader { geometry in
                    AsyncImage(url: url) { image in
                        image.resizable().scaledToFill()
                    } placeholder: { Color.clear }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
                    .opacity(0.1)
                    .mask(LinearGradient(colors: [.white, .clear], startPoint: .top,
                                         endPoint: UnitPoint(x: 0.5, y: 0.7)))
                }
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func caption(_ profile: Profile?) -> ProfilePickerProgress {
        guard let profile else { return .init("\(settings.profiles.count) of \(Profile.maxProfiles)") }
        let home = settings.perProfile[profile.id.uuidString]?.home
        return ProfilePickerProgress.privateCaption(for: profile, home: home) ?? facts[profile.id] ?? .init("")
    }

    private func readFacts() async {
        let history = ProfilePickerHistory()
        for profile in readableProfiles {
            guard !Task.isCancelled else { return }
            let home = settings.perProfile[profile.id.uuidString]?.home
            let fact = await history.load(for: profile, home: home)
            guard !Task.isCancelled, readableProfiles.contains(profile) else { return }
            if facts[profile.id] != fact { facts[profile.id] = fact }
        }
    }

    private func accessibilityValue(_ profile: Profile?, fact: ProfilePickerProgress) -> String {
        guard let profile else { return fact.label }
        let last = settings.activeProfileID == profile.id ? "Last used profile" : nil
        return [last, fact.label].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private func hint(_ profile: Profile?, index: Int) -> String {
        guard profile != nil else { return "Create a profile" }
        return state.editing ? "Press \(index + 1) to edit this profile" : "Press \(index + 1) to choose this profile"
    }

    private func reconcile() {
        state.reconcile(settings.profiles, active: settings.activeProfileID)
        if state.challenge == nil, focus != state.selection { focus = state.selection }
    }

    private func choose(_ item: Item) {
        guard state.challenge == nil else { return }
        if let action = state.choose(item, in: settings.profiles) { perform(action) }
    }

    private func verify(_ digits: String, for challenge: ProfilePickerState.Challenge) async throws -> Bool {
        guard !Task.isCancelled, state.challenge?.id == challenge.id,
              let target = settings.profiles.first(where: challenge.matches) else { return false }
        let accepted = try await ProfileChoice.verify(target, pin: digits)
        guard !Task.isCancelled,
              let action = state.complete(challenge.id, accepted: accepted, in: settings.profiles)
        else { return false }
        perform(action)
        return true
    }

    private func toggleEdit() {
        guard state.challenge == nil else { return }
        state.editing.toggle()
        if focus != state.selection { focus = state.selection }
    }

    private func back() {
        if state.challenge != nil { state.cancelPIN() }
        else if state.editing { toggleEdit() }
    }

    private func move(_ command: MoveCommandDirection, from index: Int, layout: ProfilePickerLayout) {
        let direction: ProfilePickerLayout.Direction
        switch command {
        case .left: direction = .left
        case .right: direction = .right
        case .up: direction = .up
        case .down: direction = .down
        default: return
        }
        guard state.challenge == nil, let next = layout.move(from: index, toward: direction),
              items.indices.contains(next), next != index else { return }
        if hover != nil { hover = nil }
        focus = items[next]
    }
}

private struct ProfilePickerButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.74 : 1)
    }
}

private struct ProfilePickerFooter: View {
    let count: Int
    let editing: Bool
    let prompting: Bool
    let remember: Bool
    let toggleEdit: () -> Void
    let back: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                shortcuts
                editButton
                trailing
            }
            .fixedSize()
            HStack(spacing: 12) { editButton; trailing }.fixedSize()
            if prompting { backButton } else { editButton }
        }
        .font(.system(size: 12))
        .foregroundStyle(ProfilePickerStyle.muted)
        .padding(.horizontal, 12)
        .frame(height: 24)
        .padding(.bottom, 8)
    }

    @ViewBuilder private var shortcuts: some View {
        if count > 0 {
            HStack(spacing: 6) {
                ProfilePickerKeycap(text: "1")
                if count > 1 {
                    Text("–")
                    ProfilePickerKeycap(text: String(count))
                }
                Text(editing ? "Edit" : "Choose")
            }
            .opacity(prompting ? 0.45 : 1)
            .accessibilityHidden(true)
        }
    }

    private var editButton: some View {
        Button(action: toggleEdit) {
            HStack(spacing: 6) {
                ProfilePickerKeycap(text: "E")
                Text(editing ? "Done" : "Edit")
            }
            .frame(minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("e", modifiers: [])
        .disabled(prompting)
        .accessibilityLabel(editing ? "Finish editing profiles" : "Edit profiles")
        .accessibilityIdentifier("profile-picker-edit")
    }

    @ViewBuilder private var trailing: some View {
        if prompting { backButton }
        else { Text("Remember last profile · \(remember ? "on" : "off")") }
    }

    private var backButton: some View {
        Button(action: back) {
            HStack(spacing: 6) {
                ProfilePickerKeycap(text: "esc")
                Text("Back")
            }
            .frame(minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .accessibilityLabel("Cancel PIN entry")
        .accessibilityIdentifier("profile-picker-back")
    }
}
