import SwiftUI

struct DiscordPresenceSettings: View {
    @ObservedObject private var presence = DiscordPresence.shared
    @State private var editingID = false
    @State private var draftID = ""

    var body: some View {
        SettingsSection(title: "Discord") {
            SettingsGroup {
                SettingsSwitchRow(title: "Discord Rich Presence",
                    subtitle: "Show this profile’s playing title, episode and playback state on Discord.",
                    isOn: Binding(get: { presence.enabled }, set: { presence.configure(enabled: $0, clientID: presence.clientID) }))
                    .disabled(presence.profileID == nil || !DiscordPresence.validClientID(presence.clientID))
                SettingsNavigationRow(title: "Discord application ID",
                    subtitle: presence.clientID.isEmpty ? "Add a public Discord application ID to enable sharing." : "Application \(presence.clientID)",
                    systemImage: "app.connected.to.app.below.fill", enabled: presence.profileID != nil) {
                        draftID = presence.clientID
                        editingID = true
                    }
                if presence.enabled {
                    SettingsInfoRow(text: statusText, symbol: "person.2.wave.2")
                }
            }
        }
        .sheet(isPresented: $editingID) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Discord application").font(FFont.page)
                Text("Use the public Application ID from your Discord Developer Portal. Discord displays that application’s name on your activity.")
                    .font(FFont.caption).foregroundStyle(Theme.ink2)
                TextField("Application ID", text: $draftID).textFieldStyle(.roundedBorder)
                HStack {
                    Button("Cancel") { editingID = false }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Save") {
                        presence.configure(enabled: presence.enabled, clientID: trimmed)
                        editingID = false
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!trimmed.isEmpty && !DiscordPresence.validClientID(trimmed))
                }
            }
            .padding(24).frame(width: 420)
        }
        .onChange(of: presence.profileID) { _, _ in editingID = false; draftID = "" }
    }

    private var trimmed: String { draftID.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var statusText: String {
        switch presence.status {
        case .idle: "Playback will appear while Discord is open."
        case .waiting: "Waiting for the Discord desktop app."
        case .shared: "Sharing the current playback with Discord."
        case .refused: "Discord declined the activity. Check the application ID and Discord’s activity privacy settings."
        }
    }
}
