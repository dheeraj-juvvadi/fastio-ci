import SwiftUI

/// A read-only MDBList key can browse lists but cannot authorize scrobbles.
enum IntegrationsTrackerState: Equatable, Sendable {
    case needsKeys, disconnected, readOnly, connected(enabled: Bool)

    init(provider: TrackingProviderId, authenticated: Bool, hasAPIKey: Bool, hasClient: Bool, enabled: Bool) {
        if authenticated { self = .connected(enabled: enabled) }
        else if provider == .mdblist && hasAPIKey { self = .readOnly }
        else if hasClient || provider == .mdblist { self = .disconnected }
        else { self = .needsKeys }
    }

    static func configurationTarget(for provider: TrackingProviderId) -> String {
        switch provider {
        case .trakt: "Trakt client ID"
        case .simkl: "Simkl client ID"
        case .mdblist: "MDBList client ID"
        }
    }

    static func upNext(_ preferences: UpNextPreferences) -> String {
        switch preferences.mode {
        case .percentage:
            return min(100, max(97, preferences.percentage)).formatted(.number.precision(.fractionLength(0...1))) + "%"
        case .minutes:
            return min(3.5, max(0, preferences.minutes)).formatted(.number.precision(.fractionLength(0...1))) + " min left"
        }
    }
}

struct IntegrationsTrackingSection: View {
    let profile: UUID?
    let configure: (String) -> Void
    let openNextEpisode: (() -> Void)?
    let scrobbleControls: Bool
    @ObservedObject private var playback = PlaybackStore.shared
    @Environment(\.integrationsFixture) private var fixture

    var body: some View {
        if IntegrationsAccess.isPreview || profile == nil {
            VStack(alignment: .leading, spacing: 0) {
                IntegrationsHeading(title: "Scrobbling", count: TrackingProviderId.allCases.count) {
                    Button("Sync now") {}.buttonStyle(.plain).disabled(true)
                }
                ForEach(TrackingProviderId.allCases) { provider in
                    previewRow(provider)
                }
                thresholds
                conflicts.disabled(true)
            }
        } else if let profile {
            IntegrationsLiveTracking(profile: profile, configure: configure, scrobbleControls: scrobbleControls) {
                thresholds
                conflicts
            }
            .id(profile)
        }
    }

    private func previewRow(_ provider: TrackingProviderId) -> some View {
        let capture = SnapshotHarness.isActive ? fixture : nil
        let state = capture?.trackers[provider] ?? .disconnected
        let last = capture?.timeline?.latest[provider]
        let fact = last.map { Self.lastEvent($0) } ?? Self.purpose(provider)
        return IntegrationsRow(title: provider.displayName, initial: Self.initial(provider), fact: fact) {
            switch state {
            case .connected(let enabled):
                IntegrationsStatus(enabled ? "Scrobbling" : "Paused", enabled ? .on : .off)
                Toggle("Scrobble to \(provider.displayName)", isOn: .constant(enabled))
                    .labelsHidden().toggleStyle(.switch).tint(.white).controlSize(.small)
            case .readOnly:
                IntegrationsStatus("Read only", .on)
            case .needsKeys, .disconnected:
                IntegrationsStatus("Not connected", .off)
                Button(state == .needsKeys ? "Set up…" : "Connect…") {}.disabled(true)
            }
        }
    }

    static func lastEvent(_ event: IntegrationsEvent) -> String {
        let time = Calendar.current.isDateInToday(event.lastAt) ? IntegrationsInspector.time(event.lastAt) :
            event.lastAt.formatted(date: .abbreviated, time: .shortened)
        return "Last scrobble \(time) · \(event.title)"
    }

    private var thresholds: some View {
        let progress = Int((WatchHistory.completionThreshold * 100).rounded())
        let next = "Up next · " + IntegrationsTrackerState.upNext(playback.settings.upNext)
        return IntegrationsRow(title: "Marks watched at", fact: "Watch history · \(progress)%") {
            if let openNextEpisode {
                Button(next, action: openNextEpisode).buttonStyle(.plain)
                    .foregroundStyle(SettingsLedgerStyle.secondary)
                    .help("Playback › Next episode")
            } else {
                Text(next).monospacedDigit().foregroundStyle(SettingsLedgerStyle.secondary)
            }
        }
    }

    private var conflicts: some View {
        IntegrationsConflictPicker(profile: profile)
            .environment(\.settingsEditChapter, .route(.tracking))
            .overlay(alignment: .top) { Rectangle().fill(SettingsLedgerStyle.line).frame(height: 1) }
    }

    static func initial(_ provider: TrackingProviderId) -> String {
        provider == .mdblist ? "D" : String(provider.displayName.prefix(1))
    }

    static func purpose(_ provider: TrackingProviderId) -> String {
        switch provider {
        case .trakt: "Playback and watched history"
        case .simkl: "Playback and watched history"
        case .mdblist: "Ratings and lists"
        }
    }
}

private struct IntegrationsConflictPicker: View {
    let profile: UUID?
    @ObservedObject private var preferences = TrackingSyncPreferences.shared

    var body: some View {
        let store = preferences
        let owner = profile
        SettingsPreferencePicker("Conflicting changes", selection: Binding(
            get: { store.document.conflictPolicy },
            set: { next in
                guard !IntegrationsAccess.isPreview, let owner, Settings.shared.activeProfileID == owner,
                      TrackingCredentialStore.shared.activeProfileID == owner.uuidString,
                      next != store.document.conflictPolicy else { return }
                store.setPolicy(next)
            }
        )) {
            ForEach(TrackingConflictPolicy.allCases) { policy in
                Text(policy.rawValue).tag(policy)
            }
        }
    }
}

