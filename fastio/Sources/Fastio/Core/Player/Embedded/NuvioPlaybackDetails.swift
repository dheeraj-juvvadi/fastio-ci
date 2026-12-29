import Foundation

/// Small presentation facts from the selection that launched this playback.
/// Retain neither the catalog's episode collection nor a resolved media link.
struct NuvioPlaybackDetails: Equatable, Sendable {
    private let id: String
    private let type: MediaType
    private let season: Int?
    private let number: Int?
    let title: String
    let episodeTitle: String?
    let releaseInfo: String?
    let overview: String?
    let background: URL?
    let logo: URL?
    let provider: String?

    init(item: MediaItem, episode: Video?, provider: String?) {
        id = item.id
        type = item.type
        season = episode?.season
        number = episode?.episode
        title = item.name
        episodeTitle = Self.label(episode?.title, limit: 320)
        releaseInfo = Self.safeSource(item.releaseInfo)
        overview = Self.label(episode?.overview, limit: 4_096) ?? Self.label(item.description, limit: 4_096)
        background = Self.artwork(item.background)
        logo = Self.artwork(item.logo)
        self.provider = Self.safeSource(provider)
    }

    func matches(_ identity: PlaybackIdentity) -> Bool {
        !id.isEmpty && identity.itemID == id && identity.mediaType == type &&
        identity.season == season && identity.episode == number
    }

    private static func label(_ candidate: String?, limit: Int) -> String? {
        guard let label = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty else { return nil }
        return String(label.prefix(limit))
    }

    static func safeSource(_ candidate: String?) -> String? {
        guard let text = label(candidate, limit: 180),
              !text.contains("://"), !text.lowercased().hasPrefix("magnet:"),
              !text.contains("?"), !text.contains("/"), !text.contains("\\"),
              !text.contains("="), !text.contains("@"),
              !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return text
    }

    private static func artwork(_ candidate: String?) -> URL? {
        guard let text = candidate, text.utf8.count <= 4_096, let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        return url
    }
}
