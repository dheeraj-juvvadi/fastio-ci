import SwiftUI

struct SoftwareUpdateSettings: View {
    @AppStorage("fastio.releaseAudience") private var audience = UpdateAudience.stable
    @State private var checkID: UUID?
    @State private var checking = false
    @State private var releases: [FastioRelease] = []
    @State private var message: String?
    private let installer = SignedReleaseInstaller.current
    private let rawFeed = Bundle.main.object(forInfoDictionaryKey: "FastioReleaseFeedURL") as? String
    private var feed: URL? { FastioReleaseFeed.trustedURL(rawFeed) }
    private var installed: Int? { Int(AppVersion.build) }

    var body: some View {
        SettingsSection(title: "Software Updates") {
            SettingsGroup {
                SettingsStaticRow(title: "Installed version", subtitle: "Fastio \(AppVersion.display) (build \(AppVersion.build))") {
                    Image(systemName: "macwindow").foregroundStyle(Theme.ink3)
                }
                if installer != nil || (feed != nil && installed != nil) {
                    SettingsPreferencePicker("Release channel", selection: $audience) {
                        ForEach(UpdateAudience.allCases) { Text($0.title).tag($0) }
                    }
                    if let installer {
                        SettingsNavigationRow(title: "Check for signed updates…",
                            subtitle: checking ? "Verifying the installed app…" : message ?? "Review a release and choose when to install and relaunch.",
                            systemImage: "arrow.down.app", showsChevron: false, enabled: !checking) {
                                checking = true
                                Task {
                                    let error = await installer.check(audience)
                                    message = error
                                    checking = false
                                }
                            }
                    } else {
                        SettingsNavigationRow(title: "Check for updates",
                                              subtitle: checking ? "Checking Fastio releases…" : message ?? "Find releases for this Mac.",
                                              systemImage: "arrow.clockwise", showsChevron: false, enabled: !checking) {
                            checking = true
                            checkID = UUID()
                        }
                    }
                    if let installed, let release = releases.first, release.build > installed {
                        releaseRow(release, heading: "Fastio \(release.version) is available")
                    }
                    if audience == .all, !releases.isEmpty {
                        DisclosureGroup("Release history") {
                            ForEach(releases) { release in
                                releaseRow(release, heading: "Fastio \(release.version)")
                            }
                        }.padding(.horizontal, 16).padding(.vertical, 10)
                    }
                } else {
                    SettingsInfoRow(text: rawFeed == nil ? "This build is distributed manually. No Fastio release feed is configured."
                                    : "This build has invalid release metadata. Update checks are unavailable.",
                                    symbol: "shippingbox")
                }
            }
        }
        .task(id: checkID) {
            guard let feed, let installed else { return }
            if let id = checkID {
                await check(feed, installed: installed, id: id)
            } else {
                checking = true
                checkID = UUID()
            }
        }
        .onChange(of: audience) { _, _ in
            checkID = nil
            checking = false
            message = nil
            releases = []
        }
    }

    private func releaseRow(_ release: FastioRelease, heading: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(heading).font(FFont.body.weight(.semibold))
            Text("\(release.stage.rawValue.capitalized) · Build \(release.build) · macOS \(release.minimumMacOS)+")
                .font(FFont.caption).foregroundStyle(Theme.ink2)
            if let notes = release.notes, !notes.isEmpty {
                Text(verbatim: notes).font(FFont.caption).foregroundStyle(Theme.ink2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }

    private func check(_ url: URL, installed: Int, id: UUID) async {
        do {
            let data = try await FastioReleaseFeed.fetch(url)
            let matches = try FastioReleaseFeed.releases(in: data, audience: audience,
                os: ProcessInfo.processInfo.operatingSystemVersion, architecture: FastioReleaseFeed.architecture)
            guard !Task.isCancelled, id == checkID else { return }
            releases = matches
            if matches.isEmpty { message = "No releases for this Mac on this channel." }
            else if matches[0].build > installed { message = "A newer release is available." }
            else { message = "You’re running the latest available build or newer." }
        } catch {
            guard !Task.isCancelled, id == checkID else { return }
            releases = []
            message = "Couldn’t verify the Fastio release feed. Try again."
        }
        checking = false
    }
}
