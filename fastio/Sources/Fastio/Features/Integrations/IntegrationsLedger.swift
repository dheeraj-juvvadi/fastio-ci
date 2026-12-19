import SwiftUI

enum IntegrationsPanel: Sendable { case letterboxd, moctale }

/// Optional presentation values for the isolated capture harness. No credentials,
/// URLs or accounts are needed to exercise the inspector and its error states.
struct IntegrationsFixture: Sendable {
    var torBox: IntegrationsDebridFacts? = nil
    var trackers: [TrackingProviderId: IntegrationsTrackerState] = [:]
    var timeline: IntegrationsTimeline? = nil
    var imported: IntegrationsMoctaleReceipts.Receipt? = nil
}

extension EnvironmentValues {
    @Entry var integrationsInitialPanel: IntegrationsPanel? = nil
    @Entry var integrationsFixture: IntegrationsFixture? = nil
    @Entry var integrationsImportPanel: Binding<Bool>? = nil
    @Entry var integrationsTimeline: IntegrationsTimeline? = nil
    @Entry var integrationsInlineInspector = false
}

enum IntegrationsAccess {
    @MainActor static var isPreview: Bool {
        SnapshotHarness.isActive || IsolatedRun.isActive || OfflinePlaybackHarness.isActive
    }
}

/// Retain the ledger's own ScrollViewReader, row targets, history and shortcuts.
/// The second column is a sibling of the rows and never covers their controls.
struct IntegrationsWorkspace<Rows: View>: View {
    let width: CGFloat
    let rowWidth: CGFloat
    let gap: CGFloat
    @ViewBuilder var ledger: (CGFloat) -> Rows
    @Environment(\.artworkIsVisible) private var selectedTab
    @ObservedObject private var settings = Settings.shared

    var body: some View {
        // The file picker and the system browser can temporarily take keyboard
        // focus. Dismount only when the user actually leaves the Settings tab.
        if selectedTab != false {
            IntegrationsColumns(width: width, rowWidth: rowWidth, gap: gap,
                                profile: settings.activeProfileID, ledger: ledger)
                .id(settings.activeProfileID)
        }
    }
}

private struct IntegrationsColumns<Rows: View>: View {
    let width: CGFloat
    let rowWidth: CGFloat
    let gap: CGFloat
    let profile: UUID?
    @ViewBuilder var ledger: (CGFloat) -> Rows
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.screenIsActive) private var active
    @Environment(\.integrationsInitialPanel) private var initialPanel
    @Environment(\.integrationsFixture) private var fixture
    @State private var showingImport = false
    @State private var timeline: IntegrationsTimeline?

    private var isWide: Bool { width >= 860 }
    private var displayedTimeline: IntegrationsTimeline? {
        if SnapshotHarness.isActive, let captured = fixture?.timeline { return captured }
        return timeline
    }
    private var contentWidth: CGFloat {
        guard isWide else { return max(0, width) }
        return showingImport ? max(400, width - min(520, width * 0.42) - gap) : min(rowWidth, width - gap - 304)
    }

    var body: some View {
        HStack(alignment: .top, spacing: gap) {
            ledger(contentWidth)
                .environment(\.integrationsImportPanel, $showingImport)
                .environment(\.integrationsTimeline, displayedTimeline)
                .environment(\.integrationsInlineInspector, !isWide)
                .animation(nil, value: showingImport)
            if isWide {
                if showingImport {
                    IntegrationsMoctalePanel(profile: profile, close: { showingImport = false })
                        .transition(panelTransition)
                } else {
                    ScrollView {
                        IntegrationsInspector(timeline: displayedTimeline)
                            .padding(.top, 8).padding(.bottom, 44)
                    }
                    .scrollIndicators(.hidden)
                    .frame(maxWidth: .infinity)
                    .transition(.opacity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(reduceMotion ? nil : .timingCurve(0.32, 0.72, 0, 1, duration: 0.25), value: showingImport)
        .sheet(isPresented: Binding(
            get: { showingImport && !isWide },
            set: { if !$0 && !isWide { showingImport = false } }
        )) {
            IntegrationsMoctalePanel(profile: profile, close: { showingImport = false })
                .frame(width: min(520, max(320, width - 32)), height: 500)
        }
        .onAppear {
            if SnapshotHarness.isActive && initialPanel == .moctale { showingImport = true }
        }
        .task(id: active || SnapshotHarness.isActive ? IntegrationsActivity.shared.revision : nil) {
            guard active || SnapshotHarness.isActive else { return }
            if SnapshotHarness.isActive, fixture?.timeline != nil { return }
            let events = IntegrationsActivity.shared.events
            let result = await IntegrationsTimeline.project(events, profile: profile, now: .now)
            guard !Task.isCancelled, result != timeline else { return }
            timeline = result
        }
    }

    private var panelTransition: AnyTransition {
        if reduceMotion { return .opacity }
        return .scale(scale: 0.94, anchor: .topTrailing)
            .combined(with: .offset(x: 10)).combined(with: .opacity)
    }
}

struct IntegrationsHeading<Trailing: View>: View {
    let title: String
    var count: Int? = nil
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.system(size: 15, weight: .semibold))
                .foregroundStyle(SettingsLedgerStyle.ink)
                .accessibilityAddTraits(.isHeader)
            if let count {
                Text("\(count)").monospacedDigit().foregroundStyle(SettingsLedgerStyle.muted)
            }
            Spacer(minLength: 0)
            trailing().font(.system(size: 12)).foregroundStyle(SettingsLedgerStyle.secondary)
        }
        .font(.system(size: 13))
        .frame(maxWidth: .infinity, minHeight: 32, alignment: .topLeading)
    }
}

