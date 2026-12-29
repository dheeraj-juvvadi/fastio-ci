import SwiftUI

// MARK: - Profiles
//

struct ProfilesScreen: View {
    var onBack: (() -> Void)? = nil
    var embedded: Bool = false
    var onSelect: (() -> Void)? = nil
    @ObservedObject private var settings = Settings.shared
    @Environment(\.settingsInlinePage) private var inlinePage
    @Environment(\.settingsEmbeddedPage) private var embeddedPage
    @Environment(\.settingsRowTarget) private var rowTarget
    @Environment(\.settingsContentWidth) private var contentWidth
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var picker = ProfilePickerState()
    @State private var sheet: ProfileSheet?
    @State private var pendingDelete: Profile?
    @State private var editMode = false
    @State private var appeared = false
    @State private var hoveredProfile: UUID?
    @FocusState private var focusedProfile: UUID?
    private static let addProfileFocusID = UUID()

    init(onBack: (() -> Void)? = nil, embedded: Bool = false, onSelect: (() -> Void)? = nil,
         startsManaging: Bool = false) {
        self.onBack = onBack
        self.embedded = embedded
        self.onSelect = onSelect
        _editMode = State(initialValue: startsManaging)
    }

    private var compact: Bool { embedded || inlinePage || embeddedPage }

    private enum ProfileSheet: Identifiable {
        case create
        case edit(Profile)
        case pin(Profile, editing: Bool)

        var id: String {
            switch self {
            case .create: return "create"
            case .edit(let profile): return "edit-\(profile.id.uuidString)"
            case .pin(let profile, let editing): return "pin-\(profile.id.uuidString)-\(editing)"
            }
        }
    }

    @ViewBuilder
    var body: some View {
        if !compact, let onSelect {
            if sheet == nil {
                ProfilePickerView(state: $picker) { action in
                    switch action {
                    case .enter(let profile):
                        ProfileChoice.enter(profile)
                        onSelect()
                    case .edit(let profile):
                        sheet = .edit(profile)
                    case .create:
                        sheet = .create
                    }
                }
                .artContext(false)
            } else {
                ScrollView {
                    inlinePanel
                        .padding(.horizontal, 16)
                        .padding(.top, 32)
                        .padding(.bottom, 16)
                }
                .padding(.bottom, 80)
                .background(Theme.canvas)
                .artContext(false)
                .onExitCommand(perform: closeEditor)
            }
        } else {
            management
        }
    }

    private var management: some View {
        content
            .artContext(false)
            .onAppear {
                withAnimation(Motion.animation(Motion.page, reduceMotion: reduceMotion)) {
                    appeared = true
                }
                if !compact { focusedProfile = settings.activeProfileID ?? settings.profiles.first?.id }
            }
            .onExitCommand {
                if sheet != nil { sheet = nil; pendingDelete = nil }
                else if editMode { editMode = false }
                else { onBack?() }
            }
            .onKeyPress(characters: .decimalDigits) { press in
                guard sheet == nil, press.modifiers.isEmpty,
                      let number = Int(press.characters), (1...Profile.maxProfiles).contains(number),
                      settings.profiles.indices.contains(number - 1) else { return .ignored }
                choose(settings.profiles[number - 1])
                return .handled
            }
    }

    @ViewBuilder
    private var content: some View {
        if embedded || embeddedPage {
            pageColumn(width: contentWidth, height: 760)
        } else {
            GeometryReader { geometry in
                ScrollViewReader { proxy in
                    ScrollView {
                        pageColumn(width: geometry.size.width, height: geometry.size.height)
                            .padding(.horizontal, compact ? 0 : 32)
                            .padding(.vertical, compact ? 0 : 40)
                            .frame(minHeight: compact ? 0 : max(0, geometry.size.height - 80))
                    }
                    .task(id: rowTarget) {
                        revealTarget()
                        await Task.yield()
                        if let rowTarget {
                            withAnimation(Motion.animation(Motion.page, reduceMotion: reduceMotion)) {
                                proxy.scrollTo(targetAnchor(rowTarget), anchor: .center)
                            }
                        }
                    }
                    .onChange(of: sheet?.id) { _, newValue in
                        guard newValue != nil else { return }
                        if rowTarget == nil {
                            withAnimation(Motion.animation(Motion.sheet, reduceMotion: reduceMotion)) {
                                proxy.scrollTo("profile-editor", anchor: .center)
                            }
                        }
                    }
                }
            }
            .background {
                if !compact { chooserBackdrop } else { Theme.canvas }
            }
        }
    }

