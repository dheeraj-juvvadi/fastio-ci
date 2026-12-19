import SwiftUI
import AppKit

struct PluginsSettingsScreen: View {
    var onBack: () -> Void
    @ObservedObject private var store = PluginStore.shared
    @State private var address = ""
    @State private var consent = false
    @State private var copied: UUID?
    @State private var installTask: Task<Void, Never>?

    var body: some View {
        let expected = store.scope
        SettingsPageChrome(title: "Plugins", onBack: onBack) {
            if store.usesPrimary {
                SettingsSection(title: "Profile") {
                    SettingsGroup {
                        Text("Using the primary profile's plugins. Installing or changing repositories here affects the primary profile.")
                            .font(FFont.caption)
                            .foregroundStyle(Theme.ink2)
                            .padding(16)
                    }
                }
            }
            SettingsSection(title: "Install repository") {
                SettingsControlGroup {
                        SettingsPreferenceField("Repository manifest address", text: $address)
                        Text("Plugins run code supplied by the repository and can make network requests. Repository signatures are not verified. Install only sources you trust.")
                            .font(FFont.caption).foregroundStyle(Theme.ink2)
                        SettingsPreferenceToggle("I trust this repository", isOn: $consent)
                        HStack {
                            PillButton(title: store.error == nil ? "Install" : "Retry install", height: 32) {
                                installTask = Task { if await store.install(address, in: expected) { address = ""; consent = false } }
                            }.disabled(store.busy || !consent || address.isEmpty)
                            if store.busy { FLoader() }
                        }
                        if let error = store.error { Text(error).foregroundStyle(Theme.lamp).font(FFont.caption) }
                }
            }
            ForEach(store.repositories) { repository in
                repositoryCard(repository, scope: expected)
            }
        }
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copied = nil }
        }
        .onChange(of: store.scope) { _, _ in
            installTask?.cancel()
            installTask = nil
            copied = nil
            address = ""
            consent = false
        }
        .onDisappear { installTask?.cancel() }
    }

    static func copyManifestURL(_ address: String, to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(address, forType: .string)
    }

    private func repositoryCard(_ repository: PluginRepositoryEntry, scope: PluginStore.Scope) -> some View {
        let eligible = repository.toggleableIDs
        let enabledCount = eligible.subtracting(repository.disabledScraperIDs).count
        return SettingsSection(title: repository.manifest.name) {
            SettingsControlGroup {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Version \(repository.manifest.version)").font(FFont.body)
                        if repository.updatedAt != .distantPast {
                            Text("Updated \(repository.updatedAt.formatted())").font(FFont.caption).foregroundStyle(Theme.ink2)
                        }
                    }
                    Spacer()
                    Button {
                        guard store.isCurrent(scope) else { return }
                        if Self.copyManifestURL(repository.address, to: .general) { copied = repository.id }
                    } label: {
                        Label(copied == repository.id ? "Copied" : "Copy link", systemImage: copied == repository.id ? "checkmark" : "doc.on.doc")
                    }.accessibilityLabel("Copy repository link for \(repository.manifest.name)")
                    Button { store.move(repository.id, by: -1, in: scope) } label: { Image(systemName: "chevron.up") }
                        .help("Move up").accessibilityLabel("Move \(repository.manifest.name) up")
                        .disabled(store.busy || store.repositories.first?.id == repository.id)
                    Button { store.move(repository.id, by: 1, in: scope) } label: { Image(systemName: "chevron.down") }
                        .help("Move down").accessibilityLabel("Move \(repository.manifest.name) down")
                        .disabled(store.busy || store.repositories.last?.id == repository.id)
                }
                if let description = repository.manifest.description { Text(description).font(FFont.caption) }
                SettingsPreferenceToggle("Enabled", isOn: Binding(get: { repository.enabled }, set: {
                    store.setEnabled($0, repositoryID: repository.id, in: scope)
                }))
                if repository.enabled && !eligible.isEmpty {
                    HStack {
                        Text("\(enabledCount) of \(eligible.count) providers enabled").font(FFont.caption).foregroundStyle(Theme.ink2)
                        Spacer()
                        Button(enabledCount == eligible.count ? "Disable all providers" : "Enable all providers") {
                            store.setAllProviders(enabledCount != eligible.count, repositoryID: repository.id, in: scope)
                        }.disabled(store.busy)
                    }
                }
                ForEach(repository.manifest.scrapers) { scraper in
                    SettingsPreferenceToggle(scraper.name, isOn: Binding(get: {
                        eligible.contains(scraper.id) && !repository.disabledScraperIDs.contains(scraper.id)
                    }, set: { store.setEnabled($0, repositoryID: repository.id, scraperID: scraper.id, in: scope) }))
                        .disabled(!eligible.contains(scraper.id) || !repository.enabled)
                    if !scraper.availableOnMac {
                        Text("This scraper does not support macOS.").font(FFont.caption).foregroundStyle(Theme.ink2)
                    }
                    if eligible.contains(scraper.id) {
                        PluginProviderTestRow(repository: repository, scraper: scraper, scope: scope)
                            .id("\(repository.id)/\(scraper.id)/\(repository.updatedAt.timeIntervalSince1970)")
                    }
                }
                HStack {
                    PillButton(title: "Update", height: 32) {
                        installTask = Task { _ = await store.install(repository.address, replacing: repository.id, in: scope) }
                    }
                    Spacer()
                    SettingsDangerButton(title: "Remove", confirmationTitle: "Click again to remove") {
                        store.remove(repository.id, in: scope)
                    }
                }.disabled(store.busy)
            }
        }
    }

}

