import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct SubtitleSyncControls: View {
    @ObservedObject private var sync = SubtitleSyncController.shared
    @State private var expanded = false

    var body: some View {
        HStack {
            Spacer()
            PillButton(title: "Subtitle timing", icon: "captions.bubble") { expanded.toggle() }
                .disabled(!sync.connected)
                .popover(isPresented: $expanded, arrowEdge: .bottom) { controls }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 8)
        .background(Theme.surface)
        .artContext(false)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top, spacing: 12) {
                Text("Subtitle timing").font(FFont.page).foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close subtitle timing") { expanded = false }
            }
            Text(sync.message)
                .font(FFont.body)
                .foregroundStyle(Theme.ink2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.updatesFrequently)
            HStack(spacing: 12) {
                PillButton(title: "−0.1 s") { sync.nudge(-0.1) }
                    .help("Show subtitles 0.1 seconds earlier")
                    .accessibilityLabel("Subtitles 0.1 seconds earlier")
                Text(String(format: "%+.1f s", sync.delay))
                    .font(FFont.body.weight(.semibold)).foregroundStyle(Theme.ink)
                    .monospacedDigit()
                    .frame(minWidth: 70)
                    .accessibilityLabel("Subtitle delay \(sync.delay, specifier: "%.1f") seconds")
                PillButton(title: "+0.1 s") { sync.nudge(0.1) }
                    .help("Show subtitles 0.1 seconds later")
                    .accessibilityLabel("Subtitles 0.1 seconds later")
            }
            .frame(maxWidth: .infinity)
            .padding(14)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .disabled(sync.track == nil || !sync.connected)
            HStack {
                PillButton(title: "Reset") { sync.reset() }
                    .disabled(sync.track == nil || !sync.connected)
                Spacer()
                if sync.busy {
                    FLoader().accessibilityLabel("Syncing subtitles")
                    PillButton(title: "Cancel") { sync.cancelSync(); sync.message = "AutoSync cancelled." }
                } else {
                    PillButton(title: "AutoSync", isOn: true) { sync.autoSync() }
                        .disabled(sync.track == nil || !sync.connected)
                }
            }
            Text("Positive delay shows subtitles later. AutoSync compares timing with an embedded subtitle track.")
                .font(FFont.caption).foregroundStyle(Theme.ink3)
                .fixedSize(horizontal: false, vertical: true)
            PillButton(title: "Open subtitle file…", icon: "doc", action: openSubtitle)
                .disabled(!sync.connected)
        }
        .padding(24)
        .frame(width: 420)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .presentationBackground(.clear)
        .artContext(false)
        .onExitCommand { expanded = false }
    }

    private func openSubtitle() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["srt", "vtt"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        sync.openSubtitle(url)
    }
}
