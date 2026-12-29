import SwiftUI

// MARK: - Appearance (source settings/AppearanceSettingsPage.kt)
//
// Sections in source order:
//   THEME   — 12 preset chips (gold, jade, rose gold, arctic blue, graphite,
//             crimson, ocean, violet, emerald, amber, rose, white)
//   DISPLAY — AMOLED black, nav bar style
//   HOME    — Home Layout, Collections, Continue Watching, Poster
//             Customization (owned by the Home/Library workstreams)
//   STREAMS — stream display settings (owned by the Details workstream)
//   DETAIL  — detail page settings (owned by the Details workstream)
//
// Theme/AMOLED write through Settings.shared.appearance, which applies to the
// frozen Theme statics immediately (Theme is value-typed, so every view that
// reads it during body evaluation re-renders on the @Published change).

struct AppearanceSettingsScreen: View {
    let onBack: () -> Void
    @Environment(\.settingsLedger) private var ledger
    @State private var showingStreams = false
    @State private var showingMeta = false
    @State private var showingHome = false
    @State private var showingPosters = false
    @State private var showingContinueWatching = false
    /// Appearance has its own store; observing it means theme edits do not
    /// invalidate every screen that reads `Settings` (audit A1).
    @ObservedObject private var appearanceStore = AppearanceStore.shared

    @State private var showingLanguages = false
    @State private var editingCustomTheme = false

    private let columns = [GridItem(.adaptive(minimum: 92), spacing: 12)]

