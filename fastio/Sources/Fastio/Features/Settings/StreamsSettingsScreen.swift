import SwiftUI

struct StreamsSettingsScreen: View {
    var onBack: (() -> Void)? = nil
    @ObservedObject private var settings = Settings.shared

    @ObservedObject private var plugins = PluginStore.shared
    @State private var tuning = "Confirmed cached"

    private func binding<Value>(_ keyPath: WritableKeyPath<StreamSelectionSettings, Value>) -> Binding<Value> {
        Binding(get: { settings.streamSelection[keyPath: keyPath] }, set: { value in
            var selection = settings.streamSelection
            selection[keyPath: keyPath] = value
            settings.streamSelection = selection
        })
    }

    private func scoreBinding<Value>(_ key: WritableKeyPath<StreamScoreProfile, Value>) -> Binding<Value> {
        Binding(get: { settings.streamSelection.scoreProfile[keyPath: key] }, set: { value in
            var selection = settings.streamSelection
            selection.scoreProfile[keyPath: key] = value
            settings.streamSelection = selection
        })
    }

    private var scoringControls: some View {
        SettingsControlSection(title: "Preference scoring") {
            SettingsPreferencePicker("Picture", selection: scoreBinding(\.picture)) {
                ForEach(StreamPicturePreference.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            SettingsPreferencePicker("Dynamic range", selection: scoreBinding(\.dynamicRange)) {
                ForEach(StreamRangePreference.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            SettingsPreferencePicker("Cached sources", selection: scoreBinding(\.cache)) {
                ForEach(StreamCachePreference.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            SettingsPreferenceToggle("Prioritize home theater audio", isOn: scoreBinding(\.theaterAudio))
            SettingsPreferenceToggle("Require a minimum score", isOn: Binding(
                get: { settings.streamSelection.scoreProfile.minimum != nil },
                set: { scoreBinding(\.minimum).wrappedValue = $0 ? 0 : nil }))
            if let minimum = settings.streamSelection.scoreProfile.minimum {
                SettingsStaticRow(title: "Minimum score") {
                    Stepper("\(minimum) points", value: Binding(get: { settings.streamSelection.scoreProfile.minimum ?? 0 },
                        set: { scoreBinding(\.minimum).wrappedValue = $0 }), in: -3000...2000, step: 25)
                }
            }
            DisclosureGroup("Custom trait points") {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("Release trait", selection: $tuning) {
                        ForEach(StreamScoreProfile.tunableTraits, id: \.self) { Text($0).tag($0) }
                    }
                    if let points = settings.streamSelection.scoreProfile.overrides?[tuning] {
                        HStack {
                            TextField("Points", value: Binding(get: { points }, set: {
                                setCustomPoints(min(10_000, max(-10_000, $0)))
                            }), format: .number)
                                .frame(width: 92)
                            PillButton(title: "Use default", height: 28) { setCustomPoints(nil) }
                        }
                    } else {
                        PillButton(title: "Set custom points", height: 28) { setCustomPoints(0) }
                    }
                }.padding(.vertical, 8)
            }
            Text("Open Source info in the picker to see the points each release earned.")
                .font(FFont.caption).foregroundStyle(Theme.ink2)
        }
    }

    private func setCustomPoints(_ value: Int?) {
        var selection = settings.streamSelection
        var overrides = selection.scoreProfile.overrides ?? [:]
        overrides[tuning] = value
        selection.scoreProfile.overrides = overrides.isEmpty ? nil : overrides
        settings.streamSelection = selection
    }

    private func allowedSources(_ title: String, options: [(UUID, String)],
                                key: WritableKeyPath<StreamSelectionSettings, Set<UUID>?>) -> some View {
        DisclosureGroup(title) {
            VStack(alignment: .leading, spacing: 8) {
                if options.isEmpty { Text("No enabled sources.").font(FFont.caption) }
                ForEach(options, id: \.0) { id, name in
                    SettingsPreferenceToggle(name, isOn: Binding(get: {
                        settings.streamSelection[keyPath: key]?.contains(id) ?? true
                    }, set: { enabled in
                        let all = Set(options.map(\.0))
                        var ids = settings.streamSelection[keyPath: key] ?? all
                        if enabled { ids.insert(id) } else { ids.remove(id) }
                        binding(key).wrappedValue = ids == all ? nil : ids
                    }))
                }
                if settings.streamSelection[keyPath: key] != nil {
                    Button("Allow all enabled sources") { binding(key).wrappedValue = nil }
                }
            }
        }
    }

    var body: some View {
        SettingsPageChrome(title: "Streams", subtitle: "Choose sources, sorting, filters and autoplay.", onBack: onBack) {
            VStack(alignment: .leading, spacing: 24) {
                SettingsControlSection(title: "Selection") {
                    SettingsPreferencePicker("Sort", selection: binding(\.sortMode)) {
                        ForEach(StreamSortMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    SettingsPreferencePicker("Autoplay", selection: binding(\.autoplayMode)) {
                        ForEach(StreamAutoplayMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if settings.streamSelection.autoplayMode != .manual {
                        SettingsPreferenceToggle("Try another matching source if startup fails", isOn: binding(\.retriesStartup))
                            .disabled(settings.playback.externalPlayerEnabled)
                        if settings.streamSelection.retriesStartup && !settings.playback.externalPlayerEnabled {
                            SettingsSliderRow(title: "Maximum startup attempts", value: Binding(
                                get: { Double(settings.streamSelection.maximumAttempts) },
                                set: { binding(\.maximumAttempts).wrappedValue = Int($0) }), range: 1...10, step: 1) { "\(Int($0))" }
                            SettingsSliderRow(title: "Time per source", value: Binding(
                                get: { Double(settings.streamSelection.startupTimeout) },
                                set: { binding(\.startupTimeout).wrappedValue = Int($0) }), range: 5...45, step: 5) { "\(Int($0)) s" }
                        }
                        SettingsPreferencePicker("Wait for sources", selection: binding(\.discoveryWait)) {
                            ForEach(StreamSelectionSettings.discoveryWaitOptions, id: \.self) { value in
                                Text(value < 0 ? "All sources" : value == 0 ? "First match" : "\(value) s").tag(value)
                            }
                        }
                        SettingsPreferencePicker("Automatic source scope", selection: binding(\.sourceScope)) {
                            ForEach(StreamAutoplayScope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        if settings.streamSelection.sourceScope != .plugins {
                            allowedSources("Allowed addons", options: settings.addons.filter(\.enabled).map { ($0.id, $0.name) }, key: \.autoplayAddonIDs)
                        }
                        if settings.streamSelection.sourceScope != .addons {
                            allowedSources("Allowed plugins", options: plugins.repositories.filter(\.enabled).map { ($0.id, $0.manifest.name) }, key: \.autoplayPluginIDs)
                        }
                    }
                    if settings.streamSelection.autoplayMode == .regexMatch {
                        Menu("Choose a preset") {
                            ForEach(StreamRegexPreset.all) { preset in
                                Button(preset.title) { binding(\.autoplayRegex).wrappedValue = preset.pattern }
                            }
                        }
                        .accessibilityLabel("Choose an autoplay regex preset")
                        SettingsPreferenceField("Name / provider regex", text: binding(\.autoplayRegex))
                        if !settings.streamSelection.regexIsValid {
                            Text("Enter a valid, nonempty regular expression.").foregroundStyle(Theme.lamp)
                        }
                    }
                    Text("Once a matching source is ready, autoplay counts down for 3 seconds. Any interaction cancels it.")
                        .font(FFont.caption)
                    SettingsSliderRow(title: "Maximum results per addon", value: Binding(
                        get: { Double(settings.streamSelection.resultLimit) },
                        set: { binding(\.resultLimit).wrappedValue = Int($0) }
                    ), range: 10...500, step: 10) { "\(Int($0))" }
                }
                if settings.streamSelection.usesScore { scoringControls }
                SettingsControlSection(title: "Filters") {
                    SettingsPreferenceToggle("Cached / instant only", isOn: binding(\.cachedOnly))
                    SettingsChipRow(title: "Hide resolutions", options: ["2160p", "1440p", "1080p", "720p", "480p", "CAM"].map { ($0, $0) },
                                    isOn: { settings.streamSelection.excludedResolutions.contains($0) }) { quality in
                        var selection = settings.streamSelection
                        if !selection.excludedResolutions.insert(quality).inserted { selection.excludedResolutions.remove(quality) }
                        settings.streamSelection = selection
                    }
                    SettingsPreferenceField("Hide tags, separated by commas", text: binding(\.excludedTags))
                    SettingsPreferenceField("Required language tag", text: binding(\.requiredLanguage))
                    Text("Filters match advertised tags only; missing language metadata cannot be inferred.")
                        .font(FFont.caption)
                    PillButton(title: "Clear filters", height: 32) {
                        var selection = settings.streamSelection
                        selection.clearFilters()
                        settings.streamSelection = selection
                    }
                }
                SettingsControlSection(title: "Sources") {
                    Text("Enabled addons, selected media-server libraries and enabled plugin repositories provide streams.")
                        .font(FFont.caption)
                    ForEach(settings.addons.filter(\.enabled)) { addon in
                        SettingsPreferenceToggle(addon.name, isOn: Binding(
                            get: { !settings.streamSelection.excludedAddonIDs.contains(addon.id) },
                            set: { enabled in
                                var selection = settings.streamSelection
                                if enabled { selection.excludedAddonIDs.remove(addon.id) }
                                else { selection.excludedAddonIDs.insert(addon.id) }
                                settings.streamSelection = selection
                            }))
                    }
                }
                SettingsControlSection(title: "External player") {
                    SettingsStaticRow(title: "Opens in", subtitle: settings.streamSelection.externalPlayerApplicationPath.map {
                        URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent
                    } ?? "The system's link handler, which may be a browser") {
                        HStack(spacing: 8) {
                            if settings.streamSelection.externalPlayerApplicationPath != nil {
                                PillButton(title: "Use system", height: 32) {
                                    var selection = settings.streamSelection
                                    selection.externalPlayerApplicationPath = nil
                                    settings.streamSelection = selection
                                }
                            }
                            PillButton(title: "Choose app…", height: 32) { ExternalPlayerLauncher.shared.chooseApplication() }
                        }
                    }
                    Text("URL handoff only. External players may not report progress or accept custom HTTP headers.")
                        .font(FFont.caption)
                }
                PillButton(title: "Reset streams", height: 32) { settings.streamSelection = StreamSelectionSettings() }
            }
        }
    }
}
