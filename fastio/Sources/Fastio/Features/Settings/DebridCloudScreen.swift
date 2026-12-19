import SwiftUI

struct DebridCloudScreen: View {
    var isSheet = true
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var debrid = DebridStore.shared

    var body: some View {
        let scope = CloudLibraryScope(profile: settings.activeProfileID, settings: debrid.settings)
        CloudBrowser(scope: scope, settings: debrid.settings, isSheet: isSheet, close: { dismiss() })
            .id(scope)
    }
}

struct CloudBrowser: View {
    let scope: CloudLibraryScope
    let settings: DebridSettings
    let isSheet: Bool
    let close: () -> Void
    let client: CloudLibraryClient

    @StateObject private var store: CloudLibraryBrowseStore
    init(scope: CloudLibraryScope, settings: DebridSettings, isSheet: Bool, store: CloudLibraryBrowseStore? = nil, client: CloudLibraryClient = .init(), close: @escaping () -> Void) {
        self.scope = scope
        self.settings = settings
        self.isSheet = isSheet
        self.close = close
        self.client = client
        _store = StateObject(wrappedValue: store ?? .init())
    }
    @State private var selectedProvider: LibraryCloudProvider?
    @State private var selectedKind: LibraryCloudKind?
    @State private var query = ""
    @State private var expanded: String?
    @State private var refresh = UUID()
    @State private var message: String?
    @State private var opening: String?
    @State private var playTask: Task<Void, Never>?

    private var kinds: [LibraryCloudKind] {
        (selectedProvider.map { [$0] } ?? settings.cloudProviders).flatMap(\.kinds)
    }

