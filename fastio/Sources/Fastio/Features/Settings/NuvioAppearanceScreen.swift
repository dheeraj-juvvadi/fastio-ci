// AppearanceSettingsPage.kt, AppearanceThemePicker.kt and LayoutSettingsPage.kt.
// SwiftUI adaptation by Fastio, 2026-12-21. See Notices/NuvioDesktop.
import SwiftUI

struct InterfaceThemePicker: View {
    @ObservedObject private var appearance = AppearanceStore.shared

    var body: some View {
        SettingsStaticRow(title: "Interface") {
            Picker("Interface", selection: $appearance.settings.interfaceTheme) {
                ForEach(InterfaceTheme.allCases) { theme in
                    Text(theme.displayName).tag(theme)
                }
            }
            .labelsHidden().pickerStyle(.segmented).frame(width: 180)
            .accessibilityLabel("Interface").accessibilityIdentifier("interface-theme")
        }
    }
}

struct NuvioToggle: View {
    @Binding var enabled: Bool

    var body: some View {
        Button { enabled.toggle() } label: {
            NuvioSwitchFace(isOn: enabled)
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle("Switch", isOn: $enabled).toggleStyle(.switch) }
    }
}

struct NuvioSwitchFace: View {
    let isOn: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        let track = Capsule(style: .circular)
        track
            .fill(isOn ? Theme.accent : Theme.border)
            .overlay {
                if !isOn && (!enabled || contrast == .increased) {
                    track.strokeBorder(Theme.ink3.opacity(enabled ? 1 : 0.5), lineWidth: 2)
                }
            }
            .frame(width: 52, height: 32)
            .clipShape(track)
            .overlay {
                Circle().fill(isOn ? Theme.palette.onSecondary : Theme.ink3)
                    .frame(width: 24, height: 24)
                    .scaleEffect(isOn ? 1 : 2.0 / 3.0)
                    .offset(x: isOn == (direction == .leftToRight) ? 10 : -10)
            }
            .animation(NuvioDesktop.standard(150, reduced: reduced), value: isOn)
    }
}

struct NuvioAppearanceScreen: View {
    @ObservedObject private var appearance = AppearanceStore.shared
    @State private var customEditor = false
    @State private var language = false
    @State private var showIcons = false
    @Environment(\.settingsContentWidth) private var width

    private var custom: [String] {
        let input = CustomThemeColors.validated(appearance.settings.activeCustomAccentColors ?? [])
        return input.isEmpty ? ["EC70A9"] : input
    }

