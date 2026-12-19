import Foundation

enum ImageURLSizer {
    private static let tmdbPosterWidths = [92, 154, 185, 342, 500, 780, 1280]
    private static let tmdbBackdropWidths = [300, 780, 1280]
    private static let metahubSizes = ["small", "medium", "large"]

    static func rewrite(url: URL, pixelWidth: CGFloat) -> URL {
        guard let host = url.host?.lowercased() else { return url }
        guard pixelWidth.isFinite else { return url }
        let target = Int(min(4096, max(1, pixelWidth.rounded(.up))))
        switch host {
        case "image.tmdb.org":
            return tmdbRewrite(url, target: target)
        case "images.metahub.space":
            return metahubRewrite(url, target: target)
        default:
            return url
        }
    }

    /// The only interchangeable identifiers are public CDN files. Checking
    /// the literal URL avoids treating a decoded slash, a parameter, a port,
    /// or another authority as part of the public namespace.
    private static let publicPrefix = "https://image.tmdb.org/t/p/"
    private static let widthTiers = Array(Set(tmdbPosterWidths + tmdbBackdropWidths)).sorted()
    private static let tiers = widthTiers.map { "w\($0)" } + ["h632", "original"]

    private static func publicAsset(_ url: URL) -> (tier: String, file: String)? {
        let value = url.absoluteString
        guard value.hasPrefix(publicPrefix), value.utf8.count <= 300 else { return nil }
        let parts = value.dropFirst(publicPrefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, tiers.contains(String(parts[0])) else { return nil }
        let file = parts[1]
        let components = file.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 2, !components[0].isEmpty,
              ["jpg", "jpeg", "png", "webp", "gif"].contains(components[1].lowercased()),
              components[0].utf8.allSatisfy({ byte in
                  (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45 || byte == 95
              }) else { return nil }
        return (String(parts[0]), String(file))
    }

    static func isPublicTMDBAsset(_ url: URL) -> Bool { publicAsset(url) != nil }

    private static func tmdbRewrite(_ url: URL, target: Int) -> URL {
        guard let asset = publicAsset(url), asset.tier != "h632" else { return url }
        let ladder = asset.tier == "w300" ? tmdbBackdropWidths : tmdbPosterWidths
        let chosen = ladder.first(where: { $0 >= target }).map { "w\($0)" } ?? "original"
        return URL(string: publicPrefix + chosen + "/" + asset.file) ?? url
    }

    /// Disk probes only. The caller reads the exact URL first. Prefer the
    /// smallest sufficient width, then original, then larger-to-smaller
    /// thumbnails. h632 is TMDB's portrait height, not a width.
    static func localTMDBAlternates(for url: URL, pixelWidth: CGFloat) -> [URL] {
        guard let asset = publicAsset(url), pixelWidth.isFinite else { return [] }
        let sufficient = widthTiers.filter { CGFloat($0) >= pixelWidth }.map { "w\($0)" }
        let smaller = widthTiers.reversed().filter { CGFloat($0) < pixelWidth }.map { "w\($0)" }
        let ordered = sufficient + ["original", "h632"] + smaller
        return ordered.filter { $0 != asset.tier }.compactMap { URL(string: publicPrefix + $0 + "/" + asset.file) }
    }

    private static func metahubRewrite(_ url: URL, target: Int) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        var parts = components.path.split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        guard parts.count >= 4, metahubSizes.contains(parts[2]) else { return url }

        let size: String
        switch parts[1] {
        case "poster":
            size = target <= 200 ? "small" : target <= 400 ? "medium" : "large"
        case "background":
            size = target <= 800 ? "small" : target <= 1600 ? "medium" : "large"
        default:
            return url
        }
        parts[2] = size
        components.path = parts.joined(separator: "/")
        return components.url ?? url
    }

    #if DEBUG
    static func selfTest() {
        assert(
            rewrite(
                url: URL(string: "https://image.tmdb.org/t/p/original/poster.jpg")!,
                pixelWidth: 300
            ).absoluteString == "https://image.tmdb.org/t/p/w342/poster.jpg"
        )
        assert(
            rewrite(
                url: URL(string: "https://image.tmdb.org/t/p/w500/poster.jpg")!,
                pixelWidth: 100
            ).absoluteString == "https://image.tmdb.org/t/p/w154/poster.jpg"
        )
        assert(
            rewrite(
                url: URL(string: "https://images.metahub.space/poster/large/tt1/img")!,
                pixelWidth: 180
            ).absoluteString == "https://images.metahub.space/poster/small/tt1/img"
        )
        assert(
            rewrite(
                url: URL(string: "https://images.metahub.space/background/large/tt1/img")!,
                pixelWidth: 1200
            ).absoluteString == "https://images.metahub.space/background/medium/tt1/img"
        )
        let unknown = URL(string: "https://example.com/poster/large/img.jpg")!
        assert(rewrite(url: unknown, pixelWidth: 300) == unknown)
    }
    #endif
}
