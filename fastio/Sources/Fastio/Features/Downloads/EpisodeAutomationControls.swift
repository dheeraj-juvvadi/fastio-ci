import AppKit
import Combine
import SwiftUI

/// Mount the history-backed content only when the disclosure is open.
struct EpisodeAutomationControls: View {
    let profile: UUID
    let activeID: UUID?
    let downloadCount: Int
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if expanded {
                EpisodeAutomationForm(profile: profile, activeID: activeID, downloadCount: downloadCount)
                    .padding(.top, 8)
            }
        } label: {
            Text("Episode plans").font(FFont.body.weight(.semibold)).foregroundStyle(Theme.ink)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("downloads.episodePlans")
    }
}

private struct EpisodeAutomationForm: View {
    let profile: UUID
    let activeID: UUID?
    let downloadCount: Int
    @Environment(\.screenIsActive) private var active
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var debrid = DebridStore.shared
    @State private var preferences = EpisodeAutomationPreferences()
    @State private var shows: [EpisodeAutomationShow] = []
    @State private var followed: [EpisodeAutomationShow] = []
    @State private var copies: [EpisodeAutomationCopy] = []
    @State private var ready = false
    @State private var saving = false
    @State private var message: String?
    @State private var choosing = false
    @State private var selected: SourcePage?
    @State private var downloaded: [EpisodeAutomationShow] = []
    @State private var cloud = false
    @State private var revision = UUID()

    private struct SourcePage: Identifiable {
        let show: EpisodeAutomationShow
        let video: Video?
        var id: String { show.id }
    }

    private struct Refresh: Equatable {
        let active: Bool
        let profile: UUID?
        let transfer: UUID?
        let count: Int
        let revision: UUID
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if ready && settings.activeProfileID == profile {
                controls
                if !followed.isEmpty { follows }
                if !copies.isEmpty { queue }
            } else if message == nil {
                ProgressView().controlSize(.small).accessibilityLabel("Loading episode plans")
            }
            if let message {
                Text(message).font(FFont.caption).foregroundStyle(Theme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: Refresh(active: active, profile: settings.activeProfileID, transfer: activeID,
                          count: downloadCount, revision: revision)) {
            if active { await load() }
        }
        .onReceive(NotificationCenter.default.publisher(for: EpisodeAutomation.changed)) { note in
            if active, note.object as? UUID == profile { revision = UUID() }
        }
        .onReceive(WatchHistory.shared.$entries.dropFirst()) { _ in
            // A pending profile load publishes its history once it settles.
            if active, !ready { revision = UUID() }
        }
        .onChange(of: debrid.settings) { _, _ in
            if !copies.isEmpty { copies = [] }
            if active { revision = UUID() }
        }
        .onChange(of: settings.streamSelection) { _, _ in
            if !copies.isEmpty { copies = [] }
            if active { revision = UUID() }
        }
        .onChange(of: settings.activeProfileID) { _, _ in
            selected = nil
            cloud = false
            choosing = false
            ready = false
        }
        .sheet(item: $selected, onDismiss: { revision = UUID() }) { page in
            let show = page.show
            DetailSheetPage {
                NavigationStack {
                    DetailScreen(item: MediaItem(id: show.id, type: show.type, name: show.name),
                                 sources: page.video.map { DetailSourceRequest(video: $0, startOver: false) })
                }
            }
            .environment(\.settingsInlinePage, false)
            .environment(\.settingsEmbeddedPage, false)
            .environment(\.settingsRowTarget, nil)
        }
        .sheet(isPresented: $cloud, onDismiss: { revision = UUID() }) {
            DebridCloudScreen()
        }
    }