    private var choices: [String] {
        let presets = ThemePreset.desktopOrder
        let extra = presets.dropFirst(7).map(\.rawValue)
        let standard = ["custom"] + presets.prefix(7).map(\.rawValue)
        return appearance.settings.nuvio.extraColors || extra.contains(appearance.settings.activeThemePreset) ? extra + standard : standard
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsSection(title: "Theme") {
                SettingsGroup { palette }
            }
            SettingsSection(title: "Display") {
                SettingsGroup {
                    SettingsSwitchRow(title: "AMOLED Black", subtitle: "Use pure black backgrounds for OLED screens.",
                                      isOn: $appearance.settings.activeAMOLED)
                    SettingsNavigationRow(title: "App Icon", subtitle: iconTitle(appearance.settings.dockIcon),
                        showsChevron: false, trailing: {
                            NuvioDockArtwork(style: appearance.settings.dockIcon, size: 44)
                        }, action: { showIcons = true })
                        .accessibilityIdentifier("settings-app-icon")
                    SettingsNavigationRow(title: "App Language",
                        subtitle: AppLanguageOption.label(for: appearance.settings.appLanguage)) { language = true }
                }
            }
            SettingsSection(title: "Fastio") {
                SettingsGroup {
                    InterfaceThemePicker()
                    NuvioPreferenceChoice(title: "Title display", selection: $appearance.settings.titleDisplay,
                        options: [TitleDisplayMode.logo, .text], label: { $0 == .logo ? "Logo artwork" : "Plain text" })
                    SettingsSwitchRow(title: "Show additional palettes", subtitle: "Gold, Jade, Rose Gold, Arctic Blue and Graphite.",
                                      isOn: $appearance.settings.nuvio.extraColors)
                }
            }
        }
        .sheet(isPresented: $showIcons) {
            NuvioPreferenceSheet(title: "Choose App Icon", width: width) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10),
                                         count: width < 360 ? 2 : 3), spacing: 10) {
                    ForEach(DockIconStyle.allCases) { icon in
                        NuvioIconChoice(style: icon, title: iconTitle(icon), selected: icon == appearance.settings.dockIcon) {
                            if icon != appearance.settings.dockIcon { appearance.settings.dockIcon = icon }
                            showIcons = false
                        }
                    }
                }
            }
        }
        .onChange(of: appearance.settings.appearanceProfileID) { _, _ in
            showIcons = false
            customEditor = false
            language = false
        }
        .sheet(isPresented: $customEditor) {
            NuvioCustomTheme(initial: custom) { colors in
                var next = appearance.settings
                next.activeCustomAccentColors = colors
                next.activeThemePreset = "custom"
                appearance.replace(next)
            }
        }
        .sheet(isPresented: $language) {
            LanguagePickerSheet(title: NuvioText.string("Choose Language"), options: AppLanguageOption.desktop,
                                selected: appearance.settings.appLanguage == "no" ? "nb" : appearance.settings.appLanguage) { code in
                if appearance.settings.appLanguage != code { appearance.settings.appLanguage = code }
            }
        }
    }

    private func iconTitle(_ icon: DockIconStyle) -> String {
        icon == .standard ? "Original" : icon.title
    }

    private var palette: some View {
        let columns = max(1, min(4, Int((width - 40 + 16) / 108)))
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16), count: columns), spacing: 16) {
            ForEach(choices, id: \.self) { name in
                let preset = ThemePreset(rawValue: name)
                let colors = preset?.desktopPalette ?? NuvioPalette.customDesktop(custom) ?? ThemePreset.white.desktopPalette
                NuvioAccentChoice(title: preset?.displayName ?? "Custom", colors: colors,
                        selected: appearance.settings.activeThemePreset == name, editable: preset == nil) {
                    if preset == nil { customEditor = true }
                    else if appearance.settings.activeThemePreset != name { appearance.settings.activeThemePreset = name }
                }
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 18)
    }
}

/// Uses the exact raster the Dock receives, including Ember's original plate.
/// Cache only the four small thumbnails for this process.
@MainActor
private struct NuvioDockArtwork: View {
    let style: DockIconStyle
    let size: CGFloat
    private static let thumbnails = Dictionary(uniqueKeysWithValues: DockIconStyle.allCases.compactMap { icon in
        icon.raster(pixels: 192).map { (icon, $0) }
    })

