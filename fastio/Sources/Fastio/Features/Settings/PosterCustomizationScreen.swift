import SwiftUI

// MARK: - Poster Customization page
//
// Appearance › Poster Customization (`PosterCustomizationSettingsPage.kt`).
// Everything here is profile-scoped and applied by `HomePosterCard`, which
// backs Home shelves, Search results, Library grids and Details rails.

struct PosterCustomizationScreen: View {
    var onBack: () -> Void
    var hoverOnly = false
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var enrichment = EnrichmentStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingTMDBKey = false
    @Environment(\.settingsContentWidth) private var contentWidth
    @State private var resettingAll = false
    @State private var previewHovered = false
    @State private var draftTemplate = ""
    @State private var templateError: String?

    /// Something from the library when there is anything, so the preview is real.
    private var sample: MediaItem {
        if let saved = LibraryStore.shared.items.first(where: { $0.poster != nil }) { return saved.mediaItem }
        return MediaItem(
            id: "tt0816692",
            type: .movie,
            name: "Interstellar",
            year: 2014
        )
    }

    private func binding<Value>(_ key: WritableKeyPath<PosterCustomization, Value>) -> Binding<Value> {
        Binding(
            get: { settings.posters[keyPath: key] },
            set: {
                var next = settings.posters
                next[keyPath: key] = $0
                if settings.posters != next { settings.posters = next }
            }
        )
    }

    private func previewBinding<Value>(_ key: WritableKeyPath<PosterHoverPreferences, Value>) -> Binding<Value> {
        Binding(get: { settings.posters.previews[keyPath: key] }, set: { value in
            var posters = settings.posters
            var preview = posters.previews
            preview[keyPath: key] = value
            posters.hoverPreview = preview
            if settings.posters != posters { settings.posters = posters }
        })
    }

    private var hoverSettings: some View {
        SettingsControlSection(title: "Hover previews") {
            SettingsPreferenceToggle("Show poster preview", isOn: previewBinding(\.enabled))
            SettingsSliderRow(title: "Preview delay", value: previewBinding(\.delaySeconds), range: 0.5...5, step: 0.5,
                              enabled: settings.posters.previews.enabled) { $0.formatted() + " s" }
            SettingsPreferenceToggle("Play preview trailers", isOn: previewBinding(\.trailers))
                .disabled(!settings.posters.previews.enabled)
            SettingsPreferenceToggle("Trailer sound", isOn: previewBinding(\.sound))
                .disabled(!settings.posters.previews.enabled || !settings.posters.previews.trailers)
            SettingsSliderRow(title: "Trailer start time", value: previewBinding(\.startSeconds), range: 0...5, step: 1,
                              enabled: settings.posters.previews.enabled && settings.posters.previews.trailers) { "\(Int($0)) s" }
        }
    }

    private func depthBinding<Value>(_ key: WritableKeyPath<CardDepthStyle, Value>) -> Binding<Value> {
        Binding(get: { settings.posters.depth[keyPath: key] }, set: { value in
            var depth = settings.posters.depth
            depth[keyPath: key] = value
            settings.posters.cardDepth = depth
        })
    }

    private func depthControl(_ title: String, key: WritableKeyPath<CardDepthStyle, Double>,
                              presets: [(String, Double)]) -> some View {
        let value = depthBinding(key)
        return VStack(alignment: .leading, spacing: 4) {
            SettingsSliderRow(title: title, value: value, range: 0...100, step: 1) { "\(Int($0))%" }
            HStack(spacing: 8) {
                ForEach(presets, id: \.0) { label, percent in
                    PillButton(title: label, height: 28, isOn: value.wrappedValue == percent) { value.wrappedValue = percent }
                        .accessibilityLabel("\(title): \(label), \(Int(percent)) percent")
                        .accessibilityAddTraits(value.wrappedValue == percent ? .isSelected : [])
                }
            }
        }
    }

    private var animationSetting: some View {
        SettingsPreferencePicker("Animated artwork", selection: Binding(
            get: { settings.posters.animatedArtwork ?? .always },
            set: { if settings.posters.animatedArtwork != $0 { settings.posters.animatedArtwork = $0 } })) {
            ForEach(CatalogArtworkMode.allCases, id: \.self) { mode in
                Text(Theme.isNuvio && mode == .hover ? "On hover" : mode.rawValue).tag(mode)
            }
        }
    }

