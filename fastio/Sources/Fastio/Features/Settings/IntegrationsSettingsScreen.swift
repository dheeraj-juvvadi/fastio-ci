import SwiftUI

// MARK: - Integrations (source settings/IntegrationsSettingsPage.kt)
//
// Source rows: TMDB Enrichment and Connected Services (debrid). MDBList is a
// tracking-library integration, so it lives in Tracking rather than here.
// Keys are app-wide and stored in enrichment.json; they are only sent to the
// provider's own host and never logged.

struct IntegrationsSettingsScreen: View {
    let onBack: () -> Void
    let onOpenDebrid: () -> Void
    @Environment(\.settingsLedger) private var ledger
    @ObservedObject private var debridStore = DebridStore.shared
    @ObservedObject private var enrichment = EnrichmentStore.shared
    @State private var showingTMDB = false
    @State private var showingStremio = false
    @Environment(\.settingsRowTarget) private var rowTarget

    var body: some View {
        SettingsPageChrome(title: "Integrations", onBack: onBack) {
            SettingsSection(title: "Integrations") {
                SettingsGroup {
                    SettingsNavigationRow(title: "Import from Stremio",
                        subtitle: "Saved titles, watched episodes and resume positions", systemImage: "square.and.arrow.down") {
                        showingStremio = true
                    }
                    SettingsNavigationRow(
                        title: "Connected Services",
                        subtitle: connectedSubtitle,
                        systemImage: "cloud.fill"
                    ) {
                        onOpenDebrid()
                    }
                    SettingsNavigationRow(
                        title: "TMDB Enrichment",
                        subtitle: tmdbSubtitle,
                        systemImage: "film.fill"
                    ) {
                        showingTMDB = true
                    }
                }
                SettingsControlGroup {
                    LetterboxdUsernameField()
                    PillButton(title: "Moctale: connect (coming soon)", height: 32) {}
                        .disabled(true)
                }
            }
            if ledger != nil { DiscordPresenceSettings() }
        }
        .sheet(isPresented: $showingStremio) { StremioImportSheet() }
        .sheet(isPresented: $showingTMDB) {
            TMDBKeySheet()
        }
        .task(id: rowTarget) {
            if let rowTarget, ["API key or read token", "Language (for example en-US)", "Enable TMDB enrichment"].contains(rowTarget) {
                showingTMDB = true
            }
        }
    }

    private var connectedSubtitle: String {
        let debrid = debridStore.settings
        guard debrid.enabled, debrid.hasCredentials else { return "No provider connected" }
        let provider = DebridSettings.providers.first { $0.id == debrid.providerID }?.displayName ?? debrid.providerID
        return "\(provider) connected"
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
    @State private var draft = LetterboxdUsernameDraft()

    var body: some View {
        SettingsPreferenceField("Letterboxd username", text: $draft.text, onCommit: commit)
            .onAppear { draft = LetterboxdUsernameDraft(settings: .shared) }
            .onDisappear(perform: commit)
    }

    private func commit() {
        draft.commit(to: .shared)
    }
}

@MainActor
struct LetterboxdUsernameDraft {
    private let profile: UUID?
    var text: String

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
              username.utf8.count <= 64,
              username.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || $0 == 95 || $0 == 45 }) else { return }
        var data = perProfile[key] ?? ProfileData()
        data.letterboxdUsername = username.isEmpty ? nil : username
        perProfile[key] = data
        if activeProfileID == profile { ForYouHost.shared.letterboxdChanged() }
    }
}
