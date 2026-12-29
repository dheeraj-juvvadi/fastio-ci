import SwiftUI
import AppKit
import Combine

/// Settings, Advanced, "Control from other apps". Off for every profile until
/// its owner turns it on.
struct AgentControlSettings: View {
    @ObservedObject private var agent = AgentControl.shared
    @State private var copied = false
    @State private var duration: AgentDuration = .hour
    @State private var pending: AgentAccess?
    @State private var approvingProfile: UUID?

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
                            FilterPill(title: value.title, isOn: agent.access == value) {
                                if value == .off { agent.setAccess(.off) }
                                else {
                                    approvingProfile = Settings.shared.activeProfileID
                                    pending = value
                                }
                            }
                        }
                    }
                    .pillTrack(agent.access)
                }
                .padding(.horizontal, 16).padding(.vertical, 14)
                .modifier(SettingsRowHighlight(title: "Control from other apps"))
                SettingsPreferencePicker("Allow for", selection: $duration) {
                    ForEach(AgentDuration.allCases) { Text($0.title).tag($0) }
                }
                if agent.access != .off {
                    SettingsInfoRow(text: expiryLabel, symbol: "clock")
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
        .onReceive(Settings.shared.$activeProfileID.removeDuplicates().dropFirst()) { _ in pending = nil }
        .onReceive(AuthStore.shared.$state.map(\.userId).removeDuplicates().dropFirst()) { _ in pending = nil }
        .alert("Allow \(pending?.title.lowercased() ?? "access")?", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { value in
            Button(value == .control ? "Allow Control" : "Allow Reading") {
                allow(value)
            }
            if value == .control {
                Button("Allow Control and New Downloads") { allow(value, downloads: true) }
            }
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: { value in
            Text("Any app running as your Mac user can \(value == .read ? "read this profile’s titles, sources, searches and stats." : "change preferences, edit the library and control playback and queued downloads. Allowing new downloads also lets apps use your data and disk space. Each addition requires a separate confirmation through the CLI.") Access lasts \(duration == .session ? "until you quit" : "for up to " + duration.title) and ends when you lock the Mac or change profiles.")
        }
    }

    private func allow(_ value: AgentAccess, downloads: Bool = false) {
        guard let approvingProfile, Settings.shared.activeProfileID == approvingProfile else { return }
        agent.setAccess(value, duration: duration, costly: downloads)
    }

    private var expiryLabel: String {
        if let date = agent.expiresAt { return "Active until " + date.formatted(date: .omitted, time: .shortened) + ". Select Off to revoke now." }
        return "Active until you quit. Select Off to revoke now."
    }

    private var explanation: String {
        switch agent.access {
        case .off: "Allow local agents to use fastioctl for this profile. Access is off until you approve it."
        case .read: "Local apps can view this profile’s library, search, settings and playback state."
        case .control: agent.allowsCostly
            ? "Local apps can control this profile and add new downloads. Select Off to revoke access."
            : "Local apps can change preferences, edit the library and control playback and the queue. Adding downloads is off."
        }
    }

    static var command: String {
        let tool = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/fastioctl").path
        return "'" + tool.replacingOccurrences(of: "'", with: "'\\''") + "' commands"
    }
}
