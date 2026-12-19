import SwiftUI

struct RegionChoiceView: View {
    let report: ConnectionLedgerReport
    let offline: Bool
    let profileID: UUID
    @Environment(\.screenIsActive) private var active
    @Environment(\.artworkIsVisible) private var tabVisible
    @Environment(\.connectionLedgerFixture) private var fixture

    var body: some View {
        if fixture != nil || !TorBoxRegionClient.allowsLiveAccess {
            // The isolated ledger only draws the resting control. Do not
            // construct stores, ask for credentials, or open external links.
            let status = offline ? "Offline · saved readings only" :
                (report.liveID != nil || report.isPlaying ? "Stop playback to check regions." : "Account-wide setting")
            RegionChoiceSummary(status: status, action: "Check regions", enabled: false, perform: {})
        } else if tabVisible ?? active {
            RegionChoiceLive(report: report, offline: offline, profileID: profileID)
                .id(profileID)
        }
    }
}

private struct RegionChoiceSummary: View {
    let status: String
    let action: String
    let enabled: Bool
    let perform: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("TorBox region").fontWeight(.medium)
                Text(verbatim: status).foregroundStyle(SettingsLedgerStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button(action, action: perform)
                .buttonStyle(.bordered).controlSize(.small)
                .fixedSize().disabled(!enabled)
                .help("Read the regions TorBox offers and the current account setting. No speed test runs.")
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .padding(.vertical, 6)
        .connectionRule()
    }
}

private struct RegionChoiceLive: View {
    let report: ConnectionLedgerReport
    let offline: Bool
    let profileID: UUID

    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var auth = AuthStore.shared
    @ObservedObject private var restore = ProfileRestore.shared
    @ObservedObject private var debrid = DebridStore.shared
    @ObservedObject private var player = PlayerBridge.shared
    @State private var model = RegionChoiceModel()
    @State private var work: Task<Void, Never>?
    @State private var expanded = false
    @State private var confirming = false

    private var scope: TorBoxRegionScope? {
        guard TorBoxRegionClient.allowsLiveAccess, !auth.isBusy, !restore.isRestoring,
              let profile = settings.activeProfile, profile.id == profileID,
              AppGateView.mayEnter(profile: profile, confirmedID: settings.sessionProfileID,
                                   profileCount: settings.profiles.count,
                                   rememberLast: settings.appearance.rememberLastProfile)
        else { return nil }
        return TorBoxRegionScope(profile: profileID, owner: auth.state.userId, settings: debrid.settings)
    }

    private var access: RegionChoiceAccess {
        let playing = player.isRunning || player.state.isActive || report.isPlaying || report.liveID != nil
        return RegionChoiceAccess(offline: offline, playing: playing, scope: scope)
    }

    var body: some View {
        let state = access
        VStack(alignment: .leading, spacing: 0) {
            if case .ready(let scope) = state {
                let listing = model.listing.flatMap { $0.scope == scope ? $0 : nil }
                RegionChoiceSummary(status: status(listing), action: listing == nil ? "Check regions" : "Refresh",
                                    enabled: !model.phase.busy && !confirming) {
                    start(scope, change: nil)
                }
                if let listing { choices(listing) }
                if listing != nil || failed {
                    HStack(spacing: 12) {
                        Link("TorBox settings", destination: URL(string: "https://torbox.app/settings")!)
                            .help("Open TorBox account settings in your browser")
                        Spacer(minLength: 0)
                        Button("Close", action: reset).buttonStyle(.borderless)
                    }.frame(minHeight: 36)
                }
            } else {
                RegionChoiceSummary(status: unavailable(state), action: "Check regions", enabled: false, perform: {})
            }
        }
        .onChange(of: state) { _, _ in reset() }
        .onDisappear(perform: reset)
        .confirmationDialog("Change the TorBox region?", isPresented: $confirming,
                            titleVisibility: .visible, presenting: model.pending) { proposal in
            Button("Change for entire account", role: .destructive) {
                start(proposal.listing.scope, change: proposal)
            }
            Button("Cancel", role: .cancel) { model.cancel() }
        } message: { proposal in
            let chosen = proposal.target
            Text("TorBox reports “\(proposal.listing.currentLabel)”. Using \(chosen.name) (\(chosen.id)) takes effect immediately for every profile, app and device that shares this TorBox account.")
        }
    }

