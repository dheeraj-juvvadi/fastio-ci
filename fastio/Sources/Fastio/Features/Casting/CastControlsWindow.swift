import SwiftUI

struct CastControlsWindow: View {
    @ObservedObject private var cast = CastController.shared
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var auth = AuthStore.shared
    @State private var seekDraft: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Cast to TV", systemImage: "tv").font(FFont.section.weight(.bold))
            if let device = cast.active {
                Text(device.name).font(FFont.body.weight(.semibold))
                Text(cast.title ?? "").font(FFont.body)
                Text(stateLabel).font(FFont.caption).foregroundStyle(Theme.ink2)
                if cast.remote.duration > 0 {
                    Slider(value: Binding(get: { seekDraft ?? min(cast.remote.seconds, cast.remote.duration) },
                                          set: { seekDraft = $0 }), in: 0...cast.remote.duration) { editing in
                        if !editing, let seconds = seekDraft {
                            seekDraft = nil
                            Task { await cast.control(.seek(seconds)) }
                        }
                    }.disabled(cast.busy || cast.waitingForPlayback || !cast.remote.playing).accessibilityLabel("Seek on TV")
                }
                HStack {
                    Button(cast.remote.paused == true ? "Resume" : "Pause") {
                        Task { await cast.control(cast.remote.paused == true ? .play : .pause) }
                    }.disabled(cast.busy || cast.waitingForPlayback || !(cast.remote.playing || cast.remote.paused == true))
                    Button("Stop casting") { Task { await cast.control(.stop) } }.disabled(cast.busy)
                    Button("Refresh status") { Task { await cast.reconnect() } }.disabled(cast.busy)
                }
                if cast.message != nil {
                    Button("Disconnect controls") { cast.detach() }.disabled(cast.busy)
                }
            } else if let media = cast.pending {
                Text(media.title).font(FFont.body.weight(.semibold))
                Text("Choose a Chromecast to play this source using Stremio Service on this Mac.")
                    .font(FFont.caption).foregroundStyle(Theme.ink2)
                ForEach(cast.receivers) { device in
                    Button { Task { await cast.start(device) } } label: {
                        Label(device.name, systemImage: "tv")
                    }.disabled(cast.busy)
                }
                Button("Refresh devices") { Task { await cast.refreshDevices() } }.disabled(cast.busy)
            } else {
                Text("Open a title’s Sources menu and choose Cast to TV on a direct HTTP stream.")
                    .font(FFont.body).foregroundStyle(Theme.ink2)
            }
            if cast.busy { ProgressView().controlSize(.small) }
            if let message = cast.message { Text(message).font(FFont.caption).foregroundStyle(Theme.ink2) }
        }
        .padding(24)
        .frame(minWidth: 420, maxWidth: .infinity, minHeight: 240, alignment: .topLeading)
        .foregroundStyle(Theme.ink)
        .background(Theme.canvas)
        .preferredColorScheme(.dark)
        .task(id: cast.pending) { if !SnapshotHarness.isActive { await cast.refreshDevices() } }
        .onChange(of: auth.state.userId) { _, _ in cast.profileChanged(); seekDraft = nil }
        .onChange(of: settings.activeProfileID) { _, _ in cast.profileChanged(); seekDraft = nil }
    }

    private var stateLabel: String {
        if cast.waitingForPlayback { return "Waiting for playback on TV" }
        switch cast.remote.state {
        case 1: return "Opening on TV"
        case 2: return "Buffering on TV"
        case 3: return "Playing on TV"
        case 4: return "Paused on TV"
        default: return "Waiting for receiver status"
        }
    }
}
