import SwiftUI

/// The gate uses the local authenticated profile, including Fastio's local
/// guest profile. Snapshot fixtures bypass this view and its environment.
struct TasteDestination: View {
    let initial: TasteMode
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var auth = AuthStore.shared
    @Environment(\.dismiss) private var dismiss

    struct Owner: Hashable {
        let account: String
        let profile: UUID
        let backend: String?

        init?(state: AuthState, profile: Profile?, confirmed: UUID?) {
            guard let account = state.userId, !account.isEmpty, let profile,
                  !profile.isLocked || confirmed == profile.id else { return nil }
            if profile.remoteOwnerID != nil || profile.remoteOwnerBackend != nil {
                guard ProfilePINRecovery.owns(profile, account: account, anonymous: state.isAnonymous) else { return nil }
            }
            self.account = account
            self.profile = profile.id
            backend = profile.remoteOwnerBackend
        }
    }

    private var owner: Owner? {
        Owner(state: auth.state, profile: settings.activeProfile, confirmed: settings.sessionProfileID)
    }

    var body: some View {
        if let owner, !SnapshotHarness.isActive {
            let file = ForYouHost.root.appendingPathComponent("recs.sqlite")
            TasteScreen(model: TasteModel(initial: initial, loader: {
                if let backend = owner.backend {
                    guard await BackendConfiguration.shared.current().normalizedBackendURL == backend else {
                        throw TasteReport.Problem.wrongProfile
                    }
                }
                let ledger = await MainActor.run { () -> ViewingDocument? in
                    let current = ViewingLedger.shared
                    guard current.profileID == owner.profile, !current.loadFailed else { return nil }
                    return current.document
                }
                return try await TasteReport.load(url: file, profile: owner.profile, ledger: ledger)
            }, permitted: {
                Owner(state: AuthStore.shared.state, profile: Settings.shared.activeProfile,
                      confirmed: Settings.shared.sessionProfileID) == owner
            }, didChange: { ForYouHost.shared.didFinish() }))
            .id(owner)
        } else {
            VStack(alignment: .leading, spacing: 24) {
                Droplet(icon: "chevron.left", size: 36, accessibilityTitle: "Back to Stats") { dismiss() }
                Text("Your taste").font(FFont.page)
                Text(auth.state.isLoggedIn ? "Choose an unlocked profile to see its viewing activity."
                     : "Sign in or choose a guest profile to see your taste.")
                    .foregroundStyle(Theme.ink2)
            }
            .padding(44)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Theme.canvas)
            .onExitCommand { dismiss() }
        }
    }
}