    private var failed: Bool {
        if case .failed = model.phase { return true }
        return false
    }

    private func unavailable(_ state: RegionChoiceAccess) -> String {
        switch state {
        case .offline: "Offline · saved readings only"
        case .playing: "Stop playback to check regions."
        case .unavailable, .ready: "Enable TorBox for this profile in Integrations."
        }
    }

    private func status(_ listing: TorBoxRegionListing?) -> String {
        switch model.phase {
        case .checking: return "Checking regions and the account setting…"
        case .saving: return "Checking and updating the account setting…"
        case .failed(let error): return error.regionMessage
        case .loaded, .saved:
            if let listing {
                let label = model.phase == .saved ? "Confirmed" : "Account setting"
                return "\(label) · \(listing.currentLabel)"
            }
            fallthrough
        case .idle: return "Account-wide setting"
        }
    }

    @ViewBuilder
    private func choices(_ listing: TorBoxRegionListing) -> some View {
        let rows = RegionChoiceRow.sorted(listing.regions, servers: report.servers)
        let hasReadings = rows.contains { $0.reading != nil }
        if rows.isEmpty {
            Text("TorBox didn’t list any regions for selection.")
                .foregroundStyle(SettingsLedgerStyle.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 8)
        } else {
            Text(hasReadings ? "Median playback speed · \(report.range.rawValue)" :
                    "No exact server matches in the last \(report.range.rawValue).")
                .foregroundStyle(SettingsLedgerStyle.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 8)
            ForEach(rows.prefix(expanded ? rows.count : 4)) { row in
                choiceRow(row, listing: listing)
            }
            if rows.count > 4 {
                Button(expanded ? "Show fewer" : "All \(rows.count) regions") { expanded.toggle() }
                    .buttonStyle(.borderless).frame(minHeight: 36)
            }
        }
    }

    private func choiceRow(_ row: RegionChoiceRow, listing: TorBoxRegionListing) -> some View {
        let selected = listing.account.hasSelection(row.id)
        let reading = row.reading?.mbps.map(ConnectionLedgerFormat.speed) ?? "No reading"
        let fact = row.reading.map { ConnectionLedgerFormat.plays($0.count) }
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.choice.name).fixedSize(horizontal: false, vertical: true)
                Text(verbatim: row.id).font(ConnectionLedgerStyle.mono).foregroundStyle(SettingsLedgerStyle.secondary)
            }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 2) {
                Text(reading).font(ConnectionLedgerStyle.mono)
                if let fact { Text(fact).foregroundStyle(SettingsLedgerStyle.secondary) }
            }.fixedSize()
            Group {
                if selected {
                    Text("Current").foregroundStyle(SettingsLedgerStyle.secondary)
                } else {
                    Button("Use…") {
                        guard access == .ready(listing.scope) else { reset(); return }
                        model.propose(row.id, scope: listing.scope)
                        confirming = model.pending != nil
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                    .accessibilityLabel("Use \(row.choice.name) for the TorBox account")
                }
            }.frame(width: 64, alignment: .trailing)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .padding(.vertical, 4)
        .connectionRule()
    }

    private func start(_ scope: TorBoxRegionScope, change: TorBoxRegionProposal?) {
        guard !model.phase.busy, access == .ready(scope) else { return }
        let current: TorBoxRegionClient.Current = { access == .ready(scope) }
        work?.cancel()
        work = Task {
            guard !Task.isCancelled, current() else { return }
            let key = debrid.settings.apiKey(for: "torbox")
            if let change {
                await model.confirm(change, scope: scope, key: key, current: current)
            } else {
                await model.check(scope: scope, key: key, current: current)
            }
        }
    }

    private func reset() {
        work?.cancel()
        work = nil
        model.reset()
        expanded = false
        confirming = false
    }
}

private extension TorBoxRegionError {
    var regionMessage: String {
        switch self {
        case .offline: "Offline. Check regions again when connected."
        case .unavailable: "TorBox is unavailable. Try again later."
        case .limited: "TorBox is limiting requests. Try again later."
        case .denied: "Check your TorBox account and permissions."
        case .invalidResponse: "Couldn’t verify the TorBox choices. Review them in TorBox settings."
        case .changed: "The account or available regions changed. Check again."
        case .rejected: "TorBox declined the request. Check your account settings."
        case .unconfirmed: "Couldn’t confirm the change. Check the account setting before trying again."
        }
    }
}
