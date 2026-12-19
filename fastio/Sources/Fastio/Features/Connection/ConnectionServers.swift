import SwiftUI

struct ConnectionServers: View {
    let report: ConnectionLedgerReport
    let offline: Bool
    let profileID: UUID
    @State private var expanded = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                ConnectionHeading("Server")
                Text(status).foregroundStyle(SettingsLedgerStyle.secondary)
                Spacer(minLength: 0)
                if report.servers.count > 4 {
                    Button(expanded ? "Show fewer" : "All \(report.servers.count)") { expanded.toggle() }
                        .buttonStyle(.borderless)
                }
            }
            .frame(minHeight: 32, alignment: .leading)
            if report.servers.isEmpty {
                Text(report.liveID == nil ? "No servers measured in this period." : "Waiting for download activity.")
                    .foregroundStyle(SettingsLedgerStyle.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .connectionRule()
            } else {
                let fastest = report.servers.first?.mbps ?? 0
                ForEach(report.servers.prefix(expanded ? report.servers.count : 4)) { server in
                    row(server, fastest: fastest)
                }
            }
            RegionChoiceView(report: report, offline: offline, profileID: profileID)
        }
    }

    private var status: String {
        if offline { return "Offline · saved readings" }
        if report.liveID != nil && report.isPlaying {
            return report.inspected(nil)?.medianMbps == nil ? "Measuring during playback" : "Playing now"
        }
        return report.servers.isEmpty ? "During playback" : "Median by play"
    }

    private func row(_ server: ConnectionLedgerReport.Server, fastest: Double) -> some View {
        let current = server.current && !offline
        let speed = server.mbps.map(ConnectionLedgerFormat.speed) ?? "No rate"
        let fact = current ? "In use" : ConnectionLedgerFormat.plays(server.count)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                name(server, current: current).frame(width: 160, alignment: .leading)
                meter(server, fastest: fastest).frame(minWidth: 48)
                Text(speed).font(ConnectionLedgerStyle.mono).fixedSize()
                    .frame(minWidth: 74, alignment: .trailing)
                Text(fact).foregroundStyle(current ? SettingsLedgerStyle.ink : SettingsLedgerStyle.secondary)
                    .fixedSize().frame(width: 64, alignment: .trailing)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    name(server, current: current)
                    Spacer(minLength: 4)
                    Text(speed).font(ConnectionLedgerStyle.mono)
                    Text(fact).foregroundStyle(SettingsLedgerStyle.secondary)
                }
                meter(server, fastest: fastest)
            }.padding(.vertical, 8)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .connectionRule()
        .background(current ? Color.white.opacity(0.05) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(server.id.label), \(speed), \(fact)")
        .help("Median playback download speed · \(ConnectionLedgerFormat.plays(server.count))")
    }

    private func name(_ server: ConnectionLedgerReport.Server, current: Bool) -> some View {
        HStack(spacing: 8) {
            Circle().fill(current ? SettingsLedgerStyle.ink : .clear).frame(width: 6, height: 6)
            Text(server.id.label).lineLimit(1).minimumScaleFactor(0.9)
        }
    }

    private func meter(_ server: ConnectionLedgerReport.Server, fastest: Double) -> some View {
        GeometryReader { proxy in
            let fraction = fastest > 0 ? min(1, (server.mbps ?? 0) / fastest) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(contrast == .increased ? 0.3 : 0.12))
                Capsule().fill(SettingsLedgerStyle.ink).frame(width: proxy.size.width * CGFloat(fraction))
            }
        }.frame(height: 4)
    }
}
