import CoreGraphics
import FastioRecs
import Foundation
import ImageIO

/// Resolves only already-cached bytes. An artwork URL is an opaque key here,
/// never a request or a path to open. The image pipeline uses the same digest.
public struct RecsArtworkCache: RecommendationArtwork {
    enum Check: Sendable { case present, image, transparentSubject }
    private let check: @Sendable (String, Check) -> Bool

    public init(directory: URL) {
        check = { key, mode in
            let file = directory.appendingPathComponent(RecsPage.artworkCacheKey(key))
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, (1...2_000_000).contains(size) else { return false }
            if mode == .present { return true }
            return Self.decodes(file, transparent: mode == .transparentSubject)
        }
    }

    init(check: @escaping @Sendable (String, Check) -> Bool) { self.check = check }

    public func hasPoster(for title: Title, metadata: RecsSpotlightMetadata?) -> Bool {
        let local = metadata?.id == title.id ? metadata : nil
        return !title.name.isEmpty && resolve([local?.poster, title.poster], as: .poster) != nil
    }

    public func hasSpotlight(_ subject: Page.Spotlight, for title: Title, metadata: RecsSpotlightMetadata?,
                             now: Date) -> Bool {
        spotlight(subject, title: title, metadata: metadata, now: now) != nil
    }

    /// The two additional rails spend no network budget, including when a
    /// different resolution of the same poster is already cached.
    public func eraCard(_ title: Title, era: TastePeriod, lane: Lane?, propensity: Double?,
                        metadata: RecsSpotlightMetadata? = nil) -> RecsPage.Card? {
        let local = metadata?.id == title.id ? metadata : nil
        guard !title.name.isEmpty, let poster = resolve([local?.poster, title.poster], as: .poster) else { return nil }
        return RecsPage.Card(id: title.id, name: title.name, poster: poster,
            backdrop: nil, lane: lane, propensity: propensity, era: era)
    }

    public func spotlight(_ subject: Page.Spotlight, title: Title, metadata: RecsSpotlightMetadata? = nil,
                          lane: Lane? = nil, propensity: Double? = nil, era: TastePeriod? = nil,
                          now: Date = .now) -> RecsPage.Card? {
        guard subject.title == title.id, era != .nostalgia, lane != .event else { return nil }
        let local = metadata?.id == title.id ? metadata : nil
        let episode = subject.episode
        switch subject.template {
        case "anime-of-the-week":
            guard title.anime, episode == nil else { return nil }
        case "film-title-art", "big-screen-night", "new-in-language", "coming-soon":
            guard title.id.kind == .movie, !title.anime, episode == nil else { return nil }
        case "new-episode":
            guard title.id.kind == .tv, episode?.isRecent(at: now) == true else { return nil }
        default: return nil
        }
        guard let poster = resolve([local?.poster, title.poster], as: .poster),
              let backdrop = resolve([episode?.still, local?.backdrop, title.backdrop],
                                     as: .backdrop, excluding: [poster]) else { return nil }
        let logo = resolve([local?.logo, title.logo], as: .logo, excluding: [poster, backdrop])
        let cutout = subject.template == "anime-of-the-week"
            ? resolve([local?.cutout], as: .cutout, excluding: [poster, backdrop, logo].compactMap { $0 }) : nil
        let card = RecsPage.Card(id: title.id, name: title.name, poster: poster, backdrop: backdrop,
            lane: lane, propensity: propensity, template: subject.template, logo: logo, cutout: cutout,
            season: episode?.season, episode: episode?.episode, episodeID: Self.episodeIdentifier(episode?.id),
            episodeRelease: episode?.released, era: era)
        return card.spotlightStyle == nil ? nil : card
    }

    public func premium(_ pick: Page.PremiumPick, title: Title, metadata: RecsSpotlightMetadata? = nil,
                        now: Date = .now) -> RecsPage.Card? {
        guard pick.title == title.id, title.id.kind == .movie, title.id.tmdb > 0, !title.name.isEmpty,
              pick.until > now else { return nil }
        let local = metadata?.id == title.id ? metadata : nil
        guard let poster = resolve([local?.poster, title.poster], as: .poster) else { return nil }
        return RecsPage.Card(id: title.id, name: title.name, poster: poster,
            backdrop: resolve([local?.backdrop, title.backdrop], as: .backdrop, excluding: [poster]),
            template: "premium-home", premiumUntil: pick.until)
    }