private struct IntegrationsLiveTracking<Preferences: View>: View {
    let profile: UUID
    let configure: (String) -> Void
    let scrobbleControls: Bool
    @ViewBuilder var preferences: () -> Preferences
    @ObservedObject private var store = TrackingCredentialStore.shared
    @ObservedObject private var service = TrackingSyncService.shared
    @ObservedObject private var auth = AuthStore.shared
    @Environment(\.integrationsTimeline) private var timeline
    @State private var authSheet: TrackingSheet?

    private var current: Bool {
        !IntegrationsAccess.isPreview && Settings.shared.activeProfileID == profile
            && store.activeProfileID == profile.uuidString
    }

    private var canSync: Bool {
        guard current, !service.isSyncing else { return false }
        if auth.state.isLoggedIn && !auth.state.isAnonymous { return true }
        return TrackingProviderId.allCases.contains { store.isConnected($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            IntegrationsHeading(title: "Scrobbling", count: TrackingProviderId.allCases.count) {
                Button(service.isSyncing ? "Syncing…" : "Sync now") {
                    guard canSync else { return }
                    service.syncNow(manual: true)
                }
                .disabled(!canSync)
                .buttonStyle(.plain)
            }
            ForEach(TrackingProviderId.allCases) { provider in
                tracker(provider)
            }
            preferences()
            IntegrationsRow(title: "Tracker settings", fact: "App keys and connected accounts") {
                Button("Manage…") { configure("Client credentials") }
                    .accessibilityLabel("Manage tracker accounts and app keys")
            }
            if current, let error = service.lastError {
                Text(error).foregroundStyle(SettingsLedgerStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                    .accessibilityLabel("Sync error. \(error)")
            } else if current, let date = service.lastSyncAt {
                Text("Last synced \(date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.system(size: 12)).foregroundStyle(SettingsLedgerStyle.muted)
                    .padding(.vertical, 8)
            }
        }
        .disabled(!current)
        .sheet(item: $authSheet) { sheet in
            if current {
                switch sheet {
                case .trakt: TraktAuthSheet()
                case .simkl: SimklAuthSheet()
                case .mdblist: MdbListAuthSheet()
                }
            }
        }
        .onChange(of: store.activeProfileID) { _, _ in if authSheet != nil { authSheet = nil } }
    }

    private func tracker(_ provider: TrackingProviderId) -> some View {
        let state = store.state(for: provider, profileID: profile.uuidString)
        let status = IntegrationsTrackerState(provider: provider, authenticated: state.isAuthenticated,
                                              hasAPIKey: state.hasAPIKey,
                                              hasClient: store.credentials.hasCredentials(for: provider),
                                              enabled: state.enabled)
        let name = provider.displayName
        return IntegrationsRow(title: name, initial: IntegrationsTrackingSection.initial(provider),
                               fact: fact(for: provider, status: status, label: state.accountLabel)) {
            switch status {
            case .needsKeys:
                IntegrationsStatus("Not connected", .off)
                Button("Set up…") { configure(IntegrationsTrackerState.configurationTarget(for: provider)) }
                    .accessibilityLabel("Set up \(name) app keys")
            case .disconnected:
                IntegrationsStatus("Not connected", .off)
                Button("Connect…") {
                    guard current else { return }
                    switch provider {
                    case .trakt: authSheet = .trakt
                    case .simkl: authSheet = .simkl
                    case .mdblist: authSheet = .mdblist
                    }
                }
                .accessibilityLabel("Connect \(name)")
            case .readOnly:
                IntegrationsStatus("Read only", .on)
                manage(provider)
            case .connected(let enabled):
                if scrobbleControls {
                    Button { configure(name) } label: {
                        IntegrationsStatus(enabled ? "Scrobbling" : "Paused", enabled ? .on : .off)
                    }
                    .buttonStyle(.plain).accessibilityLabel("Manage \(name), scrobbling \(enabled ? "on" : "off")")
                    Toggle("Scrobble to \(name)", isOn: switchBinding(provider))
                        .labelsHidden().toggleStyle(.switch).tint(.white).controlSize(.small)
                        .help("Send playback events to \(name). Watched history sync is separate.")
                } else {
                    IntegrationsStatus("Connected", .on)
                    manage(provider)
                }
            }
        }
    }

    private func manage(_ provider: TrackingProviderId) -> some View {
        Button("Manage") { configure(provider.displayName) }
            .buttonStyle(.plain)
            .accessibilityLabel("Manage \(provider.displayName)")
    }

    private func switchBinding(_ provider: TrackingProviderId) -> Binding<Bool> {
        let owner = profile.uuidString
        return Binding(get: { store.state(for: provider, profileID: owner).enabled }, set: { enabled in
            guard current, store.state(for: provider, profileID: owner).isAuthenticated else { return }
            store.update(provider, profileID: owner) { $0.enabled = enabled }
        })
    }

    private func fact(for provider: TrackingProviderId, status: IntegrationsTrackerState, label: String?) -> String {
        switch status {
        case .needsKeys: return "App keys required"
        case .readOnly: return "Lists and ratings via API key"
        case .disconnected: break
        case .connected:
            if let event = timeline?.latest[provider] {
                return IntegrationsTrackingSection.lastEvent(event)
            }
            if let label, !label.isEmpty { return label }
        }
        return IntegrationsTrackingSection.purpose(provider)
    }
}
