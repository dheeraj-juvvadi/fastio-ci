import AppKit
import Network
import SwiftUI

/// Only the isolated screenshot harness supplies this value. Its data never
/// enters the live recorder, the profile's file or a network monitor.
struct ConnectionLedgerFixture: Sendable {
    let snapshot: PlaybackSpeedSnapshot
    let now: Date
    let offline: Bool
}

extension EnvironmentValues {
    @Entry var connectionLedgerFixture: ConnectionLedgerFixture? = nil
}

struct ConnectionLedgerView: View {
    let profileID: UUID?
    let width: CGFloat
    let openBuffer: () -> Void

    var body: some View {
        if let profileID {
            ConnectionLedgerContent(profileID: profileID, width: width, openBuffer: openBuffer)
                .id(profileID)
        } else {
            Text("Choose a profile to view connection history.")
                .foregroundStyle(SettingsLedgerStyle.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.top, 12)
        }
    }
}

private struct ConnectionLedgerContent: View {
    let profileID: UUID
    let width: CGFloat
    let openBuffer: () -> Void
    @Environment(\.screenIsActive) private var active
    @Environment(\.connectionLedgerFixture) private var fixture
    @State private var range = ConnectionLedgerRange.week
    @State private var report: ConnectionLedgerReport?
    @State private var selected: UUID?
    @State private var offline = false
    @State private var confirmingClear = false
    @State private var showNetworkHint = false

    var body: some View {
        ScrollView {
            if let report, report.range == range {
                content(report)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 12).padding(.bottom, 36)
            } else if active {
                ProgressView("Reading connection history…")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 12)
            }
        }
        .scrollIndicators(.hidden)
        .task(id: active ? range : nil) {
            guard active else { return }
            let requested = range
            if let fixture {
                await display(fixture.snapshot, range: requested, now: fixture.now)
                return
            }
            let stream = await PlaybackSpeedHistory.shared.snapshots(profileID: profileID)
            for await snapshot in stream {
                guard !Task.isCancelled else { return }
                await display(snapshot, range: requested, now: Date())
            }
        }
        .task(id: active) {
            guard active, fixture == nil else { return }
            // Local path status is event-driven. It makes no connectivity probe.
            let monitor = NWPathMonitor()
            let (paths, continuation) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingNewest(1))
            monitor.pathUpdateHandler = { path in continuation.yield(path.status == .unsatisfied) }
            monitor.start(queue: DispatchQueue(label: "Fastio.ConnectionLedger.path", qos: .utility))
            defer { monitor.cancel() }
            for await unavailable in paths {
                guard !Task.isCancelled else { return }
                if offline != unavailable { offline = unavailable }
                if !unavailable && showNetworkHint { showNetworkHint = false }
            }
        }
        .onChange(of: range) { _, _ in
            if selected != nil { selected = nil }
        }
        .confirmationDialog("Clear connection history?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear history", role: .destructive) {
                guard fixture == nil, active, Settings.shared.activeProfileID == profileID else { return }
                Task { await PlaybackSpeedHistory.shared.clearCompleted(profileID: profileID) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Completed plays will be removed for this profile on this Mac. Any current play will keep recording.")
        }
    }

    private func display(_ snapshot: PlaybackSpeedSnapshot, range requested: ConnectionLedgerRange, now: Date) async {
        let next = await PlaybackSpeedHistory.shared.connectionReport(snapshot, range: requested, now: now)
        guard !Task.isCancelled, requested == range, report != next else { return }
        if let selected, !next.plays.contains(where: { $0.id == selected }) { self.selected = nil }
        report = next
    }

    @ViewBuilder private func content(_ report: ConnectionLedgerReport) -> some View {
        let gap: CGFloat = width >= 1080 ? 56 : 28
        let left = min(640, (width - gap) * 0.52)
        let isOffline = fixture?.offline ?? offline
        let inspected = report.inspected(selected)
        if width >= 800 {
            HStack(alignment: .top, spacing: gap) {
                VStack(alignment: .leading, spacing: 28) {
                    ConnectionServers(report: report, offline: isOffline, profileID: profileID)
                    doctor(report, play: inspected, offline: isOffline)
                }
                .frame(width: left, alignment: .topLeading)
                speed(report, play: inspected)
            }
        } else {
            VStack(alignment: .leading, spacing: 28) {
                ConnectionServers(report: report, offline: isOffline, profileID: profileID)
                speed(report, play: inspected)
                doctor(report, play: inspected, offline: isOffline)
            }
        }
    }

    private func speed(_ report: ConnectionLedgerReport, play: PlaybackSpeedPlay?) -> some View {
        ConnectionSpeedChart(report: report, inspected: play, range: $range, selection: $selected,
                             clear: { confirmingClear = true })
    }

    private func doctor(_ report: ConnectionLedgerReport, play: PlaybackSpeedPlay?, offline: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                ConnectionHeading("Buffering doctor")
                Spacer(minLength: 4)
                if let play, report.plays.count > 1 {
                    Menu {
                        ForEach(report.plays) { item in
                            Button {
                                if selected != item.id { selected = item.id }
                            } label: {
                                let text = playLabel(item)
                                if item.id == play.id { Label(text, systemImage: "checkmark") }
                                else { Text(text) }
                            }
                        }
                    } label: {
                        Text(playLabel(play)).lineLimit(1).truncationMode(.middle)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Inspect play")
                    .accessibilityValue(playLabel(play))
                } else if let play {
                    Text(playLabel(play)).foregroundStyle(SettingsLedgerStyle.secondary)
                }
            }
            .frame(minHeight: 32)

            if offline {
                HStack(spacing: 10) {
                    ConnectionIndicator(state: .attention)
                    Text("No network")
                    Spacer(minLength: 4)
                    Button("Network settings") {
                        guard fixture == nil else { return }
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension"),
                           NSWorkspace.shared.open(url) { return }
                        if !showNetworkHint { showNetworkHint = true }
                    }
                    .buttonStyle(.bordered)
                }
                .frame(minHeight: 44)
                .connectionRule()
                if showNetworkHint {
                    Text("Open Network in System Settings.").foregroundStyle(SettingsLedgerStyle.secondary)
                }
            }

            if let play {
                ForEach(ConnectionLedgerCheck.checks(for: play)) { check in
                    ConnectionCheckRow(check: check)
                }
                HStack(spacing: 8) {
                    Text(play.id == report.liveID ? "Current play" : play.id == report.plays.first?.id ? "Latest play" : "Selected play")
                        .foregroundStyle(SettingsLedgerStyle.secondary)
                    Text(ConnectionLedgerFormat.stalls(play.stalls)).monospacedDigit()
                    Spacer(minLength: 4)
                    Button("Buffer settings", action: openBuffer)
                        .buttonStyle(.bordered).controlSize(.small)
                }
                .frame(minHeight: 44).connectionRule()
                if let suggestion = ConnectionLedgerCheck.suggestion(for: play) {
                    Text(suggestion)
                        .foregroundStyle(SettingsLedgerStyle.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 6)
                }
            } else {
                Text("Checks appear after a stream starts playing through Fastio’s cache.")
                    .foregroundStyle(SettingsLedgerStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .connectionRule()
            }
        }
    }

    private func playLabel(_ play: PlaybackSpeedPlay) -> String {
        let detail = play.medianMbps.map(ConnectionLedgerFormat.speed) ?? "No speed reading"
        return "\(ConnectionLedgerFormat.date(play.startedAt)) · \(detail)"
    }
}

