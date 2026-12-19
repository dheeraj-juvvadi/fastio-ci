import SwiftUI
import AppKit

struct StreamInfoSheet: View {
    let scored: ScoredStream
    @ObservedObject private var settings = Settings.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Source").jbs(28, .bold).foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close source info") { dismiss() }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    SourcePickerTags(scored: scored)
                    SettingsGroup {
                        info("Addon", scored.addonName)
                        info("Name", scored.stream.name ?? scored.stream.title ?? "Stream")
                        info("Resolution", scored.stream.quality ?? "Not advertised")
                        info("Format / audio", scored.stream.technicalBadges.joined(separator: ", "))
                        info("Size", scored.stream.sizeLabel ?? "Not advertised")
                        info("Availability", scored.stream.availability.label)
                        info("File", scored.stream.behaviorHints?.filename ?? "Not advertised")
                        if let hash = scored.stream.infoHash { info("Torrent hash", hash) }
                    }
                    .textSelection(.enabled)
                    if settings.streamSelection.usesScore, scored.canRankForPlayback {
                        let parts = settings.streamSelection.scoreProfile.contributions(for: scored.stream)
                        SettingsControlSection(title: "Preference score") {
                            if parts.isEmpty {
                                info("Total", "0 · No matching advertised traits")
                            } else {
                                ForEach(parts, id: \.label) { part in
                                    info(part.label, String(format: "%+d", part.points))
                                }
                                info("Total", String(parts.reduce(0) { $0 + $1.points }))
                            }
                        }
                    }
                    if let link = scored.stream.actionURL {
                        CopyPill(title: "Copy playable link", text: { link.absoluteString }, height: 40)
                        Text("Signed links may contain credentials. Share them only with trusted recipients.")
                            .font(FFont.caption).foregroundStyle(Theme.ink3).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
            }
        }
        .padding(24)
        .frame(minWidth: 400, idealWidth: 512, maxWidth: 560, minHeight: 380, idealHeight: 620, maxHeight: 720)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .artContext(false)
        .presentationBackground(.clear)
        .onExitCommand { dismiss() }
    }

    private func info(_ label: String, _ value: String) -> some View {
        SettingsStaticRow(title: label) {
            Text(value.isEmpty ? "Not advertised" : value)
                .font(FFont.body).foregroundStyle(Theme.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension Stream {
    var actionURL: URL? {
        if let url = bestURL, ["https", "http", "magnet"].contains(url.scheme?.lowercased() ?? "") { return url }
        if let ytId, !ytId.isEmpty {
            var components = URLComponents(string: "https://www.youtube.com/watch")
            components?.queryItems = [URLQueryItem(name: "v", value: ytId)]
            return components?.url
        }
        if let infoHash, !infoHash.isEmpty {
            var components = URLComponents()
            components.scheme = "magnet"
            components.queryItems = [URLQueryItem(name: "xt", value: "urn:btih:\(infoHash)")]
            return components.url
        }
        return nil
    }
}
