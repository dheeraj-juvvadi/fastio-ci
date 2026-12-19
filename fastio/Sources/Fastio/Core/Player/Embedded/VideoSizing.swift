import SwiftUI

enum VideoSizing: String, Codable, CaseIterable, Sendable {
    case fit = "Fit", fill = "Fill", zoom = "Zoom 125%", stretch = "Stretch"

    var playerProperties: [String: String] {
        ["keepaspect": self == .stretch ? "no" : "yes",
         "panscan": self == .fill ? "1" : "0",
         "video-zoom": self == .zoom ? "0.321928095" : "0",
         "video-unscaled": "no"]
    }
}

struct VideoSizingMenu: View {
    @ObservedObject private var playback = PlaybackStore.shared
    let choose: (VideoSizing) -> Void

    var body: some View {
        Picker("Video sizing", selection: Binding(get: { playback.settings.videoSizing }, set: choose)) {
            ForEach(VideoSizing.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.inline)
    }
}
