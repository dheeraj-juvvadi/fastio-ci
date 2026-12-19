import SwiftUI
import AppKit

/// Settings, Advanced, "Control from other apps". Off for every profile until
/// its owner turns it on.
struct AgentControlSettings: View {
    @ObservedObject private var agent = AgentControl.shared
    @State private var copied = false

    var body: some View {
        SettingsSection(title: "Control from other apps") {
            SettingsGroup {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Control from other apps").font(FFont.body.weight(.semibold)).foregroundStyle(Theme.ink)
                        Text(explanation).font(FFont.caption).foregroundStyle(Theme.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 6) {
                        ForEach(AgentAccess.allCases, id: \.self) { value in
                            FilterPill(title: value.title, isOn: agent.access == value) { agent.setAccess(value) }
                        }
                    }
                    .pillTrack(agent.access)
                }
                .padding(.horizontal, 16).padding(.vertical, 14)
                .modifier(SettingsRowHighlight(title: "Control from other apps"))
                if agent.access != .off {
                    SettingsNavigationRow(title: copied ? "Copied" : "Copy the command line",
                                          subtitle: Self.command, showsChevron: false) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(Self.command, forType: .string)
                        copied = true
                    }
                }
                if let problem = agent.problem {
                    SettingsInfoRow(text: problem, symbol: "exclamationmark.triangle")
                }
            }
        }
        .onChange(of: agent.access) { _, _ in copied = false }
    }

    private var explanation: String {
        switch agent.access {
        case .off: "Scripts and assistants on this Mac can't reach this profile."
        case .read: "Apps you run can see this profile's page, library, search and stats. They can't change anything."
        case .control: "Apps you run can also navigate, edit the library and control playback. They can't switch profiles or see passwords and stream links."
        }
    }

    static var command: String {
        let tool = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/fastioctl").path
        return "\"\(tool)\" commands"
    }
}
