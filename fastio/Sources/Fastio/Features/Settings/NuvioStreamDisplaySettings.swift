import Combine
import SwiftUI

struct NuvioStreamDisplaySettings: View {
    let openSelection: () -> Void
    @ObservedObject private var playback = PlaybackStore.shared
    @State private var draft: String?
    @State private var invalidSite = false

    private var display: Binding<NuvioStreamDisplay> {
        $playback.settings.desktopOptions.streamDisplay
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsControlSection(title: "Streams") {
                preview
                SettingsSwitchRow(title: "Size badges", isOn: display.showSizeBadges)
                NuvioPreferenceChoice(title: "Badge position", selection: display.placement,
                                      options: NuvioStreamDisplay.Placement.allCases,
                                      label: { $0 == .top ? "Top" : "Bottom" })
                SettingsSwitchRow(title: "Addon logo", isOn: display.showAddonLogo)
            }
            SettingsControlSection(title: "Fusion badges") {
                SettingsChipRow(title: "Technical details",
                    options: NuvioStreamDisplay.Group.allCases.map { ($0, $0.rawValue) },
                    isOn: { display.wrappedValue.groups.contains($0) }) { group in
                        var value = display.wrappedValue
                        if !value.groups.insert(group).inserted { value.groups.remove(group) }
                        display.wrappedValue = value
                    }
                SettingsSwitchRow(title: "Show in player", isOn: display.showInPlayer)
                VStack(alignment: .leading, spacing: 8) {
                    SettingsPreferenceField("Fusion badge URLs", text: Binding(
                        get: { draft ?? display.wrappedValue.fusionBadgeURLs.joined(separator: ", ") },
                        set: { draft = $0; invalidSite = false }
                    ), onCommit: saveSites)
                    Text(invalidSite ? "Use HTTPS sites without paths, sign-in details, or query parameters."
                         : "Limit technical badges to these HTTPS sites, separated by commas. Leave blank for all streams.")
                        .font(FFont.caption).foregroundStyle(invalidSite ? Theme.lamp : Theme.ink2)
                }
                Button("Reset stream display") {
                    draft = nil
                    invalidSite = false
                    display.wrappedValue = .init()
                }.buttonStyle(.plain).foregroundStyle(Theme.accentFill)
            }
            SettingsGroup {
                SettingsNavigationRow(title: "Stream selection", subtitle: "Autoplay, quality, sources and filters.",
                                      action: openSelection)
            }
        }
        .onReceive(Settings.shared.$activeProfileID.dropFirst()) { _ in
            draft = nil
            invalidSite = false
        }
    }

    private func saveSites() {
        guard let draft else { return }
        let fields = draft.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let sites = fields.compactMap(NuvioStreamDisplay.origin)
        guard fields.count == sites.count, sites.count <= 32 else { invalidSite = true; return }
        display.wrappedValue.fusionBadgeURLs = sites
        self.draft = nil
        invalidSite = false
    }

    private var preview: some View {
        let source = Stream(url: display.wrappedValue.fusionBadgeURLs.first,
                            name: "2160p BluRay HDR10 HEVC Atmos", title: "14.2 GB")
        let sample = ScoredStream(stream: source, addonName: "Addon", addonLogo: nil)
        return VStack(alignment: .leading, spacing: 8) {
            NuvioSourceAttribution(scored: sample)
            NuvioStreamBadges(scored: sample, placement: .top)
            Text("Stream preview").font(NuvioDesktop.font(15, .semibold))
            NuvioStreamBadges(scored: sample, placement: .bottom)
            if display.wrappedValue.showInPlayer && !display.wrappedValue.groups.isEmpty {
                Divider()
                NuvioPlayerBadges(playback: "1080p AVC AAC", metadata: [source.hintText])
            }
        }
    }
}

struct NuvioSourceAttribution: View {
    let scored: ScoredStream
    @ObservedObject private var playback = PlaybackStore.shared

    var body: some View {
        HStack(spacing: 6) {
            if playback.settings.desktopOptions.streamDisplay.showAddonLogo {
                CachedImage(url: scored.addonLogo.flatMap(URL.init(string:)), contentMode: .fit,
                            targetSize: CGSize(width: 18, height: 18), diskOnly: true) {
                    Color.clear
                } failure: {
                    Image(systemName: "puzzlepiece.extension")
                }
                .frame(width: 18, height: 18).accessibilityHidden(true)
            }
            Text(scored.addonName).lineLimit(1)
        }
        .font(NuvioDesktop.font(12)).foregroundStyle(Theme.ink2)
    }
}

struct NuvioStreamBadges: View {
    let scored: ScoredStream
    let placement: NuvioStreamDisplay.Placement
    @ObservedObject private var playback = PlaybackStore.shared

    var body: some View {
        let display = playback.settings.desktopOptions.streamDisplay
        if display.placement == placement {
            let stream = scored.stream
            let showTags = !display.groups.isEmpty && (display.fusionBadgeURLs.isEmpty || display.allowsBadges(for: stream.bestURL))
            let tags = showTags ? display.badges(for: DetailSourceFacts(stream)) : []
            let size = display.showSizeBadges ? stream.sizeLabel : nil
            NuvioBadgeStrip(labels: tags + [size].compactMap { $0 })
        }
    }
}

struct NuvioPlayerBadges: View {
    let playback: String
    let metadata: [String]
    @ObservedObject private var store = PlaybackStore.shared

    var body: some View {
        let display = store.settings.desktopOptions.streamDisplay
        if display.showInPlayer && !display.groups.isEmpty {
            let tracks = DetailSourceFacts(Stream(title: playback))
            let release = DetailSourceFacts(Stream(title: metadata.joined(separator: " ")))
            NuvioBadgeStrip(labels: display.badges(for: tracks, fallback: release))
        }
    }
}

private struct NuvioBadgeStrip: View {
    let labels: [String]

    var body: some View {
        if !labels.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    ForEach(labels.indices, id: \.self) { index in FTag(labels[index]) }
                }.fixedSize()
                Text(labels.joined(separator: " · ")).font(NuvioDesktop.font(12, .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
