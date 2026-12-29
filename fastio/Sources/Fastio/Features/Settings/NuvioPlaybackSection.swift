// Desktop PlaybackSettingsModel.kt, GPL-3.0. Fastio adaptation, 2026-12-21.
// See fastio/Notices/NuvioDesktop.
import SwiftUI

enum NuvioPlaybackSection: String, CaseIterable, Identifiable {
    case player, streamSelection, upNext, skipSegments, interface, audio, subtitles, video, buffer, p2p
    var id: String { rawValue }

    var title: String {
        switch self {
        case .player: "Player"
        case .streamSelection: "Stream selection"
        case .upNext: "Up next"
        case .skipSegments: "Skip segments"
        case .interface: "Player interface"
        case .audio: "Audio"
        case .subtitles: "Subtitles"
        case .video: "Video"
        case .buffer: "Buffer and cache"
        case .p2p: "P2P streaming"
        }
    }

    var detail: String {
        switch self {
        case .player: "Default player and playback engine"
        case .streamSelection: "Choose streams automatically or reuse the last link"
        case .upNext: "Next episode autoplay and when to show the prompt"
        case .skipSegments: "Skip intros, recaps, and credits"
        case .interface: "Controls, overlays and keyboard shortcuts"
        case .audio: "Preferred languages and audio output"
        case .subtitles: "Languages, style, and rendering"
        case .video: "Decoding, video output, and HDR"
        case .buffer: "Memory, buffering, and disk cache"
        case .p2p: "Torrent playback, profile, and cache"
        }
    }

    var icon: String {
        switch self {
        case .player: "play.fill"
        case .streamSelection: "line.3.horizontal.decrease"
        case .upNext: "forward.end.fill"
        case .skipSegments: "forward.fill"
        case .interface: "rectangle.inset.filled"
        case .audio: "speaker.wave.2.fill"
        case .subtitles: "captions.bubble.fill"
        case .video: "video.fill"
        case .buffer: "memorychip"
        case .p2p: "arrow.up.arrow.down"
        }
    }
}

extension EnvironmentValues {
    @Entry var nuvioPlaybackSection: NuvioPlaybackSection? = nil
}