struct TasteScreen: View {
    @State private var model: TasteModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.screenIsActive) private var active
    @Environment(\.artworkIsVisible) private var tabVisible
    @State private var width: CGFloat = 1120
    private let fixture: Bool

    init(model: TasteModel, fixture: Bool = false) {
        _model = State(initialValue: model)
        self.fixture = fixture
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                header.padding(.bottom, 24)
                if let report = model.report {
                    if report.isEmpty {
                        message("No viewing activity yet", "Finish a film or episode to start building your taste.")
                    } else {
                        content(report)
                    }
                } else if model.issue == .notReady {
                    message("For You is getting ready", "Your local viewing activity hasn’t been processed yet.", retry: true)
                } else if model.issue == .wrongProfile {
                    message("Profile unavailable", "Select a profile that belongs to this account.")
                } else if model.issue == .loadFailed {
                    loadFailed
                } else {
                    ProgressView("Reading your viewing activity…").controlSize(.small)
                }
            }
            .frame(maxWidth: 1280, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .frame(maxWidth: .infinity)
            .padding(.leading, HeroMetrics.leading)
            .padding(.trailing, 32)
            .padding(.top, 44)
            .padding(.bottom, 48)
        }
        .font(FFont.body)
        .foregroundStyle(Theme.ink)
        .background(Theme.canvas)
        .artContext(false)
        .onChange(of: tabVisible != false, initial: true) { _, visible in
            if visible { model.load() } else { model.stop() }
        }
        .onDisappear { model.stop() }
        .onExitCommand { if active { dismiss() } }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Droplet(icon: "chevron.left", size: 36, accessibilityTitle: "Back to Stats") { dismiss() }
                Text("Your taste").jbs(width < 660 ? 28 : 34, .bold).tracking(-0.9)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if width >= 440 { privacy }
            }
            .overlay { if width >= 800 { modes } }
            if width < 800 {
                modes
                if width < 440 { privacy }
            }
        }
    }

    private var privacy: some View {
        Label(fixture ? "Private · Fictional data" : "Private to this profile", systemImage: "lock")
            .font(FFont.caption).foregroundStyle(Theme.ink2)
    }

    private var modes: some View {
        TextTabs(items: [(TasteMode.overview, "Overview"), (.wrapped, "Fastio Wrapped")],
                 selection: Binding(get: { model.mode }, set: model.switchMode))
            .disabled(model.report == nil)
    }

    @ViewBuilder private func content(_ report: TasteReport) -> some View {
        if model.mode == .wrapped {
            HStack(spacing: 8) {
                Text(String(model.year)).font(FFont.section).accessibilityAddTraits(.isHeader)
                yearButton(-1)
                yearButton(1)
            }
            if let year = model.annual {
                if year.isEmpty {
                    message("No activity in \(year.year)", "Try a different year to see your earlier viewing.")
                } else {
                    TasteTotals(value: year, width: width)
                    if !year.eras.isEmpty { chart }
                    lists(report)
                }
            } else if model.issue == .loadFailed {
                loadFailed
            } else {
                ProgressView("Preparing Fastio Wrapped…").controlSize(.small).padding(.top, 16)
            }
        } else {
            if model.eras.isEmpty {
                message("No viewing eras yet", "An era starts with four films in the same language and genre or four episodes of a series in one month.")
            } else {
                chart
            }
            lists(report)
        }
    }

    private func yearButton(_ offset: Int) -> some View {
        Droplet(icon: offset < 0 ? "chevron.left" : "chevron.right", size: 32,
                accessibilityTitle: offset < 0 ? "Previous year" : "Next year") {
            model.moveYear(offset)
        }
        .disabled(model.adjacentYear(offset) == nil)
    }

    private var chart: some View {
        TasteEraChart(model: model, width: width)
            .padding(.bottom, 16)
    }

    private func lists(_ report: TasteReport) -> some View {
        Section {
            TasteLists(model: model, report: report, width: width)
        } header: {
            TasteFeedback(model: model, active: active)
        }
    }

    private var loadFailed: some View {
        message("Couldn’t read your taste", "Try loading this profile’s activity again.", retry: true)
    }

    private func message(_ title: String, _ detail: String, retry: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(FFont.section)
            Text(detail).foregroundStyle(Theme.ink2).fixedSize(horizontal: false, vertical: true)
            if retry { PillButton(title: "Try again", height: 36) { model.load() } }
        }
        .frame(maxWidth: 540, alignment: .leading)
        .padding(.vertical, 20)
    }
}

private struct TasteTotals: View {
    let value: TasteYear
    let width: CGFloat

    var body: some View {
        let layout = width >= 640 ? AnyLayout(HStackLayout(alignment: .bottom, spacing: 24))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
        layout {
            VStack(alignment: .leading, spacing: 4) {
                if value.minutes > 0 {
                    Text(ViewingStats.duration(Double(value.minutes) * 60))
                        .jbs(min(76, max(48, width * 0.06)), .bold).tracking(-2).monospacedDigit()
                        .minimumScaleFactor(0.65).lineLimit(1)
                        .accessibilityLabel("\(value.minutes / 60) hours, \(value.minutes % 60) minutes")
                } else {
                    Text("No time recorded").font(FFont.section)
                }
                Text("Recorded through \(value.through.formatted(.dateTime.day().month(.abbreviated).year()))")
                    .foregroundStyle(Theme.ink2)
            }
            if width >= 640 { Spacer(minLength: 0) }
            HStack(spacing: width >= 900 ? 48 : 20) {
                total(value.titles, "Titles finished")
                total(value.episodes, "Episodes completed")
            }
        }
        .padding(.vertical, 12)
    }

    private func total(_ number: Int, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(number.formatted()).jbs(width < 640 ? 26 : 40, .semibold).tracking(-1).monospacedDigit()
            Text(label).foregroundStyle(Theme.ink2)
        }
        .accessibilityElement(children: .combine)
    }
}
