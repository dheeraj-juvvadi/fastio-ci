import Foundation

enum ImageURLSizer {
    private static let tmdbPosterWidths = [92, 154, 185, 342, 500, 780, 1280]
    private static let tmdbBackdropWidths = [300, 780, 1280]
    private static let metahubSizes = ["small", "medium", "large"]

    static func rewrite(url: URL, pixelWidth: CGFloat) -> URL {
        guard let host = url.host?.lowercased() else { return url }
        let target = max(1, Int(pixelWidth.rounded(.up)))
        switch host {
        case "image.tmdb.org":
            return tmdbRewrite(url, target: target)
        case "images.metahub.space":
            return metahubRewrite(url, target: target)
        default:
            return url
        }
    }

    private static func tmdbRewrite(_ url: URL, target: Int) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        var parts = components.path.split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        guard parts.count >= 5, parts[1] == "t", parts[2] == "p" else { return url }

        let current = parts[3]
        let isWidth = current == "original"
            || (current.hasPrefix("w") && Int(current.dropFirst()) != nil)
        guard isWidth else { return url }

        let ladder = current == "w300" ? tmdbBackdropWidths : tmdbPosterWidths
        let chosen = ladder.first(where: { $0 >= target }).map { "w\($0)" } ?? "original"
        parts[3] = chosen
        components.path = parts.joined(separator: "/")
        return components.url ?? url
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