    private enum Role {
        case poster, backdrop, logo, cutout

        var sizes: [String] {
            switch self {
            case .poster: ["w342", "w500", "w780", "w185", "original", "w1280", "w154", "w92"]
            case .backdrop: ["w780", "w1280", "original", "w500", "w300"]
            case .logo: ["w300", "w780", "w500", "w342", "original"]
            case .cutout: []
            }
        }

        var metahub: String? {
            switch self {
            case .poster: "poster"
            case .backdrop: "background"
            case .logo: "logo"
            case .cutout: nil
            }
        }
    }

    private static func episodeIdentifier(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= 160,
              value.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || [45, 46, 58, 95].contains($0) }) else { return nil }
        return value
    }

    private static func tmdbFile(_ value: String) -> String? {
        guard let parts = URLComponents(string: value),
              parts.query == nil, parts.fragment == nil, parts.user == nil, parts.password == nil else { return nil }
        let components = parts.path.split(separator: "/")
        let relative = parts.scheme == nil && parts.host == nil && value.hasPrefix("/") && components.count == 1
        let absolute = parts.scheme == "https" && parts.host == "image.tmdb.org" &&
            components.count == 4 && components[0] == "t" && components[1] == "p"
        guard relative || absolute, let file = components.last, file != ".", file != "..",
              file.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || [45, 46, 95].contains($0) }) else { return nil }
        return String(file)
    }

    /// Home requests a display-sized image. A catalogue can advertise a
    /// different size of the same file. Match only the exact public format.
    private static func metahubFile(_ key: String) -> (role: String, imdb: String)? {
        let base = "https://images.metahub.space/"
        guard key.utf8.count <= 160, key.hasPrefix(base) else { return nil }
        let parts = key.dropFirst(base.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, ["poster", "background", "logo"].contains(String(parts[0])),
              ["small", "medium", "large"].contains(String(parts[1])), parts[3] == "img",
              parts[2].hasPrefix("tt"), (3...64).contains(parts[2].utf8.count),
              parts[2].dropFirst(2).utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return (String(parts[0]), String(parts[2]))
    }

    private static func sameArtwork(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        if let left = metahubFile(a), let right = metahubFile(b) {
            return left.role == right.role && left.imdb == right.imdb
        }
        guard let file = tmdbFile(a) else { return false }
        return file == tmdbFile(b)
    }

    private static func validKey(_ key: String, allowFile: Bool = false) -> Bool {
        guard key.utf8.count <= 2_048, let parts = URLComponents(string: key), parts.url?.absoluteString == key,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              !parts.path.isEmpty else { return false }
        if allowFile && parts.scheme == "file" { return parts.host?.isEmpty != false }
        return parts.scheme == "https" && parts.host?.isEmpty == false
    }

    private func resolve(_ values: [String?], as role: Role, excluding: [String] = []) -> String? {
        var seen = Set<String>()
        let mode: Check = role == .cutout ? .transparentSubject : .image
        for value in values.compactMap({ $0 }) where !value.isEmpty && value.utf8.count <= 2_048 {
            var candidates = [value]
            if let file = Self.tmdbFile(value) {
                candidates += role.sizes.map { "https://image.tmdb.org/t/p/\($0)/\(file)" }
            } else if let file = Self.metahubFile(value) {
                guard file.role == role.metahub else { continue }
                candidates += ["medium", "large", "small"].map {
                    "https://images.metahub.space/\(file.role)/\($0)/\(file.imdb)/img"
                }
            }
            for candidate in candidates where seen.insert(candidate).inserted {
                guard Self.validKey(candidate, allowFile: role == .cutout),
                      !excluding.contains(where: { Self.sameArtwork(candidate, $0) }),
                      check(candidate, mode) else { continue }
                return candidate
            }
        }
        return nil
    }

    private static func decodes(_ file: URL, transparent: Bool) -> Bool {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return false }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 96
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return false }
        guard transparent else { return true }
        guard [.first, .last, .premultipliedFirst, .premultipliedLast].contains(image.alphaInfo) else { return false }
        // An alpha channel alone also accepts fully opaque PNGs. Inspect a
        // bounded thumbnail, requiring real background and visible subject.
        let width = image.width
        let height = image.height
        guard (1...96).contains(width), (1...96).contains(height) else { return false }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return rendered && hasSubjectAlpha(pixels)
    }

    static func hasSubjectAlpha(_ rgba: [UInt8]) -> Bool {
        let count = rgba.count / 4
        guard count > 0, rgba.count.isMultiple(of: 4) else { return false }
        var clear = 0
        var solid = 0
        for index in stride(from: 3, to: rgba.count, by: 4) {
            if rgba[index] <= 16 { clear += 1 }
            if rgba[index] >= 224 { solid += 1 }
        }
        return clear * 20 >= count && solid * 10 >= count
    }

    func prepare(_ page: RecsPage, now: Date) -> RecsPage? {
        guard page.version == RecsPage.currentVersion else { return nil }
        func present(_ value: String?, _ mode: Check = .present) -> String? {
            guard let value, Self.validKey(value, allowFile: mode == .transparentSubject),
                  check(value, mode) else { return nil }
            return value
        }
        func feature(_ card: RecsPage.Card) -> RecsPage.Card? {
            guard let poster = resolve([card.poster], as: .poster) else { return nil }
            let backdrop = resolve([card.backdrop], as: .backdrop, excluding: [poster])
            let excluded = [poster, backdrop].compactMap { $0 }
            let logo = resolve([card.logo], as: .logo, excluding: excluded)
            let cutout = card.template == "anime-of-the-week"
                ? resolve([card.cutout], as: .cutout, excluding: excluded + [logo].compactMap { $0 }) : nil
            return RecsPage.Card(id: card.id, name: card.name, poster: poster, backdrop: backdrop,
                lane: card.lane, propensity: card.propensity, template: card.template, logo: logo, cutout: cutout,
                season: card.season, episode: card.episode, episodeID: Self.episodeIdentifier(card.episodeID),
                episodeRelease: card.episodeRelease, era: card.era, premiumUntil: card.premiumUntil)
        }
        let rows = page.rows.compactMap { row -> RecsPage.Row? in
            let cards = row.cards.filter { present($0.poster) != nil }
            let minimum = row.id.hasSuffix(":top") ? Recommender.maximumRowTitles : Recommender.minimumRowTitles
            guard cards.count >= minimum else { return nil }
            return RecsPage.Row(id: row.id, label: row.label, cards: cards)
        }
        let spotlights = page.spotlights.compactMap { candidate -> RecsPage.Card? in
            guard let card = feature(candidate) else { return nil }
            if card.template == nil { return card } // Legacy v2 cards may still match Home's local metadata.
            guard card.spotlightStyle != nil, card.era != .nostalgia, card.lane != .event,
                  let poster = card.poster, let backdrop = card.backdrop, !Self.sameArtwork(poster, backdrop) else { return nil }
            if card.spotlightStyle == .newEpisode {
                guard let released = card.episodeRelease, (0.0...(14.0 * 86_400)).contains(now.timeIntervalSince(released)) else {
                    return nil
                }
            }
            return card
        }
        let premium = page.premium.flatMap { card -> RecsPage.Card? in
            guard card.template == "premium-home", card.id.kind == .movie, card.id.tmdb > 0, !card.name.isEmpty,
                  let expiry = card.premiumUntil, expiry > now else { return nil }
            return feature(card)
        }
        let prepared = RecsPage(hero: page.hero.flatMap(feature), rows: rows, spotlights: spotlights, premium: premium)
        return prepared.isEmpty ? nil : prepared
    }
}

extension RecsPage {
    /// Call on the host's existing off-main journal queue.
    public func cached(in imageDirectory: URL, now: Date = .now) -> RecsPage? {
        RecsArtworkCache(directory: imageDirectory).prepare(self, now: now)
    }
}