    var body: some View {
        Group {
            if let image = Self.thumbnails[style] {
                Image(decorative: image, scale: 2).resizable().interpolation(.high).scaledToFit()
            } else {
                FastioMark(size: size)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct NuvioIconChoice: View {
    let style: DockIconStyle
    let title: String
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        Button(action: action) {
            VStack(spacing: 8) {
                NuvioDockArtwork(style: style, size: 74)
                Text(NuvioText.string(title)).font(NuvioDesktop.font(13, selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Theme.ink : Theme.ink2)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 16)
            .background(selected ? Theme.focusBackground : Theme.raised, in: shape)
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 17))
                        .foregroundStyle(Theme.focusRing).padding(8).accessibilityHidden(true)
                }
            }
            .overlay { if hovering { shape.fill(Theme.ink.opacity(0.05)).allowsHitTesting(false) } }
            .contentShape(shape)
        }
        .buttonStyle(.plain).focusEffectDisabled().focused($focused)
        .fFocusRing(shape, isFocused: focused)
        .onHover { hovering = $0 }
        .accessibilityLabel(NuvioText.string(title)).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct NuvioAccentChoice: View {
    let title: String
    let colors: NuvioPalette
    let selected: Bool
    let editable: Bool
    let choose: () -> Void
    @State private var hover = false
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: choose) {
            VStack(spacing: 6) {
                ZStack {
                    Circle().fill(LinearGradient(colors: colors.accentGradient, startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 44, height: 44)
                    if selected || editable {
                        Image(systemName: selected ? "checkmark" : "pencil")
                            .font(.system(size: 18, weight: .semibold)).foregroundStyle(colors.onSecondary)
                    }
                }
                .frame(width: 56, height: 56)
                .overlay { if selected { Circle().strokeBorder(colors.focusRing, lineWidth: 2) } }
                Text(NuvioText.string(title)).font(NuvioDesktop.font(12, selected ? .semibold : .regular)).tracking(0.864)
                    .foregroundStyle(selected ? Theme.ink : Theme.ink2).lineLimit(2)
                    .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 4).padding(.vertical, 8)
            .background(Theme.ink.opacity(hover ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).focusEffectDisabled().focused($focused)
        .onHover { value in if hover != value { hover = value } }
        .fFocusRing(RoundedRectangle(cornerRadius: 12), isFocused: focused)
        .accessibilityLabel(editable ? "Edit custom theme" : title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct NuvioLayoutSettings: View {
    let open: (NuvioSettingsPage) -> Void
    @ObservedObject private var appearance = AppearanceStore.shared
    private var sidebar: Bool { appearance.settings.desktopNavigationLayout == .sidebar }
    private var styleLabel: String { sidebar ? "Sidebar Style" : "Top Bar Style" }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsSection(title: "Home") {
                SettingsGroup {
                    row(.route(.home), "Adjust home layout, content visibility, and poster behavior")
                    row(.route(.continueWatching), "Settings for the Continue Watching section.")
                    row(.route(.posters), "Tune card width and corner radius.")
                    row(.hover, "Configure poster hover cards and their opening delay.")
                }
            }
            SettingsSection(title: "Streams") {
                SettingsGroup { row(.route(.streams), "Stream result display and badge URL rules.") }
            }
            SettingsSection(title: "Detail Page") {
                SettingsGroup { row(.route(.meta), "Settings for the detail and episode screens.") }
            }
            SettingsSection(title: "Navigation Bar") {
                SettingsGroup {
                    NuvioPreferenceChoice(title: "Desktop Navigation", selection: $appearance.settings.desktopNavigationLayout,
                        options: DesktopNavigationLayout.allCases,
                        label: { $0 == .topBar ? "Top Bar" : "Sidebar" },
                        detail: { $0 == .topBar ? "Keep navigation above the content." : "Keep navigation beside the content." })
                    NuvioPreferenceChoice(title: styleLabel, selection: $appearance.settings.activeNavBarStyle,
                        options: [NavBarStyle.adaptive, .expanded, .compact], label: styleTitle,
                        detail: { style in
                            switch style {
                            case .expanded: "Show icons and labels."
                            case .compact: "Show icons only."
                            default: "Expand the labels when navigating."
                            }
                        })
                    if !sidebar {
                        SettingsSwitchRow(title: "Glass glow", subtitle: "Adds soft light around the floating bar.",
                                          isOn: $appearance.settings.activeNavBarGlow)
                    }
                }
            }
        }
    }

    private func row(_ destination: NuvioSettingsPage, _ subtitle: String) -> some View {
        SettingsNavigationRow(title: destination.title, subtitle: subtitle) { open(destination) }
    }

    private func styleTitle(_ style: NavBarStyle) -> String {
        switch style {
        case .expanded: "Always Expanded"
        case .compact: "Always Compact"
        default: "Adaptive"
        }
    }
}