struct IntegrationsStatus: View {
    enum State { case off, on, issue }
    let label: String
    let state: State

    init(_ label: String, _ state: State) {
        self.label = label
        self.state = state
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(state == .off ? Color.clear : state == .issue ? Theme.lamp : SettingsLedgerStyle.ink)
                .overlay { if state == .off { Circle().strokeBorder(SettingsLedgerStyle.muted, lineWidth: 1) } }
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(label).foregroundStyle(state == .issue ? SettingsLedgerStyle.ink : SettingsLedgerStyle.secondary)
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// Provider facts may wrap. Account actions always keep their intrinsic width.
struct IntegrationsRow<Control: View>: View {
    let title: String
    var initial: String? = nil
    var fact: String? = nil
    var target: String? = nil
    var selected = false
    @ViewBuilder var control: () -> Control
    @Environment(\.settingsContentWidth) private var width

    var body: some View {
        Group {
            if width >= 560 {
                HStack(spacing: 16) {
                    name.frame(width: width >= 624 ? 200 : 160, alignment: .leading)
                    detail.frame(maxWidth: .infinity, alignment: .leading)
                    actions
                }
            } else if width >= 424 {
                HStack(spacing: 12) {
                    compactName
                    actions
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    compactName
                    actions
                }
            }
        }
        .font(.system(size: 13))
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, minHeight: initial == nil ? 44 : 50, alignment: .leading)
        .overlay(alignment: .top) {
            Rectangle().fill(SettingsLedgerStyle.line).frame(height: 1).allowsHitTesting(false)
        }
        .background {
            if selected {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.white.opacity(0.045))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.white.opacity(0.26)))
                    .padding(.horizontal, -8)
            }
        }
        .modifier(SettingsRowHighlight(title: target ?? title))
        .accessibilityElement(children: .contain)
    }

    private var compactName: some View {
        VStack(alignment: .leading, spacing: 4) {
            name
            if let fact, !fact.isEmpty { detail.padding(.leading, 30) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var name: some View {
        HStack(spacing: 10) {
            if let initial {
                Text(initial).font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(SettingsLedgerStyle.canvas)
                    .frame(width: 20, height: 20)
                    .background(Color(white: 207.0 / 255), in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityHidden(true)
            }
            Text(title).fontWeight(initial == nil ? .regular : .medium)
                .foregroundStyle(initial == nil ? Color(white: 207.0 / 255) : SettingsLedgerStyle.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, initial == nil ? 30 : 0)
    }

    private var detail: some View {
        Text(fact ?? "").monospacedDigit()
            .lineLimit(width >= 560 ? 2 : nil)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(SettingsLedgerStyle.muted)
            .help(fact ?? "")
    }

    private var actions: some View {
        HStack(spacing: 12, content: control)
            .layoutPriority(1)
    }
}