    // MARK: Pieces

    private var chooserBackdrop: some View {
        let target = hoveredProfile ?? focusedProfile ?? settings.activeProfileID
        let profile = settings.profiles.first(where: { $0.id == target }) ?? settings.activeProfile
        return GeometryReader { geometry in
            ZStack {
                Theme.canvas
                if let raw = profile?.backgroundURL, let source = ProfileAssetURL.validated(raw),
                   let url = URL(string: source) {
                    AsyncImage(url: url) { image in
                        image.resizable().scaledToFill()
                    } placeholder: { Color.clear }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped().opacity(0.36)
                }
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func pageColumn(width: CGFloat, height: CGFloat) -> some View {
        VStack(spacing: compact ? 24 : 44) {
            if compact {
                ScreenChrome(title: "Profiles", subtitle: "Choose who's watching, or make a profile your own.")
            } else {
                VStack(spacing: 22) {
                    FastioMark(size: 56)
                    Text(editMode ? "Manage profiles" : "Who’s watching?")
                        .font(FFont.display)
                        .foregroundStyle(Theme.ink)
                        .accessibilityAddTraits(.isHeader)
                }
                .opacity(appeared ? 1 : 0)
            }
            grid(width: width, size: 132)
                .id("Profiles")
                .modifier(ProfileFieldHighlight(title: "Switch Profile"))
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared || reduceMotion ? 0 : 8)
            // Grows, shrinks and cross-fades between editor, PIN and delete states.
            MorphingPanel(key: sheet?.id) { inlinePanel }
                .id("profile-editor")
            HStack(spacing: 12) {
                PillButton(title: editMode ? "Done" : "Manage profiles", icon: editMode ? "checkmark" : nil,
                           height: 32, isOn: editMode) {
                    editMode.toggle()
                    sheet = nil
                    pendingDelete = nil
                }
                if !compact, onBack != nil {
                    PillButton(title: "Back", icon: "arrow.left", height: 32) { onBack?() }
                }
            }
            if editMode && settings.profiles.count >= Profile.maxProfiles {
                Text("Maximum of \(Profile.maxProfiles) profiles reached.")
                    .font(FFont.caption).foregroundStyle(Theme.ink3)
            }
        }
        .frame(maxWidth: compact ? .infinity : 1080)
        .frame(maxWidth: .infinity, alignment: compact ? .leading : .center)
        .task(id: rowTarget) { if embedded || embeddedPage { revealTarget() } }
    }

    private func grid(width: CGFloat, size: CGFloat) -> some View {
        let count = settings.profiles.count + (editMode && settings.profiles.count < Profile.maxProfiles ? 1 : 0)
        let available = max(size, min(width - (compact ? 0 : 64), 1080))
        let limit = width < 900 ? min(count, 3) : count
        let columns = max(1, min(limit, Int((available + 40) / (size + 40))))
        return LazyVGrid(columns: Array(repeating: GridItem(.fixed(size), spacing: 40), count: columns), spacing: 30) {
            ForEach(settings.profiles) { profile in
                tile(profile, size: size, columns: columns)
            }
            if editMode && settings.profiles.count < Profile.maxProfiles {
                Button { sheet = .create; pendingDelete = nil } label: {
                    VStack(spacing: 16) {
                        Image(systemName: "plus")
                            .font(FFont.page.weight(.light))
                            .foregroundStyle(Theme.ink3)
                            .frame(width: size, height: size)
                            .fGlass(Circle(), style: .flat, interactive: true)
                            .fFocusRing(Circle(), isFocused: focusedProfile == Self.addProfileFocusID)
                        Text("Add profile").font(FFont.body.weight(.semibold)).foregroundStyle(Theme.ink2)
                        Color.clear.frame(height: 16)
                    }
                }
                .buttonStyle(.plain)
                .focused($focusedProfile, equals: Self.addProfileFocusID)
                .focusEffectDisabled()
                .onMoveCommand { moveFocus($0, columns: columns) }
                .posterHover()
                .accessibilityLabel("Add profile")
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func tile(_ profile: Profile, size: CGFloat, columns: Int) -> some View {
        let isActive = profile.id == settings.activeProfileID
        return VStack(spacing: 8) {
            Button {
                choose(profile)
            } label: {
                VStack(spacing: 8) {
                    ProfileFace(profile: profile, size: size, editing: editMode,
                                focused: focusedProfile == profile.id, hovering: hoveredProfile == profile.id)
                    Text(profile.name)
                        .font(FFont.body.weight(.semibold))
                        .foregroundStyle(isActive || focusedProfile == profile.id || hoveredProfile == profile.id ? Theme.ink : Theme.ink2)
                        .lineLimit(1)
                    Circle().fill(isActive ? Theme.lamp : .clear)
                        .frame(width: 7, height: 7)
                        .frame(height: 16)
                        .accessibilityHidden(true)
                    ProfileLockoutLabel(until: profile.pinLockedUntil)
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($focusedProfile, equals: profile.id)
            .focusEffectDisabled()
            .onHover { hoveredProfile = $0 ? profile.id : nil }
            .fMotion(Motion.snap, value: hoveredProfile)
            .onKeyPress(.return) { choose(profile); return .handled }
            .onMoveCommand { moveFocus($0, columns: columns) }
            .accessibilityLabel(profile.name)
            .accessibilityValue(isActive ? "Last used profile" : (profile.isLocked ? "PIN protected" : ""))
            .accessibilityHint(editMode ? "Edit profile" : "Switch to this profile")

        }
        .modifier(ProfileFieldHighlight(title: profile.name))
        .modifier(ProfileFieldHighlight(title: "profile-\(profile.id)"))
    }

    @ViewBuilder
    private var inlinePanel: some View {
        if let sheet {
            switch sheet {
            case .create:
                ProfileEditorSheet(profile: nil, onCancel: closeEditor) { draft in
                    save(draft, profileID: nil)
                }
                .id(sheet.id)
            case .edit(let profile):
                ProfileEditorSheet(profile: profile, onCancel: closeEditor, onDelete: {
                    pendingDelete = profile
                }) { draft in
                    save(draft, profileID: profile.id)
                }
                .id(sheet.id)
                if let pendingDelete {
                    deleteConfirmation(pendingDelete)
                }
            case .pin(let profile, let editing):
                let current = settings.profiles.first(where: { $0.id == profile.id }) ?? profile
                PINEntrySheet(title: current.name, prompt: editing ? "Unlock to manage this profile" : "Enter your 4-digit PIN",
                              onSubmit: { entered in
                    guard try await ProfileChoice.verify(current, pin: entered), !Task.isCancelled else { return false }
                    if editing { self.sheet = .edit(current) }
                    else { ProfileChoice.enter(current); closeEditor(); onSelect?() }
                    return true
                }, onCancel: closeEditor, lockedUntil: current.pinLockedUntil, embedded: true, recoveryProfile: current)
                .id(sheet.id)
            }
        }
    }

    private func closeEditor() {
        sheet = nil
        pendingDelete = nil
    }

    private func choose(_ profile: Profile) {
        pendingDelete = nil
        focusedProfile = profile.id
        if editMode { requestEditor(profile) }
        else if profile.isLocked && (profile.id != settings.activeProfileID || onSelect != nil) { sheet = .pin(profile, editing: false) }
        else {
            sheet = nil
            withAnimation(Motion.animation(.easeOut(duration: 0.16), reduceMotion: reduceMotion)) {
                ProfileChoice.enter(profile)
                onSelect?()
            }
        }
    }

    private func requestEditor(_ profile: Profile) {
        sheet = profile.isLocked ? .pin(profile, editing: true) : .edit(profile)
    }

    private func moveFocus(_ direction: MoveCommandDirection, columns: Int) {
        guard sheet == nil, !settings.profiles.isEmpty else { return }
        let targets = settings.profiles.map(\.id) + (editMode && settings.profiles.count < Profile.maxProfiles ? [Self.addProfileFocusID] : [])
        let current = targets.firstIndex(where: { $0 == focusedProfile }) ?? 0
        let step: Int
        switch direction {
        case .left: step = -1
        case .right: step = 1
        case .up: step = -columns
        case .down: step = columns
        default: return
        }
        let next = min(targets.count - 1, max(0, current + step))
        focusedProfile = targets[next]
    }

    private func save(_ draft: ProfileDraft, profileID: UUID?) {
        let existing = settings.profiles.first(where: { $0.id == profileID })
        guard profileID == nil || existing != nil else { return }
        guard var profile = existing ?? settings.addProfile(name: draft.name, emoji: draft.emoji,
                                                            colorHex: draft.colorHex, pin: draft.pin) else { return }
        profile.name = draft.name
        profile.avatarEmoji = draft.emoji
        profile.avatarColorHex = draft.colorHex
        profile.avatarID = draft.avatarID
        profile.avatarURL = draft.avatarURL
        if profile.backgroundURL != draft.backgroundURL { profile.backgroundID = nil }
        profile.backgroundURL = draft.backgroundURL
        profile.usesPrimaryAddons = draft.usesPrimaryAddons
        profile.usesPrimaryPlugins = draft.usesPrimaryPlugins
        if let pin = draft.pin { profile.setPIN(pin.isEmpty ? nil : pin) }
        settings.updateProfile(profile)
        if !compact, onSelect != nil, picker.selection != .profile(profile.id) {
            picker.selection = .profile(profile.id)
        }
        closeEditor()
    }

    private func deleteConfirmation(_ profile: Profile) -> some View {
        VStack(spacing: 12) {
            Text("Delete \(profile.name)?")
                .font(FFont.section).foregroundStyle(Theme.ink)
            Text("This removes the profile and its settings from this Mac.")
                .font(FFont.caption).foregroundStyle(Theme.ink2)
                .multilineTextAlignment(.center)
            HStack(spacing: 12) {
                PillButton(title: "Keep profile", height: 32) { pendingDelete = nil }
                PillButton(title: "Delete profile", icon: "trash", height: 32) {
                    guard settings.profiles.count > 1 else { return }
                    if settings.activeProfileID == profile.id {
                        PlayerBridge.shared.flushProgress()
                        PlayerBridge.shared.stop()
                    }
                    settings.removeProfile(id: profile.id)
                    closeEditor()
                }
                .disabled(settings.profiles.count <= 1)
            }
        }
        .padding(.vertical, 16)
        .accessibilityElement(children: .contain)
    }

    private func revealTarget() {
        guard let rowTarget else { return }
        if let profile = settings.profiles.first(where: {
            $0.name == rowTarget || "profile-\($0.id)" == rowTarget
        }) {
            editMode = true
            requestEditor(profile)
            focusedProfile = profile.id
        } else if ["Profile name", "Avatar", "Avatar color", "Colour", "New PIN (4 digits)",
                   "Confirm PIN", "PIN lock", "Edit", "Images", "Addons & Plugins", "Security"].contains(rowTarget),
                  let profile = settings.activeProfile ?? settings.profiles.first {
            editMode = true
            requestEditor(profile)
        }
    }

    private func targetAnchor(_ target: String) -> String {
        if target == "Profiles" || target == "Switch Profile" { return target }
        if ["Profile name", "Avatar", "Avatar color", "New PIN (4 digits)", "Confirm PIN",
            "PIN lock", "Images", "Addons & Plugins", "Security"].contains(target) { return target }
        return sheet == nil ? target : "profile-editor"
    }
}

private struct ProfileFace: View {
    let profile: Profile
    let size: CGFloat
    let editing: Bool
    let focused: Bool
    let hovering: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ProfileAvatarView(profile: profile, size: size)
            .scaleEffect(hovering && !reduceMotion ? 1.04 : 1)
            .fFocusRing(Circle(), isFocused: focused)
            .overlay(alignment: .bottomTrailing) {
                if editing || profile.isLocked {
                    Image(systemName: editing ? "pencil" : "lock.fill")
                        .font(FFont.body.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 32, height: 32)
                        .fGlass(Circle(), style: .flat)
                        .accessibilityHidden(true)
                }
            }
            .fMotion(Motion.snap, value: hovering)
            .accessibilityHidden(true)
    }
}

// MARK: - Editor sheet

/// Everything the editor can change. A struct rather than a long tuple so the
/// create and edit paths cannot drift as fields are added.
private struct ProfileDraft {
    var name: String
    var emoji: String
    var colorHex: String
    /// nil keeps the stored PIN, "" clears it, otherwise the new 4 digits.
    var pin: String?
    var avatarID: String?
    var avatarURL: String?
    var backgroundURL: String?
    var usesPrimaryAddons: Bool
    var usesPrimaryPlugins: Bool
}

private struct ProfileEditorSheet: View {
    let profile: Profile?
    let onCancel: () -> Void
    var onDelete: (() -> Void)? = nil
    let onSave: (ProfileDraft) -> Void

    @Environment(\.settingsRowTarget) private var rowTarget
    @ObservedObject private var settings = Settings.shared
    private enum Pane: String, CaseIterable { case identity = "Identity", artwork = "Artwork", access = "Access" }
    @State private var pane = Pane.identity
    @State private var name: String
    @State private var emoji: String
    @State private var colorHex: String
    @State private var pin: String
    @State private var confirmPin: String
    @State private var pinEnabled: Bool
    @State private var selectedAvatarID: String?
    @State private var catalogAvatarURL: String?
    @State private var avatarURL: String
    @State private var backgroundURL: String
    @State private var usesPrimaryAddons: Bool
    @State private var usesPrimaryPlugins: Bool

    init(profile: Profile?, onCancel: @escaping () -> Void, onDelete: (() -> Void)? = nil,
         onSave: @escaping (ProfileDraft) -> Void) {
        self.profile = profile
        self.onCancel = onCancel
        self.onDelete = onDelete
        self.onSave = onSave
        _name = State(initialValue: profile?.name ?? "")
        _emoji = State(initialValue: profile?.avatarEmoji ?? Profile.emojiChoices[0])
        _colorHex = State(initialValue: profile?.avatarColorHex ?? Profile.colorChoices[0])
        _pin = State(initialValue: "")
        _confirmPin = State(initialValue: "")
        _pinEnabled = State(initialValue: profile?.isLocked ?? false)
        _selectedAvatarID = State(initialValue: profile?.avatarID)
        _catalogAvatarURL = State(initialValue: profile?.avatarURL)
        _avatarURL = State(initialValue: profile?.avatarURL ?? "")
        _backgroundURL = State(initialValue: profile?.backgroundURL ?? "")
        _usesPrimaryAddons = State(initialValue: profile?.usesPrimaryAddons ?? false)
        _usesPrimaryPlugins = State(initialValue: profile?.usesPrimaryPlugins ?? false)
    }

    private var avatarURLMessage: String? {
        ProfileAssetURL.validationMessage(avatarURL)
    }

    private var backgroundURLMessage: String? {
        ProfileAssetURL.validationMessage(backgroundURL)
    }

    private var isNew: Bool { profile == nil }

    private var pinMismatch: Bool {
        pinEnabled && !pin.isEmpty && pin != confirmPin
    }

    private var canSave: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return false }
        if avatarURLMessage != nil || backgroundURLMessage != nil { return false }
        if pinEnabled {
            let keepingExisting = pin.isEmpty && confirmPin.isEmpty
                && !isNew && profile?.isLocked == true
            if keepingExisting { return true }
            if pin.count != 4 || !pin.allSatisfy(\.isNumber) { return false }
            if pin != confirmPin { return false }
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(isNew ? "Add profile" : "Edit profile")
                    .font(FFont.page)
                    .foregroundStyle(Theme.ink)
                Spacer()
                Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close profile editor", action: onCancel)
            }
            .padding(24)

            VStack(alignment: .leading, spacing: 18) {
                preview
                Picker("Profile settings", selection: $pane) {
                    ForEach(Pane.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                switch pane {
                case .identity: identityFields
                case .artwork: artworkFields
                case .access: accessFields
                }
            }
            .padding(.horizontal, 24)
            .task(id: rowTarget) {
                switch rowTarget {
                case "Images": pane = .artwork
                case "Addons & Plugins", "Security", "PIN lock", "New PIN (4 digits)", "Confirm PIN": pane = .access
                case "Profile name", "Avatar", "Avatar color", "Colour": pane = .identity
                default: break
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack {
                    deleteButton
                    Spacer()
                    saveButtons
                }
                VStack(alignment: .leading, spacing: 12) {
                    deleteButton
                    saveButtons
                }
            }
            .padding(24)
        }
        .frame(maxWidth: 600)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .frame(maxWidth: .infinity)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder private var identityFields: some View {
        field("Profile name") {
            TextField("Profile name", text: $name)
                .textFieldStyle(.plain)
                .font(FFont.body)
                .padding(10)
                .background(inputBackground)
                .accessibilityLabel("Profile name")
        }

        field("Avatar") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 42), spacing: 8)], spacing: 8) {
                ForEach(Profile.emojiChoices, id: \.self) { choice in
                    Button { emoji = choice; avatarURL = ""; selectedAvatarID = nil } label: {
                        Text(choice)
                            .font(FFont.section)
                            .frame(width: 40, height: 40)
                            .fGlass(Circle(), style: emoji == choice && avatarURL.isEmpty ? .bright : .flat, interactive: true)
                    }
                    .buttonStyle(.plain)
                    .posterHover()
                    .accessibilityLabel("Avatar \(choice)")
                    .accessibilityAddTraits(emoji == choice ? .isSelected : [])
                }
            }
        }

        field("Avatar color") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 34), spacing: 8)], spacing: 8) {
                ForEach(Profile.colorChoices, id: \.self) { hex in
                    Button { colorHex = hex } label: {
                        Circle()
                            .fill(Color(hex: hex))
                            .frame(width: 34, height: 34)
                            .overlay {
                                if colorHex == hex {
                                    Image(systemName: "checkmark")
                                        .font(FFont.caption.weight(.bold))
                                        .foregroundStyle(Theme.ink)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .posterHover()
                    .accessibilityLabel("Avatar color \(hex)")
                    .accessibilityAddTraits(colorHex == hex ? .isSelected : [])
                }
            }
        }
    }

    @ViewBuilder private var artworkFields: some View {
        field("Catalog avatars") {
            ProfileAvatarCatalog(selectedID: avatarURL == catalogAvatarURL ? selectedAvatarID : nil) { option in
                selectedAvatarID = option.id
                catalogAvatarURL = option.url.absoluteString
                avatarURL = option.url.absoluteString
                if let color = option.color { colorHex = color }
            }
        }
        field("Images") {
            VStack(alignment: .leading, spacing: 10) {
                urlField(
                    placeholder: "Avatar image URL (https)",
                    text: $avatarURL,
                    message: avatarURLMessage
                )
                urlField(
                    placeholder: "Background image URL (https)",
                    text: $backgroundURL,
                    message: backgroundURLMessage
                )
                Text("The background appears in the profile chooser.")
                    .font(FFont.caption)
                    .foregroundStyle(Theme.ink3)
                if !avatarURL.isEmpty {
                    PillButton(title: "Use emoji avatar", icon: "person.crop.circle", height: 32) {
                        avatarURL = ""
                    }
                }
            }
        }
    }

    @ViewBuilder private var accessFields: some View {
        field("Addons & Plugins") {
            VStack(alignment: .leading, spacing: 10) {
                SettingsSwitchRow(
                    title: "Use primary addons",
                    subtitle: "Follow the account's default addon set for this profile.",
                    isOn: $usesPrimaryAddons
                )
                .padding(.horizontal, -16)
                SettingsSwitchRow(
                    title: "Use primary plugins",
                    subtitle: "Share the account-level playback plugins.",
                    isOn: $usesPrimaryPlugins
                )
                .padding(.horizontal, -16)
            }
        }

        field("Security") {
            if profile?.profileIndex != nil && profile?.pinEnabled == true && profile?.pinHash == nil {
                Label("Account PIN enabled", systemImage: "lock.fill").font(FFont.body)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    SettingsSwitchRow(
                        title: "PIN lock",
                        subtitle: "Require a 4-digit PIN before switching into this profile.",
                        isOn: $pinEnabled
                    )
                    .padding(.horizontal, -16)
                    .modifier(ProfileFieldHighlight(title: "PIN lock"))

                    if pinEnabled || rowTarget == "New PIN (4 digits)" || rowTarget == "Confirm PIN" {
                        SecureField("New PIN (4 digits)", text: $pin)
                            .textFieldStyle(.plain)
                            .font(FFont.body)
                            .padding(10)
                            .background(inputBackground)
                            .accessibilityLabel("New PIN (4 digits)")
                            .modifier(ProfileFieldHighlight(title: "New PIN (4 digits)"))
                            .disabled(!pinEnabled)
                        SecureField("Confirm PIN", text: $confirmPin)
                            .textFieldStyle(.plain)
                            .font(FFont.body)
                            .padding(10)
                            .background(inputBackground)
                            .accessibilityLabel("Confirm PIN")
                            .modifier(ProfileFieldHighlight(title: "Confirm PIN"))
                            .disabled(!pinEnabled)
                        if !pinEnabled {
                            Text("Turn on PIN lock to set a PIN.")
                                .font(FFont.caption).foregroundStyle(Theme.ink3)
                        }
                        if pinMismatch {
                            Text("PINs do not match.")
                                .font(FFont.caption)
                                .foregroundStyle(Theme.warn)
                        }
                        if !isNew && profile?.isLocked == true {
                            Text("Leave both fields empty to keep the current PIN.")
                                .font(FFont.caption)
                                .foregroundStyle(Theme.ink3)
                        }
                        if let until = profile?.pinLockedUntil, until > Date() {
                            Text("Locked after repeated wrong PINs.")
                                .font(FFont.caption)
                                .foregroundStyle(Theme.warn)
                            ProfileLockoutLabel(until: until)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var deleteButton: some View {
        if let onDelete, settings.profiles.count > 1 {
            PillButton(title: "Delete profile", icon: "trash", height: 32, action: onDelete)
        }
    }

    private var saveButtons: some View {
        HStack(spacing: 12) {
            PillButton(title: "Cancel", height: 32, action: onCancel)
            PillButton(title: isNew ? "Create profile" : "Save", height: 32, isOn: true) {
                let resolvedPin: String?
                if !pinEnabled { resolvedPin = "" }
                else if pin.isEmpty && !isNew { resolvedPin = nil }
                else { resolvedPin = pin }
                onSave(ProfileDraft(
                    name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                    emoji: emoji,
                    colorHex: colorHex,
                    pin: resolvedPin,
                    avatarID: avatarURL == (catalogAvatarURL ?? "") ? selectedAvatarID : nil,
                    avatarURL: ProfileAssetURL.validated(avatarURL),
                    backgroundURL: ProfileAssetURL.validated(backgroundURL),
                    usesPrimaryAddons: usesPrimaryAddons,
                    usesPrimaryPlugins: usesPrimaryPlugins
                ))
                onCancel()
            }
            .disabled(!canSave)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var preview: some View {
        HStack(spacing: 14) {
            if let raw = ProfileAssetURL.validated(avatarURL), let url = URL(string: raw) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    default:
                        Text(emoji).font(FFont.page)
                    }
                }
                .frame(width: 64, height: 64)
                .background(Circle().fill(Color(hex: colorHex).opacity(0.22)))
                .clipShape(Circle())
            } else {
                Text(emoji)
                    .font(FFont.page)
                    .frame(width: 64, height: 64)
                    .background(Circle().fill(Color(hex: colorHex).opacity(0.22)))
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(name.isEmpty ? "New profile" : name)
                    .font(FFont.section.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                Text(pinEnabled ? "PIN protected" : "No PIN")
                    .font(FFont.caption)
                    .foregroundStyle(Theme.ink2)
            }
            Spacer()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// URL field with an inline validity hint; the editor refuses to save while
    /// a non-empty value is not an absolute https URL.
    private func urlField(placeholder: String, text: Binding<String>, message: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(FFont.body)
                .padding(10)
                .background(inputBackground)
            if let message {
                Text(message)
                    .font(FFont.caption)
                    .foregroundStyle(Theme.warn)
            }
        }
    }

    private var inputBackground: some View {
        Color.clear.fGlass(Capsule(), style: .flat)
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title)
            content()
        }
        .modifier(ProfileFieldHighlight(title: title))
    }
}

/// Uses the real editor with inert actions for the opt-in screenshot process.
struct ProfileEditorSnapshotView: View {
    var body: some View {
        ScrollView {
            ProfileEditorSheet(profile: SnapshotHarness.profile, onCancel: {}) { _ in }
                .padding(24)
        }
    }
}

// MARK: - PIN entry

private struct ProfileFieldHighlight: ViewModifier {
    let title: String
    @Environment(\.settingsRowTarget) private var target
    @State private var flashing = false

    func body(content: Content) -> some View {
        content
            .id(title)
            .background {
                if flashing {
                    Color.clear.fGlass(Capsule(), style: .bright)
                        .allowsHitTesting(false)
                }
            }
            .task(id: target) {
                guard target == title else { return }
                flashing = true
                try? await Task.sleep(for: .milliseconds(320))
                flashing = false
            }
            .onDisappear { flashing = false }
    }
}

struct PINEntrySheet: View {
    let title: String
    let prompt: String
    let onSubmit: (String) async throws -> Bool
    let onCancel: () -> Void
    /// Non-nil while the profile is locked out after repeated wrong PINs.
    var lockedUntil: Date? = nil
    var embedded = false
    var recoveryProfile: Profile?
    var desktopKeypad = false
    @State private var recovering = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pin = ""
    @State private var error: String?
    @State private var verification: Task<Void, Never>?
    @State private var failureCount = 0
    @FocusState private var pinFocused: Bool

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 4) {
                Text("Enter PIN")
                    .font(FFont.page)
                    .foregroundStyle(Theme.ink)
                Text(title)
                    .font(FFont.body)
                    .foregroundStyle(Theme.ink2)
                Text(prompt)
                    .font(FFont.caption)
                    .foregroundStyle(Theme.ink3)
            }

            ZStack {
                PinSlots(count: pin.count, focused: pinFocused, failures: failureCount)
                SecureField("4-digit PIN", text: $pin)
                    .textFieldStyle(.plain)
                    .foregroundStyle(.clear)
                    .tint(.clear)
                    .frame(width: 120, height: 40)
                    .opacity(0.01)
                    .focused($pinFocused)
                    .accessibilityLabel("4-digit PIN")
                    .accessibilityValue("\(pin.count) of 4 digits entered")
                    .onChange(of: pin) { _, entered in
                        guard !isLockedOut else { pin = ""; return }
                        let filtered = String(entered.filter(\.isNumber).prefix(4))
                        if filtered != entered { pin = filtered; return }
                        if !filtered.isEmpty { error = nil }
                        if filtered.count == 4 { submit() }
                    }
                    .onSubmit { submit() }
            }
            .frame(height: 48)
            .contentShape(Rectangle())
            .onTapGesture { pinFocused = true }

            if desktopKeypad && !isLockedOut {
                NuvioPINKeypad(digit: { if pin.count < 4 { pin += $0 } }, erase: { if !pin.isEmpty { pin.removeLast() } })
                    .disabled(verification != nil || recovering)
            }

            if let error {
                Text(error)
                    .font(FFont.caption)
                    .foregroundStyle(Theme.warn)
            }

            if let target = recoveryProfile, ProfileChoice.canRecover(target) {
                Button("Forgot PIN?") { recovering = true }
                    .buttonStyle(.plain).font(FFont.caption)
            } else if let target = recoveryProfile, target.pinHash == nil, target.profileIndex != nil, target.remoteOwnerID == nil {
                Text("Restore profiles from your signed-in account to use a verified account profile for PIN recovery.")
                    .font(FFont.caption).foregroundStyle(Theme.ink2)
            }
            if let lockedUntil {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    if lockedUntil > context.date {
                        VStack(spacing: 6) {
                            Text("Too many wrong attempts.")
                                .font(FFont.caption)
                                .foregroundStyle(Theme.warn)
                            ProfileLockoutLabel(until: lockedUntil)
                        }
                    }
                }
            }

            HStack(spacing: 12) {
                PillButton(title: "Cancel", height: 32, action: onCancel)
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    PillButton(title: "Unlock", icon: "lock.open", height: 32, isOn: true) { submit() }
                        .disabled(pin.count != 4 || isLockedOut)
                }
            }
        }
        .padding(24)
        .padding(.top, 24)
        .frame(maxWidth: 360)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(alignment: .topTrailing) {
            Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close PIN entry", action: onCancel)
                .padding(12)
        }
        .frame(maxWidth: embedded ? .infinity : 360)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $recovering) {
            if let target = recoveryProfile, ProfileChoice.canRecover(target) {
                ProfilePINRecoverySheet(profile: target, recovered: onCancel)
            }
        }
        .onAppear {
            if !pin.isEmpty { pin = "" }
            if error != nil { error = nil }
            if !desktopKeypad || !NuvioInputState.shared.controller { pinFocused = true }
        }
        .onExitCommand(perform: onCancel)
        .onChange(of: lockedUntil) { _, _ in pin = "" }
        .onDisappear { verification?.cancel(); verification = nil }
    }

    private var isLockedOut: Bool {
        guard let lockedUntil else { return false }
        return lockedUntil > Date()
    }

    private func submit() {
        guard verification == nil, !isLockedOut, pin.count == 4 else { return }
        let entered = pin
        verification = Task { @MainActor in
            defer { verification = nil }
            do {
                let accepted = try await onSubmit(entered)
                guard !Task.isCancelled else { return }
                if !accepted { error = "Incorrect PIN"; failureCount += 1 }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = (error as? ProfileChoice.VerificationError)?.localizedDescription
                    ?? "Couldn’t verify this PIN. Check your connection and try again."
            }
            pin = ""
        }
    }
}
