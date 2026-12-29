import SwiftUI

/// Used both in the Accounts ledger and as a standalone onboarding destination.
struct IntegrationsSettingsScreen: View {
    let onBack: () -> Void
    let onOpenDebrid: () -> Void
    var onOpenTracking: ((String) -> Void)? = nil
    var onOpenNextEpisode: (() -> Void)? = nil
    var scrobbleControls = false

    @Environment(\.settingsLedger) private var ledger
    @Environment(\.settingsRowTarget) private var rowTarget
    @Environment(\.settingsContentWidth) private var ledgerWidth
    @Environment(\.integrationsImportPanel) private var importPanel
    @Environment(\.integrationsInlineInspector) private var inlineInspector
    @Environment(\.integrationsTimeline) private var timeline
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var enrichment = EnrichmentStore.shared
    @State private var showingTMDB = false
    @State private var showingStremio = false
    @State private var showingTracking = false
    @State private var trackingTarget: String?
    @State private var localImport = false
    @State private var standaloneWidth: CGFloat = 500
    @State private var mount = BrowseMount.primary

    var body: some View {
        SettingsPageChrome(title: "Integrations", onBack: onBack) {
            content
                .id(settings.activeProfileID)
                .environment(\.settingsContentWidth, ledger == nil ? standaloneWidth : ledgerWidth)
                .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded(.down) } action: { width in
                    if ledger == nil, width > 0, width != standaloneWidth { standaloneWidth = width }
                }
        }
        .sheet(isPresented: $showingStremio) { AnyView(StremioImportSheet()) }
        .sheet(isPresented: $showingTMDB) { AnyView(TMDBKeySheet()) }
        .sheet(isPresented: $localImport) {
            AnyView(IntegrationsMoctalePanel(profile: settings.activeProfileID, close: { localImport = false })
                .frame(width: 500, height: 520))
        }
        .sheet(isPresented: $showingTracking) {
            AnyView(TrackingSettingsView(onBack: { showingTracking = false })
                .environment(\.settingsLedger, nil)
                .environment(\.settingsEmbeddedPage, false)
                .environment(\.settingsInlinePage, false)
                .environment(\.settingsRowTarget, trackingTarget)
                .frame(width: 620, height: 600))
        }
        .onChange(of: settings.activeProfileID) { _, _ in
            if localImport { localImport = false }
            if showingTracking { showingTracking = false }
            if showingStremio { showingStremio = false }
        }
        .task(id: rowTarget) {
            guard let rowTarget else { return }
            if rowTarget == "Moctale" {
                openImport()
            } else if ["API key or read token", "Language (for example en-US)", "Enable TMDB enrichment"].contains(rowTarget) {
                showingTMDB = true
            }
        }
    }

    private var content: some View {
        // A named setting must be available for the initial scroll request.
        let stage: BrowseMount = rowTarget == nil ? mount : .complete
        return VStack(alignment: .leading, spacing: 28) {
            IntegrationsDebridSection(profile: settings.activeProfileID, open: onOpenDebrid)
            listsAndReviews
            if stage != .primary {
                AnyView(SettingsSection(title: "Recommendations") {
                    SettingsGroup { AppleMusicSettingsRow() }
                })
                IntegrationsTrackingSection(profile: settings.activeProfileID, configure: configure,
                                            openNextEpisode: onOpenNextEpisode, scrobbleControls: scrobbleControls)
                if inlineInspector { IntegrationsInspector(timeline: timeline) }
            }
            if stage == .complete {
                AnyView(librarySection)
                if ledger != nil { DiscordPresenceSettings() }
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(SettingsLedgerStyle.ink)
        .buttonStyle(.bordered)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await BrowseMount.finish($mount) }
    }

    private var librarySection: some View {
        SettingsSection(title: "Library and metadata") {
            SettingsGroup {
                SettingsNavigationRow(title: "Import from Stremio",
                    subtitle: "Saved titles, watched episodes and resume positions",
                    systemImage: "square.and.arrow.down") { showingStremio = true }
                SettingsNavigationRow(title: "TMDB Enrichment", subtitle: tmdbSubtitle,
                                      systemImage: "film.fill") { showingTMDB = true }
            }
        }
    }

    private var listsAndReviews: some View {
        VStack(alignment: .leading, spacing: 0) {
            IntegrationsHeading(title: "Lists and reviews", count: 2) { EmptyView() }
            LetterboxdUsernameField(profile: settings.activeProfileID)
            IntegrationsMoctaleRow(profile: settings.activeProfileID,
                                   selected: importPanel?.wrappedValue ?? localImport, open: openImport)
        }
    }

    private func openImport() {
        if let importPanel {
            if !importPanel.wrappedValue { importPanel.wrappedValue = true }
        } else if !localImport {
            localImport = true
        }
    }

    private func configure(_ target: String) {
        if let onOpenTracking { onOpenTracking(target) }
        else {
            trackingTarget = target
            showingTracking = true
        }
    }

    private var tmdbSubtitle: String {
        let settings = enrichment.settings
        if settings.isTMDBConfigured { return "Configured · \(settings.tmdbLanguage)" }
        return "Add a v3 key or v4 token for cast, trailers and recommendations."
    }
}