    var body: some View {
        SettingsPageChrome(title: "Appearance", onBack: onBack) {
            SettingsSection(title: "Theme") {
                SettingsGroup {
                    InterfaceThemePicker()
                    if ledger == nil {
                        themeGrid.padding(16)
                    } else {
                        SettingsStaticRow(title: "Accent", subtitle: ThemePreset(rawValue: appearanceStore.settings.themePreset)?.displayName ?? "Custom") {
                            HStack(spacing: 6) {
                                ForEach(ThemePreset.allCases) { preset in accentChip(preset) }
                            }.padding(.trailing, 2)
                        }
                    }
                    SettingsNavigationRow(title: "Custom accent", subtitle: appearanceStore.settings.themePreset == "custom" ? "In use" : nil, systemImage: "paintpalette") {
                        editingCustomTheme = true
                    }
                }
            }

            SettingsSection(title: ledger == nil ? "Display" : "") {
                SettingsGroup {
                    SettingsSwitchRow(
                        title: "AMOLED black",
                        subtitle: "Use pure black for OLED displays.",
                        isOn: Binding(
                            get: { appearanceStore.settings.amoledEnabled },
                            set: { appearanceStore.settings.amoledEnabled = $0 }
                        )
                    )
                    SettingsNavigationRow(
                        title: "App language",
                        subtitle: "\(AppLanguageOption.label(for: appearanceStore.settings.appLanguage)) · dates and numbers",
                        systemImage: "globe"
                    ) {
                        showingLanguages = true
                    }
                    SettingsPreferencePicker("Dock icon", selection: $appearanceStore.settings.dockIcon) {
                        ForEach(DockIconStyle.allCases) { style in Text(style.title).tag(style) }
                    }
                    SettingsPreferencePicker("Title display", selection: $appearanceStore.settings.titleDisplay) {
                        Text("Logo artwork").tag(TitleDisplayMode.logo)
                        Text("Plain text").tag(TitleDisplayMode.text)
                    }
                    SettingsPreferencePicker("Nav bar style", selection: Binding(
                        get: { NavBarStyle(rawValue: appearanceStore.settings.navBarStyle) ?? .adaptive },
                        set: { appearanceStore.settings.navBarStyle = $0.rawValue }
                    )) {
                        ForEach(NavBarStyle.allCases) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                    SettingsSwitchRow(title: "Nav bar glow", subtitle: "Accent glow behind the navigation rail.", isOn: Binding(
                        get: { appearanceStore.settings.navBarGlowEnabled },
                        set: { appearanceStore.settings.navBarGlowEnabled = $0 }
                    ))
                }
            }

            if ledger == nil {
                SettingsSection(title: "Home") {
                    SettingsGroup {
                        SettingsNavigationRow(title: "Homescreen", subtitle: "Hero, catalogs and pinned collection ordering.") {
                            showingHome = true
                        }
                        SettingsNavigationRow(title: "Continue Watching", subtitle: "Card styles, next-up and resume preferences.") {
                            showingContinueWatching = true
                        }
                        SettingsNavigationRow(title: "Posters", subtitle: "Poster shape, labels, badges and card chrome.") {
                            showingPosters = true
                        }
                    }
                }

                SettingsSection(title: "Streams") {
                    SettingsGroup {
                        SettingsNavigationRow(title: "Streams", subtitle: "Sources, sorting, filters and autoplay.") {
                            showingStreams = true
                        }
                    }
                }

                SettingsSection(title: "Detail page") {
                    SettingsGroup {
                        SettingsNavigationRow(
                            title: "Title page",
                            subtitle: "Detail page hero, sections and episode layout."
                        ) {
                            showingMeta = true
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showingStreams) {
            StreamsSettingsScreen(onBack: { showingStreams = false })
                .environment(\.settingsEmbeddedPage, false)
                .environment(\.settingsInlinePage, false)
        }
        .sheet(isPresented: $showingMeta) {
            MetaScreenSettingsScreen(onBack: { showingMeta = false })
                .environment(\.settingsEmbeddedPage, false)
                .environment(\.settingsInlinePage, false)
        }
        .sheet(isPresented: $showingHome) {
            HomeSettingsScreen(onBack: { showingHome = false })
                .environment(\.settingsEmbeddedPage, false)
                .environment(\.settingsInlinePage, false)
        }
        .sheet(isPresented: $showingPosters) {
            PosterCustomizationScreen(onBack: { showingPosters = false })
                .environment(\.settingsEmbeddedPage, false)
                .environment(\.settingsInlinePage, false)
        }
        .sheet(isPresented: $showingContinueWatching) {
            ContinueWatchingSettingsScreen(onBack: { showingContinueWatching = false })
                .environment(\.settingsEmbeddedPage, false)
                .environment(\.settingsInlinePage, false)
        }
        .sheet(isPresented: $editingCustomTheme) {
            CustomThemeEditor(initial: appearanceStore.settings.customAccentColors ?? []) { colors in
                var next = appearanceStore.settings
                next.customAccentColors = colors
                next.themePreset = "custom"
                appearanceStore.settings = next
            }
        }
        .sheet(isPresented: $showingLanguages) {
            LanguagePickerSheet(
                title: "App language",
                options: AppLanguageOption.all,
                selected: appearanceStore.settings.appLanguage
            ) { code in
                appearanceStore.settings.appLanguage = code
            }
        }
    }

    private func accentChip(_ preset: ThemePreset) -> some View {
        let selected = appearanceStore.settings.themePreset == preset.rawValue
        return Button {
            if let ledger, let edit = SettingsLedgerEdit.apply(preset.rawValue, to: $appearanceStore.settings.themePreset) {
                ledger.record("Accent", edits: [edit])
            }
        } label: {
            Circle().fill(LinearGradient(colors: preset.palette.accentGradient, startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 16, height: 16).padding(2)
                .overlay(Circle().strokeBorder(selected ? .white : .clear, lineWidth: 1.3))
        }
        .buttonStyle(.plain).help(preset.displayName).accessibilityLabel(preset.displayName)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var themeGrid: some View {
        LazyVGrid(columns: columns, spacing: 14) {
            ForEach(ThemePreset.allCases) { preset in
                themeChip(preset)
            }
        }
    }

    private func themeChip(_ preset: ThemePreset) -> some View {
        let selected = appearanceStore.settings.themePreset == preset.rawValue
        return Button {
            appearanceStore.settings.themePreset = preset.rawValue
        } label: {
            VStack(spacing: 7) {
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: preset.palette.accentGradient,
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 40, height: 40)
                    if selected {
                        Image(systemName: "checkmark")
                            .font(FFont.body.weight(.bold))
                            .foregroundStyle(preset.palette.onSecondary)
                    }
                }
                .frame(width: 52, height: 52)
                .fGlass(Circle(), style: selected ? .bright : .flat)
                Text(preset.displayName)
                    .font(FFont.caption.weight(.semibold))
                    .foregroundStyle(selected ? Theme.ink : Theme.ink2)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .posterHover()
        .accessibilityLabel(preset.displayName)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Shared settings page chrome

struct SettingsPageChrome<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    var onBack: (() -> Void)? = nil
    var embedsChildren = false
    @ViewBuilder var content: () -> Content
    @Environment(\.settingsInlinePage) private var inlinePage
    @Environment(\.settingsCanNavigateBack) private var canNavigateBack
    @Environment(\.settingsEmbeddedPage) private var embeddedPage
    @Environment(\.settingsLedger) private var ledger
    @Environment(\.settingsRowTarget) private var rowTarget

    var body: some View {
        Group {
            if embeddedPage {
                sections
            } else {
                VStack(alignment: .leading, spacing: 24) {
                    HStack(alignment: .top, spacing: 12) {
                        if let onBack, !inlinePage || canNavigateBack {
                            Droplet(icon: "chevron.left", size: 32, accessibilityTitle: "Back", action: onBack)
                        }
                        ScreenChrome(title: title, subtitle: subtitle ?? lede)
                    }
                    ScrollViewReader { proxy in
                        ScrollView {
                            sections.environment(\.settingsLedger, nil).padding(.bottom, 40)
                        }
                        .scrollIndicators(.hidden)
                        .task(id: rowTarget) {
                            guard let rowTarget else { return }
                            await Task.yield()
                            proxy.scrollTo(rowTarget, anchor: .center)
                        }
                    }
                }
                .padding(.horizontal, inlinePage ? 0 : 24)
                .padding(.top, inlinePage ? 0 : 32)
            }
        }
        .frame(maxWidth: embeddedPage && Theme.isNuvio ? .infinity : 760, maxHeight: embeddedPage ? nil : .infinity, alignment: .topLeading)
        .background(embeddedPage && ledger != nil ? .clear : Theme.canvas)
        .font(FFont.body)
        .foregroundStyle(Theme.ink)
        .modifier(SettingsButtonMaterial())
        .tint(Theme.isNuvio ? Theme.accent : embeddedPage && ledger != nil ? .white : Theme.ink)
        .toggleStyle(SettingsToggleStyle())
        .artContext(false)
        .onExitCommand { onBack?() }
    }

    private var sections: some View {
        VStack(alignment: .leading, spacing: Theme.isNuvio ? 18 : 24) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(\.settingsEmbeddedPage, embedsChildren || (embeddedPage && ledger != nil))
    }

    private var lede: String {
        switch title {
        case "Playback": "How titles start, look and sound. Changes apply instantly."
        case "Subtitles": "Languages, styling and rendering for your preferred subtitles."
        case "Appearance", "Layout": "Your interface, artwork and Home preferences."
        case "Notifications": "Choose which episode releases deserve your attention."
        case "Advanced": "Startup, diagnostics and local caches."
        case "Addons": "Install and arrange the sources used for streams and catalogs."
        case "Connected Services": "Connect TorBox and choose how links are prepared."
        default: "Preferences apply immediately to the current profile."
        }
    }
}
