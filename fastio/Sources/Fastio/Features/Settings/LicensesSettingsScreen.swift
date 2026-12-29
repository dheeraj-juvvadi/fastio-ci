import SwiftUI

// MARK: - Licenses & Attribution (source settings/LicensesAttributionsPage.kt)
//
// Static credits for the bundled dependencies. The source renders a list of
// library names and license identifiers; this mirrors that list for the
// components actually linked into fastio.

struct LicensesSettingsScreen: View {
    let onBack: () -> Void

    private let entries: [(String, String)] = [
        ("Nuvio Engine", "GPL-3.0-or-later — torrent streaming; full engine and dependency notices are bundled in Resources/NuvioEngineLicenses."),
        ("Nuvio Desktop 0.1.44-beta", "GPL-3.0. Nuvio Desktop contributors. SwiftUI adaptation by Fastio contributors, 21 December 2026. Controller feedback credits NuvioDeck."),
        ("mpv / libplacebo", "GPL-2.0+ / LGPL-2.1+ — playback and tone mapping"),
        ("FFmpeg", "LGPL-2.1+ — demuxing and software decode"),
        ("JetBrains Sans", "SIL Open Font License 1.1"),
        ("SwiftUI / Foundation", "Apple SDK"),
        ("Stremio addon protocol", "Community specification")
    ]

    var body: some View {
        SettingsPageChrome(title: "Licenses & Attribution", onBack: onBack) {
            SettingsSection(title: "Open source") {
                SettingsGroup {
                    ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.0)
                                .font(FFont.body.weight(.semibold))
                                .foregroundStyle(Theme.ink)
                            Text(entry.1)
                                .font(FFont.caption)
                                .foregroundStyle(Theme.ink2)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }
                }
            }

            // Rare UI's licence asks for a visible link wherever its ported
            // components ship; keep this entry while any Rare UI port remains.
            SettingsSection(title: "Interface motion") {
                SettingsGroup {
                    VStack(alignment: .leading, spacing: 3) {
                        Link(destination: URL(string: "https://rareui.com")!) {
                            Text("Rare UI — rareui.com")
                                .font(FFont.body.weight(.semibold))
                                .foregroundStyle(Theme.ink)
                                .padding(.horizontal, 12).frame(minHeight: 32)
                                .fGlass(Capsule(), style: .flat)
                        }
                        .pointerStyle(.link)
                        Text("Rolling numbers, the morphing panel, the delete button, PIN slots, the rail dot, status shimmer, staged rise, poster folders and the copy pill are SwiftUI ports of Rare UI components. © 2026 Swami Malode, MIT + Commons Clause + Attribution.")
                            .font(FFont.caption)
                            .foregroundStyle(Theme.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }

            SupporterMembershipSection().id(AuthStore.shared.state.userId)
            UpstreamContributors()

            SettingsSection(title: "About") {
                SettingsGroup {
                    Link("Support the Nuvio project", destination: URL(string: "https://nuvio.tv/support")!)
                        .padding(16)
                    SettingsInfoRow(text: "fastio is a native macOS client for the Stremio addon protocol.")
                    SettingsInfoRow(text: "Version \(AppVersion.display) (\(AppVersion.build))")
                }
            }
        }
    }
}