/// Shared with Poster Customization, where Pictorium needs the same key.
struct TMDBKeySheet: View {
    @ObservedObject private var store = EnrichmentStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var language = "en-US"
    @State private var enabled = true
    @State private var modules = Set(TmdbModule.allCases)
    @State private var status: String?
    @State private var isTesting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("TMDB enrichment").font(FFont.page)
                Spacer()
                Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close TMDB enrichment") { dismiss() }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Paste a TMDB API key (v3, 32 characters) or a v4 read access token. Stored locally and sent only to api.themoviedb.org.")
                        .font(FFont.caption)
                        .foregroundStyle(Theme.ink2)
                    SettingsControlGroup {
                        SettingsPreferenceField("API key or read token", text: $key, secure: true)
                        SettingsPreferenceField("Language (for example en-US)", text: $language)
                        SettingsPreferenceToggle("Enable TMDB enrichment", isOn: $enabled)
                    }

                    if enabled {
                        Text("Use TMDB for").font(FFont.body.weight(.semibold))
                        SettingsControlGroup {
                            ForEach(TmdbModule.allCases, id: \.self) { module in
                                SettingsPreferenceToggle(module.title, isOn: Binding(
                                    get: { modules.contains(module) },
                                    set: { value in
                                        if value { modules.insert(module) } else { modules.remove(module) }
                                    }
                                ))
                            }
                        }
                    }
                }
                .padding(.horizontal, 2)
            }
            .frame(maxHeight: 420)
            if let status {
                Text(status)
                    .font(FFont.caption)
                    .foregroundStyle(Theme.ink2)
            }
            HStack {
                PillButton(title: "Test", height: 32) {
                    Task { await test() }
                }
                .disabled(key.isEmpty || isTesting)
                Spacer()
                PillButton(title: "Cancel", height: 32) { dismiss() }
                PillButton(title: "Save", height: 32, isOn: true) {
                    store.update { settings in
                        settings.tmdbAPIKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
                        settings.tmdbLanguage = language.trimmingCharacters(in: .whitespacesAndNewlines)
                        settings.tmdbEnabled = enabled
                        settings.tmdbModules = modules
                    }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(enabled && key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if isTesting { FLoader() }
        }
        .padding(24)
        .frame(width: 460)
        .background(Theme.canvas, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .font(FFont.body).foregroundStyle(Theme.ink)
        .artContext(false)
        .buttonStyle(.glass)
        .tint(Theme.ink)
        .onExitCommand { dismiss() }
        .onAppear {
            key = store.settings.tmdbAPIKey
            language = store.settings.tmdbLanguage
            enabled = store.settings.tmdbEnabled
            modules = store.settings.tmdbModules
        }
    }

    private func test() async {
        isTesting = true
        status = nil
        defer { isTesting = false }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard EnrichmentSettings.looksLikeTMDBKey(trimmed) else {
            status = "That key does not look valid."
            return
        }
        do {
            let message = try await TmdbClient(
                settings: EnrichmentSettings(tmdbAPIKey: trimmed, tmdbLanguage: language)
            ).testConnection()
            status = message
        } catch {
            status = "Connection failed. Check the key and network."
        }
    }
}

private struct LetterboxdUsernameField: View {
    let profile: UUID?
    #if DEBUG
    var isolatedEditor: LetterboxdIsolatedEditor? = nil
    #endif
    @Environment(\.integrationsFixture) private var fixture
    @Environment(\.settingsRowTarget) private var rowTarget
    @Environment(\.settingsContentWidth) private var width
    @Environment(\.integrationsInitialPanel) private var initialPanel
    @State private var draft = LetterboxdUsernameDraft()
    @State private var editing = false
    @FocusState private var focused: Bool

    private var valid: Bool { LetterboxdUsernameDraft.accepts(draft.text) }
    private var username: String { destination?.letterboxdUsername ?? "" }

    private var destination: Settings? {
        guard fixture == nil else { return nil }
        #if DEBUG
        if let isolatedEditor { return isolatedEditor.destination(for: profile) }
        #endif
        guard !IntegrationsAccess.isPreview, let profile, Settings.shared.activeProfileID == profile else { return nil }
        return .shared
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            IntegrationsRow(title: "Letterboxd", initial: "L", fact: fact,
                            target: "Letterboxd username", selected: editing) {
                if editing {
                    editor
                } else {
                    IntegrationsStatus(username.isEmpty ? "Not set" : "Saved", username.isEmpty ? .off : .on)
                    Button(username.isEmpty ? "Add…" : "Edit", action: begin)
                        .buttonStyle(.plain).foregroundStyle(SettingsLedgerStyle.secondary)
                        .accessibilityLabel("Edit Letterboxd username")
                        .disabled(profile == nil)
                }
            }
            if editing && !valid {
                Text("Use up to 64 letters, numbers, hyphens or underscores.")
                    .font(.system(size: 12)).foregroundStyle(SettingsLedgerStyle.ink)
                    .padding(.leading, 30)
            }
        }
        .id("Letterboxd")
        .onChange(of: rowTarget, initial: true) { _, target in
            if target == "Letterboxd" || target == "Letterboxd username"
                || (SnapshotHarness.isActive && initialPanel == .letterboxd) { begin() }
        }
        .onDisappear {
            if !IntegrationsAccess.isPreview, editing, valid { commit() }
        }
    }

    private var fact: String {
        editing || username.isEmpty ? "Public diary feed" : username
    }

    private var editor: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                if width >= 560 || width < 424 {
                    Text("letterboxd.com/").foregroundStyle(SettingsLedgerStyle.muted).fixedSize()
                }
                TextField("Username", text: $draft.text)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .accessibilityLabel("Letterboxd username")
                    .onAppear { if !focused && !IntegrationsAccess.isPreview { focused = true } }
                    .onSubmit { if valid { commit() } }
                    .onExitCommand { editing = false }
            }
            .padding(.horizontal, 10)
            .frame(width: width >= 560 || width < 424 ? min(220, max(150, width - 90)) : 156, height: 28)
            .background(Color.white.opacity(0.06), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(focused ? 0.3 : 0.1)))
            Button(draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !username.isEmpty
                   ? "Clear" : "Save", action: commit)
                .controlSize(.small).buttonStyle(.borderedProminent).tint(SettingsLedgerStyle.ink)
                .foregroundStyle(SettingsLedgerStyle.canvas)
                .disabled(!valid || destination == nil)
        }
    }

    private func begin() {
        guard !editing else { return }
        draft = LetterboxdUsernameDraft(settings: destination)
        editing = true
    }

    private func commit() {
        guard editing, valid, let destination, let profile,
              destination.activeProfileID == profile else { return }
        draft.commit(to: destination)
        editing = false
    }
}

