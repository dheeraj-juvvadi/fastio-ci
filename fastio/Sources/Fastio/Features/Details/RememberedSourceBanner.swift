import SwiftUI

struct RememberedSourceBanner: View {
    let source: ScoredStream
    let play: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "clock.arrow.circlepath")
                .font(FFont.caption)
                .foregroundStyle(Theme.ink3)
            Text("Last time: \(sourceLabel)")
                .font(FFont.caption)
                .foregroundStyle(Theme.ink2)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            PillButton(title: "Play", icon: "play.fill", height: 32, isOn: true,
                       accessibilityTitle: "Play remembered source", action: play)
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .fGlass(Capsule(), style: .flat)
    }

    private var sourceLabel: String {
        let format = source.stream.hintText.localizedCaseInsensitiveContains("remux") ? "REMUX" : nil
        let quality = [source.stream.quality, format].compactMap { $0 }.joined(separator: " ")
        return [quality.isEmpty ? nil : quality, source.addonName].compactMap { $0 }.joined(separator: " · ")
    }
}
