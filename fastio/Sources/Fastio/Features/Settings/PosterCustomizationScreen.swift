import SwiftUI

// MARK: - Poster Customization page
//
// Appearance › Poster Customization (`PosterCustomizationSettingsPage.kt`).
// Everything here is profile-scoped and applied by `HomePosterCard`, which
// backs Home shelves, Search results, Library grids and Details rails.

struct PosterCustomizationScreen: View {
    var onBack: () -> Void
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var enrichment = EnrichmentStore.shared
    @State private var showingTMDBKey = false
    @State private var draftTemplate = ""
    @State private var templateError: String?

    /// Something from the library when there is anything, so the preview is real.
    private var sample: MediaItem {
        if let saved = LibraryStore.shared.items.first(where: { $0.poster != nil }) { return saved.mediaItem }
        return MediaItem(
            id: "fastio:preview",
            type: .movie,
            name: "Sample Title",
            year: 2024,
            rating: 8.1
        )
    }

    private func binding<Value>(_ key: WritableKeyPath<PosterCustomization, Value>) -> Binding<Value> {
        Binding(
            get: { settings.posters[keyPath: key] },
            set: {
                var next = settings.posters
                next[keyPath: key] = $0
                settings.posters = next
            }
        )
    }

    private func previewBinding<Value>(_ key: WritableKeyPath<PosterHoverPreferences, Value>) -> Binding<Value> {
        Binding(get: { settings.posters.previews[keyPath: key] }, set: { value in
            var posters = settings.posters
            var preview = posters.previews
            preview[keyPath: key] = value
            posters.hoverPreview = preview
            settings.posters = posters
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

    private var artworkStyleSettings: some View {
        SettingsControlSection(title: "Artwork and depth") {
            SettingsPreferencePicker("Animated artwork", selection: Binding(
                get: { settings.posters.animatedArtwork ?? .always }, set: { settings.posters.animatedArtwork = $0 })) {
                ForEach(CatalogArtworkMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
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
        SettingsControlSection(title: "Custom poster URLs") {
            Text("Use {id}, {id_type}, {typed_id}, {type}, {shape} or a service ID such as {imdb_id}. A question mark makes a value optional; a pipe chooses the first available ID.")
                .font(FFont.caption).foregroundStyle(Theme.ink2)
            SecureField("https://example.com/{type}/{imdb_id|tmdb_id}.jpg", text: $draftTemplate)
                .accessibilityLabel("Poster URL template")
            HStack {
                PillButton(title: "Save template", height: 32) {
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
        SettingsPageChrome(title: "Posters", onBack: onBack) {
            VStack(alignment: .leading, spacing: 24) {
                SettingsControlSection(title: "Preview") {
                    HStack {
                        Spacer()
                        HomePosterCard(item: sample).environment(\.catalogCardStyle, settings.posters)
                        Spacer()
                    }
                    .padding(.vertical, 8)
                }

                artworkStyleSettings
                hoverSettings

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

                customArtSettings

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

                PillButton(title: "Reset poster customization", height: 32) {
                    if settings.posters.templateRevision != nil, let profile = settings.activeProfileID {
                        CustomPosterVault.shared.clear(profile)
                    }
                    draftTemplate = ""
                    templateError = nil
                    settings.posters = PosterCustomization()
                }
            }
            .onChange(of: settings.activeProfileID) { _, _ in draftTemplate = ""; templateError = nil }
            .sheet(isPresented: $showingTMDBKey) { TMDBKeySheet() }
        }
    }
}