    private var visible: [LibraryCloudItem] {
        store.items.filter { $0.matches(provider: selectedProvider, type: selectedKind, search: query) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                if !isSheet { Droplet(icon: "chevron.left", size: 32, accessibilityTitle: "Back to Library", action: close) }
                Text("Cloud library").font(FFont.page).accessibilityAddTraits(.isHeader)
                Spacer()
                PillButton(title: "Refresh", icon: "arrow.clockwise", height: 32) { refresh = UUID() }
                    .disabled(store.loading || settings.cloudProviders.isEmpty || !scope.enabled)
                if isSheet { Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close cloud library", action: close) }
            }
            if !scope.enabled || settings.cloudProviders.isEmpty {
                SettingsGroup {
                    SettingsInfoRow(text: scope.enabled ? "Connect TorBox or Premiumize in Connected Services." : "Enable Cloud library in Connected Services.", symbol: "cloud")
                }
            } else {
                toolbar
                if let message { Text(message).font(FFont.caption).foregroundStyle(Theme.ink2) }
                if !store.failures.isEmpty {
                    ForEach(store.failures.filter { kinds.contains($0) && (selectedKind == nil || selectedKind == $0) }, id: \.self) { kind in
                        Label("Couldn’t load \(kind.provider.title) \(kind.title.lowercased()). Check the account, then refresh.", systemImage: "exclamationmark.circle")
                            .font(FFont.caption).foregroundStyle(Theme.ink2)
                    }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(visible) { item in group(item) }
                        if store.loading { FLoader(size: .regular).frame(maxWidth: .infinity).padding(20) }
                        if !store.loading && visible.isEmpty && store.failures.isEmpty {
                            Text(query.isEmpty ? "No files in this view." : "No files match your search.")
                                .font(FFont.body).foregroundStyle(Theme.ink2).padding(.vertical, 28)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(isSheet ? 24 : 36)
        .frame(minWidth: isSheet ? 560 : nil, minHeight: isSheet ? 420 : nil, maxHeight: .infinity)
        .foregroundStyle(Theme.ink).font(FFont.body).tint(Theme.ink)
        .background(Theme.canvas)
        .artContext(false)
        .onExitCommand(perform: close)
        .task(id: refresh) {
            guard !SnapshotHarness.isActive else { return }
            expanded = nil
            message = nil
            await store.load(scope: scope, settings: settings, client: client)
        }
        .onDisappear { playTask?.cancel() }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.ink2)
            TextField("Search cloud files", text: $query).textFieldStyle(.plain)
                .accessibilityLabel("Search cloud files")
            LibraryFilterChip(title: "Filter cloud provider", label: selectedProvider?.title ?? "All providers") {
                Button("All providers") { selectedProvider = nil; selectedKind = nil }
                ForEach(settings.cloudProviders, id: \.self) { provider in
                    Button(provider.title) { selectedProvider = provider; selectedKind = nil }
                }
            }
            LibraryFilterChip(title: "Filter cloud type", label: selectedKind?.title ?? "All types") {
                Button("All types") { selectedKind = nil }
                ForEach(kinds, id: \.self) { kind in Button(kind.title) { selectedKind = kind } }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Theme.ink.opacity(0.055), in: RoundedRectangle(cornerRadius: 12))
    }

    private func group(_ item: LibraryCloudItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                expanded = expanded == item.id ? nil : item.id
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: expanded == item.id ? "folder.fill" : "folder").foregroundStyle(Theme.ink2)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.name).font(FFont.body.weight(.semibold)).lineLimit(2)
                        Text([item.kind.provider.title, item.kind == .file ? "" : item.kind.title, item.files.count == 1 ? "1 file" : "\(item.files.count) files", item.status.capitalized].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(FFont.caption).foregroundStyle(Theme.ink2)
                    }
                    Spacer()
                    Image(systemName: expanded == item.id ? "chevron.up" : "chevron.down").font(FFont.caption)
                }
                .padding(.vertical, 10).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded == item.id ? "Expanded" : "Collapsed")
            if expanded == item.id {
                if item.downloadable.count > 1 {
                    PillButton(title: "Download \(item.downloadable.count) videos", icon: "arrow.down.to.line", height: 32) {
                        queue(item, files: item.downloadable)
                    }
                }
                if item.files.isEmpty { Text("No files available yet.").font(FFont.caption).foregroundStyle(Theme.ink2) }
                ForEach(item.files) { file in fileRow(file, item: item) }
            }
            Divider()
        }
        .padding(.vertical, 5)
    }

    private func fileRow(_ file: LibraryCloudFile, item: LibraryCloudItem) -> some View {
        HStack(spacing: 10) {
            Image(systemName: file.isVideo ? "film" : "doc").foregroundStyle(Theme.ink3)
            Text(file.name).lineLimit(2).font(FFont.body)
            Spacer(minLength: 4)
            if let size = file.size { Text(DownloadFormat.bytes(size)).font(FFont.caption).foregroundStyle(Theme.ink2) }
            if item.ready && file.isVideo {
                if file.providerID != nil && !file.isSample {
                    Droplet(icon: "arrow.down.to.line", size: 30, accessibilityTitle: "Download " + file.name) { queue(item, files: [file]) }
                }
                if file.providerID != nil || (item.kind == .file && file.directURL != nil) {
                    PillButton(title: opening == item.id + file.id ? "Opening…" : "Play", icon: "play.fill", height: 30,
                               accessibilityTitle: "Play " + file.name) { play(item, file: file) }
                        .disabled(opening != nil)
                }
            }
        }
        .padding(.leading, 22).padding(.vertical, 5)
    }

    @MainActor private var isCurrent: Bool {
        CloudLibraryScope(profile: Settings.shared.activeProfileID, settings: Settings.shared.debrid) == scope && store.scope == scope
    }

    private func queue(_ item: LibraryCloudItem, files: [LibraryCloudFile]) {
        guard isCurrent, let account = scope.account(for: item.kind.provider) else { return }
        let count = DownloadManager.shared.enqueueLibraryFiles(item, selected: Set(files.map(\.id)), account: account)
        message = count == 0 ? "Already in Downloads." : count == 1 ? "Added one video to Downloads." : "Added \(count) videos to Downloads."
    }

    private func play(_ item: LibraryCloudItem, file: LibraryCloudFile) {
        guard isCurrent, opening == nil, let account = scope.account(for: item.kind.provider) else { return }
        opening = item.id + file.id
        message = nil
        playTask = Task { @MainActor in
            defer { opening = nil }
            do {
                let url = try await client.playbackURL(item: item, fileID: file.id,
                                                                     key: settings.apiKey(for: item.kind.provider.rawValue))
                guard !Task.isCancelled, isCurrent else { return }
                let captions = item.kind == .torrent ? file.providerID.flatMap(Int.init).map {
                    CloudCaptionSource(torrentID: item.providerID, videoID: $0, account: account, knownFiles: item.captions)
                } : nil
                PlayerBridge.shared.play(stream: Stream(url: url.absoluteString), title: file.name, cloudCaptions: captions)
            } catch {
                guard !Task.isCancelled, isCurrent else { return }
                message = "Couldn’t open this file. Check the provider and try again."
            }
        }
    }
}
