import SwiftUI

struct SkipSourcesSettingsSection: View {
    @ObservedObject private var store = SkipSourceStore.shared
    @State private var status: String?

    /// The stored value stays nil (default on) until the user changes it, and
    /// is only written when it actually changes.
    private var localDetection: Binding<Bool> {
        Binding(get: { store.settings.localDetection },
                set: { value in
                    if value != store.settings.localDetection { store.settings.localDetectionEnabled = value }
                })
    }

    var body: some View {
        SettingsSection(title: "Skip sources") {
            SettingsControlGroup {
                    SettingsPreferenceField("IntroDB server address", text: $store.settings.introDBAddress)
                    Text("Enter your IntroDB service address to load intro, recap and outro timings. Chapter markers work without a service.")
                        .font(FFont.caption).foregroundStyle(Theme.ink2)
                    IntroDBSubmissionSettings()
                    SettingsPreferenceToggle("Detect intros and credits on this Mac", isOn: localDetection)
                    Text("Compares audio across episodes of a season and looks for credit frames. Uses only what is already cached; nothing is uploaded or downloaded.")
                        .font(FFont.caption).foregroundStyle(Theme.ink2)
                    SettingsPreferenceToggle("Use AnimeSkip", isOn: $store.settings.animeSkipEnabled)
                    if store.settings.animeSkipEnabled {
                        SettingsPreferenceField("AnimeSkip client ID", text: $store.settings.animeSkipClientID)
                        Text("AnimeSkip requires its client ID. For IMDb, MAL or Kitsu titles, add a Simkl client ID in Tracking to resolve the correct anime episode.")
                            .font(FFont.caption).foregroundStyle(Theme.ink2)
                    }
                    HStack {
                        Text("Timings are cached for 24 hours.").font(FFont.caption).foregroundStyle(Theme.ink2)
                        Spacer()
                        PillButton(title: "Clear timing cache", height: 32) {
                            Task {
                                await SkipSegmentRepository.shared.clear()
                                await LocalSkipStore.shared.clear()
                                status = "Timing cache cleared."
                            }
                        }
                    }
                    if let status { Text(status).font(FFont.caption).foregroundStyle(Theme.ink2) }
            }
        }
    }
}