@MainActor
struct LetterboxdUsernameDraft {
    private let profile: UUID?
    var text: String

    nonisolated static func accepts(_ input: String) -> Bool {
        let username = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return username.utf8.count <= 64 && username.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 95 || $0 == 45
        }
    }

    init(settings: Settings? = nil) {
        profile = settings?.activeProfileID
        text = settings?.letterboxdUsername ?? ""
    }

    mutating func commit(to settings: Settings) {
        guard let profile else { return }
        let username = text.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.setLetterboxdUsername(username, for: profile)
        let saved = settings.perProfile[profile.uuidString]?.letterboxdUsername ?? ""
        if text != saved { text = saved }
    }
}

extension Settings {
    @MainActor var letterboxdUsername: String {
        activeProfileID.flatMap { perProfile[$0.uuidString]?.letterboxdUsername } ?? ""
    }

    @MainActor fileprivate func setLetterboxdUsername(_ username: String, for profile: UUID) {
        let key = profile.uuidString
        guard profiles.contains(where: { $0.id == profile }),
              username != (perProfile[key]?.letterboxdUsername ?? ""),
              LetterboxdUsernameDraft.accepts(username) else { return }
        var data = perProfile[key] ?? ProfileData()
        data.letterboxdUsername = username.isEmpty ? nil : username
        perProfile[key] = data
        if activeProfileID == profile { ForYouHost.shared.letterboxdChanged() }
    }
}