    @ViewBuilder private var controls: some View {
        SettingsGroup {
            SettingsStaticRow(title: "Followed shows", subtitle: "On this Mac · \(preferences.follows.count) followed") {
                Button("Follow…") { choosing = true }
                    .disabled(shows.isEmpty || saving)
                    .popover(isPresented: $choosing) {
                        EpisodeAutomationPicker(shows: shows) { show, season in
                            choosing = false
                            setFollow(show, season: season)
                        }
                    }
            }
            SettingsSwitchRow(title: "Queue better copies", subtitle: "Review higher resolutions after other downloads.",
                              isOn: Binding(get: { preferences.betterCopies }, set: { value in
                                  var next = preferences
                                  next.betterCopies = value
                                  save(next)
                              }), enabled: !saving && (preferences.betterCopies || torbox))
            if torbox && preferences.betterCopies && !downloaded.isEmpty {
                SettingsStaticRow(title: "Check a download", subtitle: "Open the episode’s sources.") {
                    Menu("Sources") {
                        ForEach(downloaded) { show in
                            Menu(show.name) {
                                ForEach(show.downloaded) { video in
                                    Button(video.label) { selected = SourcePage(show: show, video: video) }
                                }
                            }
                        }
                    }
                    .fixedSize().accessibilityLabel("Check sources for a downloaded episode")
                }
            }
        }
        VStack(alignment: .leading, spacing: 4) {
            Text("TorBox RSS setup is unavailable here. It requires Pro and a feed URL.")
            if shows.isEmpty { Text("Save a series or watch an episode to follow it here.") }
            if !torbox { Text("Connect TorBox to check for better copies.") }
            else if preferences.betterCopies && copies.isEmpty {
                Text("No higher resolution confirmed in recently checked sources.")
            }
            if preferences.follows.count > followed.count {
                Button("Unfollow unavailable shows") {
                    var next = preferences
                    next.removeUnavailable(keeping: followed)
                    save(next)
                }.disabled(saving)
            }
        }
        .font(FFont.caption).foregroundStyle(Theme.ink2).fixedSize(horizontal: false, vertical: true)
    }

    private var torbox: Bool { debrid.settings.enabled && debrid.settings.hasCredentials }