    private var artworkStyleSettings: some View {
        SettingsControlSection(title: Theme.isNuvio ? "Card Depth" : "Artwork and depth") {
            if !Theme.isNuvio { animationSetting }
            SettingsPreferenceToggle("Card depth", isOn: depthBinding(\.enabled))
            if settings.posters.depth.enabled {
                depthControl("Edge glow", key: \.edge, presets: [("Subtle", 28), ("Balanced", 42), ("Bold", 56)])
                depthControl("Sheen", key: \.sheen, presets: [("Off", 0), ("Soft", 10), ("Bright", 16)])
                depthControl("Edge coverage", key: \.coverage, presets: [("Top", 0), ("Half", 50), ("Full", 100)])
                ForEach(CardDepthSurface.allCases, id: \.self) { surface in
                    SettingsPreferenceToggle(surface.rawValue, isOn: Binding(
                        get: { settings.posters.depth.surfaces.contains(surface) },
                        set: { include in
                            var next = settings.posters.depth
                            if include { next.surfaces.insert(surface) } else { next.surfaces.remove(surface) }
                            settings.posters.cardDepth = next
                        }
                    ))
                }
            }
        }
    }

    private var customArtSettings: some View {
        SettingsControlSection(title: Theme.isNuvio ? "Custom Poster Source" : "Custom poster URLs") {
            Text("Use {id}, {id_type}, {typed_id}, {type}, {shape} or a service ID such as {imdb_id}. Use ? for an optional value or | to choose the first available ID. Missing values fall back to the original poster.")
                .font(FFont.caption).foregroundStyle(Theme.ink2)
            SecureField("https://example.com/{type}/{imdb_id|tmdb_id}.jpg", text: $draftTemplate)
                .accessibilityLabel("Poster URL template")
            HStack {
                PillButton(title: Theme.isNuvio ? "Save" : "Save template", height: 32) {
                    guard let profile = settings.activeProfileID else { return }
                    do {
                        let revision = try CustomPosterVault.shared.save(draftTemplate, profile: profile)
                        settings.posters.templateRevision = revision
                        draftTemplate = ""
                        templateError = nil
                    } catch {
                        templateError = (error as? SourceServiceError)?.errorDescription ?? "Could not save this template."
                    }
                }.disabled(draftTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if settings.posters.templateRevision != nil {
                    Button("Clear template") {
                        if let profile = settings.activeProfileID { CustomPosterVault.shared.clear(profile) }
                        settings.posters.templateRevision = nil
                        draftTemplate = ""
                        templateError = nil
                    }
                }
            }
            if let templateError { Text(templateError).font(FFont.caption).foregroundStyle(Theme.warn) }
            if settings.posters.templateRevision != nil {
                if let host = CustomPosterVault.shared.template(profile: settings.activeProfileID,
                        revision: settings.posters.templateRevision)?.host {
                    Text("Image service · " + host).font(FFont.caption).foregroundStyle(Theme.ink2)
                } else {
                    Text("Enter the template for this profile on this Mac.").font(FFont.caption).foregroundStyle(Theme.ink2)
                }
                ForEach(CustomPosterSurface.allCases, id: \.self) { surface in
                    SettingsPreferenceToggle(surface.rawValue, isOn: Binding(
                        get: { settings.posters.templateSurfaces?.contains(surface) != false },
                        set: { enabled in
                            var next = settings.posters.templateSurfaces ?? Set(CustomPosterSurface.allCases)
                            if enabled { next.insert(surface) } else { next.remove(surface) }
                            settings.posters.templateSurfaces = next
                        }
                    ))
                }
            }
        }
    }

    var body: some View {
        if hoverOnly {
            SettingsPageChrome(title: "Hover Preview", onBack: onBack) {
                VStack(alignment: .leading, spacing: Theme.isNuvio ? 18 : 24) {
                    SettingsControlSection(title: "Behavior") {
                        SettingsSwitchRow(title: "Enable Hover Preview",
                            subtitle: "Show a larger preview after hovering over a poster.", isOn: previewBinding(\.enabled))
                        SettingsSliderRow(title: "Open Delay",
                            subtitle: "How long a poster must be hovered before its preview opens.",
                            value: previewBinding(\.delaySeconds), range: 0.5...5, step: 0.5,
                            enabled: settings.posters.previews.enabled) { $0.formatted() + " s" }
                    }
                    trailerSettings
                }
            }
        } else {
            posterPage
        }
    }

    private var trailerSettings: some View {
        let preferences = settings.posters.previews
        return SettingsControlSection(title: "Trailer") {
            SettingsSwitchRow(title: "Preview Trailers", subtitle: "Play a trailer in the hover preview when one is available.",
                              isOn: previewBinding(\.trailers), enabled: preferences.enabled)
            SettingsSwitchRow(title: "Play with Sound", subtitle: "Play hover preview trailers with audio. Turn this off to keep previews muted.",
                              isOn: previewBinding(\.sound), enabled: preferences.enabled && preferences.trailers)
            SettingsSliderRow(title: "Trailer Start Time",
                              subtitle: "Choose how far into the trailer the hover preview begins.",
                              value: previewBinding(\.startSeconds), range: 0...5, step: 1,
                              enabled: preferences.enabled && preferences.trailers) { "\(Int($0)) s" }
            SettingsSwitchRow(title: "Home Banner Trailers", subtitle: "Play the trailer behind the Home banner when one is available. It starts muted.",
                              isOn: Binding(get: { settings.home.playsBannerTrailers }, set: {
                                  if settings.home.playsBannerTrailers != $0 { settings.home.playsBannerTrailers = $0 }
                              }), enabled: settings.home.showHero)
        }
    }

    /// Use the card renderer's depth and artwork policy. The artwork loader is
    /// disk-only so opening Settings never starts a catalog or image request.
    private var liveCardPreview: some View {
        let style = settings.posters
        let metrics = NuvioPosterPreviewMetrics(style)
        let saved = LibraryStore.shared.items.first { $0.poster != nil }
        let item = saved ?? SettingsPreviewArt.defaults[0]
        let layout = contentWidth >= metrics.width + 238 ?
            AnyLayout(HStackLayout(alignment: .top, spacing: 24)) :
            AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
        return VStack(alignment: .leading, spacing: 10) {
            Text(NuvioText.string("Live Preview")).jbs(15, .semibold)
            layout {
                previewArtwork(item: item, saved: saved != nil, style: style, metrics: metrics)
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(NuvioText.string("Width")): \(Int(metrics.width))dp").jbs(14)
                    Text("\(NuvioText.string("Corner radius")): \(Int(metrics.radius))dp").jbs(14)
                    Text("\(NuvioText.string("Height")): \(Int(metrics.height))dp").jbs(12)
                        .tracking(0.48).foregroundStyle(Theme.ink3)
                }
                .monospacedDigit().fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func previewArtwork(item: LibraryItem, saved: Bool, style: PosterCustomization,
                                metrics: NuvioPosterPreviewMetrics) -> some View {
        let shape = RoundedRectangle(cornerRadius: metrics.radius, style: .circular)
        let wide = style.shape == .landscape
        return VStack(alignment: .leading, spacing: 6) {
            SettingsPreviewArt.cover(item, wide: wide)
                .frame(width: metrics.width, height: metrics.height)
                .overlay(alignment: .bottomLeading) {
                    if wide && style.alwaysShowLandscapeClearlogo {
                        if let logo = item.logo.flatMap(URL.init(string:)) {
                            CachedImage(url: logo, contentMode: .fit, targetSize: CGSize(width: 100, height: 36),
                                        diskOnly: true) { Color.clear } failure: { Color.clear }
                                .frame(width: metrics.width * 0.65, height: metrics.height * 0.36)
                                .padding(8)
                        }
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if saved && style.showLibraryBadge && style.shape != .circle {
                        Image(systemName: "bookmark.fill").font(.system(size: 11))
                            .foregroundStyle(.white).padding(6).background(.black.opacity(0.68), in: Circle())
                            .padding(6).accessibilityLabel(NuvioText.string("In library"))
                    }
                }
                .clipShape(shape)
                .overlay { shape.strokeBorder(Color(hex: "49454F"), lineWidth: 1) }
                .catalogArtwork(shape, surface: .posters, highlighted: previewHovered)
                .environment(\.catalogCardStyle, style)
                .animation(NuvioDesktop.tween(220, reduced: reduceMotion), value: metrics.radius)
                .animation(NuvioDesktop.tween(280, reduced: reduceMotion), value: metrics.width)
            if style.labels == .always || (style.labels == .hover && previewHovered) {
                Text(item.name).font(NuvioDesktop.font(12, .semibold)).lineLimit(1)
                    .frame(width: metrics.width, alignment: .leading)
            }
        }
        .onHover { previewHovered = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(item.name), \(style.shape.rawValue)")
    }

    private var desktopCardSettings: some View {
        NuvioResetSection(title: "Poster Card Style", reset: {
            var next = settings.posters
            next.resetDesktopCardStyle()
            if settings.posters != next { settings.posters = next }
        }) {
            SettingsControlGroup {
                VStack(alignment: .leading, spacing: 14) {
                    Text(NuvioText.string("Tune card width and corner radius."))
                        .font(NuvioDesktop.font(14)).foregroundStyle(Theme.ink3)
                    liveCardPreview
                    Rectangle().fill(Color(hex: "49454F")).frame(height: 1)
                }
                NuvioPosterOptionRow<Double>(title: "Width", options: [
                    ("Compact", 104), ("Dense", 112), ("Standard", 120),
                    ("Balanced", 126), ("Comfort", 134), ("Large", 140)
                ], value: binding(\.cardWidth))
                NuvioPosterOptionRow<CGFloat>(title: "Corner Radius", options: [
                    ("Sharp", 0), ("Subtle", 4), ("Classic", 8), ("Rounded", 12), ("Pill", 16)
                ], value: binding(\.desktopCornerRadius))
                SettingsPreferenceToggle("Landscape Posters", isOn: Binding(get: { settings.posters.shape == .landscape }, set: {
                    binding(\.shape).wrappedValue = $0 ? .landscape : .poster
                }))
                SettingsPreferenceToggle("Hide labels", isOn: Binding(get: { settings.posters.labels == .never }, set: {
                    binding(\.labels).wrappedValue = $0 ? .never : .always
                }))
                SettingsPreferenceToggle("Always backdrop with logo for landscape posters",
                                         isOn: binding(\.alwaysShowLandscapeClearlogo))
                NuvioPosterOptionRow<CatalogArtworkMode>(title: "Animated artwork", options: [
                    ("Always", .always), ("On hover", .hover), ("Off", .off)
                ], value: Binding(get: { settings.posters.animatedArtwork ?? .always },
                                  set: { binding(\.animatedArtwork).wrappedValue = $0 }))
                SettingsPreferenceToggle("Show \"In library\" badge", isOn: binding(\.showLibraryBadge))
            }
        }
    }

    private var posterPage: some View {
        SettingsPageChrome(title: Theme.isNuvio ? "Poster Card Style" : "Posters", onBack: onBack) {
            VStack(alignment: .leading, spacing: Theme.isNuvio ? 18 : 24) {
                if Theme.isNuvio {
                    desktopCardSettings
                } else {
                    SettingsControlSection(title: "Preview") {
                        HStack {
                            Spacer()
                            HomePosterCard(item: sample).environment(\.catalogCardStyle, settings.posters)
                            Spacer()
                        }
                        .padding(.vertical, 8)
                    }
                }

                if Theme.isNuvio {
                    customArtSettings
                    NuvioCardDepthControls()
                } else {
                    artworkStyleSettings
                    hoverSettings
                }

                SettingsControlSection(title: "Shape") {
                    SettingsPreferencePicker("Poster shape", selection: binding(\.shape)) {
                        ForEach(PosterShape.allCases) { shape in
                            Text(shape.rawValue).tag(shape)
                        }
                    }
                }

                SettingsControlSection(title: "Labels and badges") {
                    SettingsPreferencePicker("Title label", selection: binding(\.labels)) {
                        ForEach(PosterLabelMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    SettingsPreferencePicker("Rating badge", selection: binding(\.badgeSource)) {
                        ForEach(PosterBadgeSource.allCases) { source in
                            Text(source.rawValue).tag(source)
                        }
                    }
                }

                if !Theme.isNuvio {
                    SettingsControlSection(title: "Card") {
                        SettingsSliderRow(title: "Card width", value: binding(\.cardWidth), range: 90...180, step: 2) {
                            "\(Int($0)) pt"
                        }
                        SettingsPreferenceToggle("Border", isOn: binding(\.showBorder))
                        SettingsPreferenceToggle("Shadow", isOn: binding(\.showShadow))
                        SettingsPreferenceToggle("Scale on hover", isOn: binding(\.hoverScale))
                        Text("Rails that request an explicit width keep their own size; every other poster follows these values.")
                            .font(FFont.caption)
                            .foregroundStyle(Theme.ink2)
                    }
                }

                if !Theme.isNuvio { customArtSettings }

                SettingsControlSection(title: "Poster art") {
                    SettingsPreferencePicker("Poster art", selection: Binding(
                        get: { settings.posters.artSource },
                        set: { value in
                            var next = settings.posters
                            next.posterArt = value
                            settings.posters = next
                        }
                    )) {
                        ForEach(PosterArtSource.allCases) { source in
                            Text(source.rawValue).tag(source)
                        }
                    }
                    if settings.posters.artSource == .pictorium {
                        SettingsPreferenceField("Instance URL", text: Binding(
                            get: { settings.posters.pictoriumInstance },
                            set: { value in
                                var next = settings.posters
                                next.pictoriumURL = value
                                settings.posters = next
                            }
                        ))
                        // Pictorium needs the key, so it can be entered right here.
                        SettingsStaticRow(title: "TMDB API key") {
                            let saved = !enrichment.settings.trimmedTMDBKey.isEmpty
                            HStack(spacing: 10) {
                                Text(saved ? "Saved" : "Not set")
                                    .foregroundStyle(saved ? Theme.ink2 : Theme.lamp)
                                PillButton(title: saved ? "Change…" : "Add key…", height: 32) { showingTMDBKey = true }
                            }
                        }
                        Text("Posters fall back to TMDB when Pictorium is unavailable.")
                            .font(FFont.caption)
                            .foregroundStyle(Theme.ink2)
                    }
                }

                PillButton(title: "Reset poster customization", height: 32) { resettingAll = true }
                    .confirmationDialog("Reset all poster settings?", isPresented: $resettingAll) {
                        Button("Reset all", role: .destructive) {
                            if settings.posters.templateRevision != nil, let profile = settings.activeProfileID {
                                CustomPosterVault.shared.clear(profile)
                            }
                            draftTemplate = ""
                            templateError = nil
                            settings.posters = PosterCustomization()
                        }
                    } message: {
                        Text("This also removes this profile’s custom poster URL and resets hover previews.")
                    }
            }
            .onChange(of: settings.activeProfileID) { _, _ in draftTemplate = ""; templateError = nil; resettingAll = false; showingTMDBKey = false }
            .sheet(isPresented: $showingTMDBKey) { TMDBKeySheet() }
        }
    }
}

/// The dimensions in Settings are the base dp values, before the desktop
/// shelf's scale is applied. Keep the primary reset separate from lookups,
/// custom poster credentials, depth and hover behaviour.
struct NuvioPosterPreviewMetrics: Equatable {
    let width: CGFloat
    let height: CGFloat
    let radius: CGFloat

    init(_ style: PosterCustomization) {
        let base = style.width.isFinite ? min(196, max(72, style.width)) : 126
        width = base
        switch style.shape {
        case .poster: height = floor(base * 1.5)
        case .landscape: height = floor(base / 1.77)
        case .square, .circle: height = base
        }
        radius = style.shape == .circle ? base / 2 : style.desktopCornerRadius
    }
}

extension PosterCustomization {
    mutating func resetDesktopCardStyle() {
        let defaults = PosterCustomization()
        cardWidth = defaults.cardWidth
        desktopRadius = defaults.desktopRadius
        shape = defaults.shape
        labels = defaults.labels
        preferLandscapeClearlogo = defaults.preferLandscapeClearlogo
        animatedArtwork = defaults.animatedArtwork
        displayLibraryBadge = defaults.displayLibraryBadge
    }
}
