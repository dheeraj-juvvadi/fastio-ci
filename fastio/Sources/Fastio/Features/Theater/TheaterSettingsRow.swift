import SwiftUI

/// This preference applies only to Fastio's own player window.
enum TheaterSetting {
    static let title = "Theater mode"
    static let detail = "Go full screen in the built-in player."
    static let searchEntry = SettingsSearchEntry(
        id: "theater-mode", title: title, subtitle: detail,
        context: "Playback", systemImage: "arrow.up.left.and.arrow.down.right", route: .playback
    )
}

struct TheaterSettingsRow: View {
    let isOn: Binding<Bool>

    var body: some View {
        SettingsSwitchRow(title: TheaterSetting.title, subtitle: TheaterSetting.detail, isOn: isOn)
            .accessibilityHint("Fastio restores the window after playback unless you change it.")
    }
}