    private var follows: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            ForEach(followed) { show in
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        showLabel(show).frame(minWidth: 148, maxWidth: .infinity, alignment: .leading)
                        showActions(show)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        showLabel(show)
                        showActions(show)
                    }
                }
            }
        }
    }

    private func showLabel(_ show: EpisodeAutomationShow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(show.name).font(FFont.body.weight(.medium)).lineLimit(2).help(show.name)
            Text(show.next.map { "Next · \($0.label)" } ?? "No new release in saved episodes")
                .font(FFont.caption).monospacedDigit().foregroundStyle(Theme.ink2)
        }
    }

    private func showActions(_ show: EpisodeAutomationShow) -> some View {
        HStack(spacing: 8) {
            Button(show.next == nil ? "Details" : "Sources") { selected = SourcePage(show: show, video: show.next) }
                .accessibilityLabel(show.next == nil ? "Details for \(show.name)" : "Sources for \(show.name) \(show.next?.label ?? "")")
            Menu {
                EpisodeAutomationSeasons(show: show) { setFollow(show, season: $0) }
                if let filter = show.filter {
                    Divider()
                    Button("Copy RSS filter") {
                        guard settings.activeProfileID == profile else { return }
                        let board = NSPasteboard.general
                        board.clearContents()
                        message = board.setString(filter.include, forType: .string)
                            ? "Copied the title filter. No feed was created." : "Couldn’t copy the filter."
                    }
                }
                Divider()
                Button("Unfollow") { setFollow(show, season: nil) }
            } label: {
                Text(show.scope == 0 ? "All seasons" : "Season \(show.scope ?? 0)")
            }
            .fixedSize().disabled(saving)
            .accessibilityLabel("Follow options for \(show.name)")
            .accessibilityValue(show.scope == 0 ? "All seasons" : "Season \(show.scope ?? 0)")
        }
    }

    private var queue: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Text("Queued for review · \(copies.count)").font(FFont.body.weight(.semibold))
                Spacer(minLength: 0)
                if debrid.settings.cloudLibraryEnabled {
                    Button("Open Cloud") { cloud = true }
                }
            }
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(copies) { copy in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(copy.title).font(FFont.body).lineLimit(2)
                        Text(copy.detail).font(FFont.caption).monospacedDigit().foregroundStyle(Theme.ink2)
                    }
                }
            }
            Text(debrid.settings.cloudLibraryEnabled
                 ? "Save a separate copy in Cloud. Your original stays on this Mac."
                 : "Enable Cloud library to review files already in your account.")
                .font(FFont.caption).foregroundStyle(Theme.ink2).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func setFollow(_ show: EpisodeAutomationShow, season: Int?) {
        var next = preferences
        next.follow(show.id, season: season)
        save(next)
    }

    private func save(_ next: EpisodeAutomationPreferences) {
        guard !saving, ready, next != preferences, active,
              EpisodeAutomationScope.current(settings)?.profile == profile else { return }
        let previous = preferences
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                try await EpisodeAutomationStore.shared.save(next, replacing: previous, profile: profile)
                guard settings.activeProfileID == profile else { return }
                message = nil
                NotificationCenter.default.post(name: EpisodeAutomation.changed, object: profile)
            } catch {
                message = "Couldn’t save this profile’s episode plans. Reopen the section to retry."
            }
        }
    }

    @MainActor private func load() async {
        let manager = DownloadManager.shared
        guard let owner = EpisodeAutomationScope.current(settings), owner.profile == profile,
              manager.profileID == profile else {
            ready = false
            message = "Episode plans are unavailable until the profile finishes loading."
            return
        }
        let store = EpisodeAutomationStore.shared
        do {
            let prefs = try await store.preferences(profile)
            guard !Task.isCancelled, EpisodeAutomationScope.current(settings) == owner, manager.profileID == profile else { return }
            let media = CloudProfileMedia(saved: LibraryStore.shared.items, series: settings.home.seriesMetadata,
                                          watched: WatchedStore.shared.items, history: WatchHistory.shared.entries)
            let downloads = manager.items
            let list = await store.shows(media: media, downloads: downloads, preferences: prefs, now: Date())
            let queued = await store.copies(scope: owner, downloads: downloads, now: Date())
            guard !Task.isCancelled, active, EpisodeAutomationScope.current(settings) == owner, manager.profileID == profile else { return }
            if preferences != prefs { preferences = prefs }
            if shows != list {
                shows = list
                followed = Array(list.prefix { $0.scope != nil })
                downloaded = list.filter { !$0.downloaded.isEmpty }
            }
            if copies != queued { copies = queued }
            if !ready { ready = true; message = nil }
        } catch {
            guard !Task.isCancelled, settings.activeProfileID == profile else { return }
            ready = false
            message = "Couldn’t read this profile’s episode plans. The original settings were preserved."
        }
    }
}

private struct EpisodeAutomationSeasons: View {
    let show: EpisodeAutomationShow
    let choose: (Int) -> Void
    var body: some View {
        option(0, label: "All seasons")
        ForEach(show.seasons, id: \.self) { season in
            option(season, label: "Season \(season)")
        }
    }

    @ViewBuilder private func option(_ value: Int, label: String) -> some View {
        if show.scope == value {
            Button(label, systemImage: "checkmark") { choose(value) }.accessibilityAddTraits(.isSelected)
        } else {
            Button(label) { choose(value) }
        }
    }
}

private struct EpisodeAutomationPicker: View {
    let shows: [EpisodeAutomationShow]
    let choose: (EpisodeAutomationShow, Int) -> Void
    @State private var query = ""
    @State private var matches: [EpisodeAutomationShow] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Search saved or watched shows", text: $query)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if matches.isEmpty { Text("No matching shows").foregroundStyle(.secondary) }
                    ForEach(matches) { show in
                        Menu {
                            EpisodeAutomationSeasons(show: show) { choose(show, $0) }
                        } label: {
                            Text(show.name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .accessibilityLabel("Choose seasons for \(show.name)")
                    }
                }
            }
        }
        .frame(width: 272, height: 248).padding(16)
        .task(id: query) {
            let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let rows = await Self.search(shows, for: value)
            if !Task.isCancelled, rows != matches { matches = rows }
        }
    }

    private nonisolated static func search(_ shows: [EpisodeAutomationShow], for query: String) async -> [EpisodeAutomationShow] {
        query.isEmpty ? shows : shows.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }
}