/// Runs only the chosen provider; does not play media or change its enabled state.
private struct PluginProviderTestRow: View {
    let repository: PluginRepositoryEntry
    let scraper: PluginManifestScraper
    let scope: PluginStore.Scope
    @State private var running = false
    @State private var result: String?
    @State private var task: Task<Void, Never>?
    @State private var configuring = false

    var body: some View {
        HStack(spacing: 10) {
            Button(running ? "Testing…" : "Test provider", action: test)
                .disabled(running)
                .accessibilityLabel("Test \(scraper.name)")
            if scraper.hasSettings == true {
                Button("Configure") { configuring = true }
                    .accessibilityLabel("Configure \(scraper.name)")
            }
            if let result { Text(result).font(FFont.caption).foregroundStyle(Theme.ink2) }
        }
        .sheet(isPresented: $configuring) {
            PluginSettingsEditor(repository: repository, scraper: scraper, scope: scope)
        }
        .onDisappear { task?.cancel() }
    }

    private func test() {
        running = true
        result = nil
        task = Task { @MainActor in
            defer { running = false }
            do {
                let source = try PluginStore.shared.testSource(repository: repository, scraper: scraper, in: scope)
                let movie = (scraper.supportedTypes ?? ["movie", "tv"]).contains("movie")
                let episode = movie ? nil : Video(id: "tmdb:1396:1:1", season: 1, episode: 1)
                let items = try await PluginExecution(source: source, tmdbID: movie ? "603" : "1396",
                                                      type: movie ? "movie" : "series", video: episode).run()
                guard !Task.isCancelled, PluginStore.shared.isCurrent(scope) else { return }
                let count = items.filter { $0.playableURL != nil }.count
                let title = movie ? "The Matrix" : "Breaking Bad · S1 E1"
                result = count == 0 ? "No playable links for \(title)." : "\(title) · \(count) playable link\(count == 1 ? "" : "s")"
            } catch {
                guard !Task.isCancelled, PluginStore.shared.isCurrent(scope) else { return }
                result = (error as? SourceServiceError)?.errorDescription ?? "Could not run this provider. Update the repository and retry."
            }
        }
    }
}

private struct PluginSettingsEditor: View {
    let repository: PluginRepositoryEntry
    let scraper: PluginManifestScraper
    let scope: PluginStore.Scope
    @Environment(\.dismiss) private var dismiss
    @State private var fields: [PluginSettingsField]?
    @State private var draft: [String: PluginSettingValue] = [:]
    @State private var failure: String?
    @State private var loadAttempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(scraper.name).font(FFont.section.weight(.bold))
            if let fields {
                if fields.isEmpty { Text("This provider has no configurable fields.").font(FFont.body) }
                else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(Array(fields.enumerated()), id: \.offset) { _, field in
                                control(field)
                                if let description = field.description {
                                    Text(description).font(FFont.caption).foregroundStyle(Theme.ink2)
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else if failure == nil { ProgressView("Loading settings…") }
            if let failure {
                Text(failure).font(FFont.caption).foregroundStyle(Theme.lamp)
                if fields == nil { Button("Retry") { loadAttempt += 1 } }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    do {
                        try PluginStore.shared.saveSettings(draft, scraperID: scraper.id,
                                                            repositoryID: repository.id, in: scope)
                        dismiss()
                    } catch { failure = "Could not save settings for this profile." }
                }
                .keyboardShortcut(.defaultAction).disabled(fields?.isEmpty != false)
            }
        }.padding(24).frame(width: 440, height: 380)
        .task(id: loadAttempt) {
            failure = nil
            do {
                let source = try PluginStore.shared.testSource(repository: repository, scraper: scraper, in: scope)
                let execution = PluginExecution(source: source, tmdbID: "", type: "movie", video: nil)
                let layout = try await execution.settingsLayout()
                try Task.checkCancellation()
                var values = repository.scraperSettings?[scraper.id] ?? [:]
                for field in layout {
                    if let key = field.key, values[key] == nil { values[key] = field.defaultValue }
                }
                draft = values
                fields = layout
            } catch {
                if !Task.isCancelled { failure = "Could not load this provider’s settings." }
            }
        }
    }

    @ViewBuilder private func control(_ field: PluginSettingsField) -> some View {
        if field.type == "header" { Text(field.label).font(FFont.body.weight(.semibold)) }
        else if field.type == "info" { Text(field.label).font(FFont.body) }
        else if let key = field.key, !key.isEmpty {
            switch field.type {
            case "toggle":
                Toggle(field.label, isOn: Binding(get: { draft[key] == .toggle(true) },
                                                 set: { draft[key] = .toggle($0) }))
            case "text":
                VStack(alignment: .leading, spacing: 4) {
                    Text(field.label).font(FFont.caption)
                    if field.isPassword == true {
                        SecureField(field.placeholder ?? "", text: text(key)).accessibilityLabel(field.label)
                    } else { TextField(field.placeholder ?? "", text: text(key)).accessibilityLabel(field.label) }
                }
            case "select":
                Picker(field.label, selection: text(key)) {
                    if !(field.options ?? []).contains(where: { $0.value == text(key).wrappedValue }) {
                        Text("Select an option").tag(text(key).wrappedValue)
                    }
                    ForEach(field.options ?? [], id: \.value) { option in Text(option.label).tag(option.value) }
                }
            default: EmptyView()
            }
        }
    }

    private func text(_ key: String) -> Binding<String> {
        Binding(get: { if case .text(let value) = draft[key] { return value }; return "" },
                set: { draft[key] = .text($0) })
    }
}