struct ConnectionHeading: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).font(.system(size: 15, weight: .semibold))
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityAddTraits(.isHeader)
    }
}

extension View {
    func connectionRule() -> some View {
        overlay(alignment: .top) { Rectangle().fill(SettingsLedgerStyle.line).frame(height: 1) }
    }
}

enum ConnectionLedgerStyle {
    static let lamp = Color(red: 240.0 / 255, green: 74.0 / 255, blue: 47.0 / 255)
    static let mono = Font.system(size: 12, design: .monospaced)
}

private struct ConnectionIndicator: View {
    let state: ConnectionLedgerCheck.State
    var body: some View {
        Group {
            switch state {
            case .attention: Circle().fill(ConnectionLedgerStyle.lamp).frame(width: 6, height: 6)
            case .clear: Image(systemName: "checkmark").font(.system(size: 11, weight: .medium))
            case .fact: Circle().strokeBorder(lineWidth: 1).frame(width: 5, height: 5)
            case .unknown: Image(systemName: "minus").font(.system(size: 10))
            }
        }
        .foregroundStyle(SettingsLedgerStyle.secondary)
        .frame(width: 16).accessibilityHidden(true)
    }
}

private struct ConnectionCheckRow: View {
    let check: ConnectionLedgerCheck
    var body: some View {
        HStack(spacing: 10) {
            ConnectionIndicator(state: check.state)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    Text(check.title).frame(width: 144, alignment: .leading)
                    detail.fixedSize()
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(check.title)
                    detail.fixedSize(horizontal: false, vertical: true)
                }.padding(.vertical, 6)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .connectionRule()
        .accessibilityElement(children: .combine)
        .accessibilityLabel((check.state == .attention ? "Attention, " : "") + check.title + ", " + check.detail)
    }

    private var detail: some View {
        Text(check.detail).foregroundStyle(SettingsLedgerStyle.secondary).monospacedDigit()
    }
}
