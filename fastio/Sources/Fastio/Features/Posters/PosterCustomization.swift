import CoreGraphics
import Foundation

// MARK: - Poster customization
//
// Port of `PosterCustomizationSettingsPage.kt` / the poster slice of
// `settings/PosterCustomizationRepository.kt`. One profile-scoped document
// drives every poster card (Home, Search, Library, Details rails), so a change
// here is visible everywhere a title is shown.

enum PosterShape: String, Codable, CaseIterable, Identifiable, Sendable {
    case poster = "Poster"
    case square = "Square"
    case landscape = "Landscape"
    case circle = "Circle"

    var id: String { rawValue }

    /// Width ÷ height, matching `HomePosterCard`'s existing 0.675 base.
    var aspect: CGFloat {
        switch self {
        case .poster: return 0.675
        case .square: return 1
        case .landscape: return 16 / 9
        case .circle: return 1
        }
    }
}

enum PosterLabelMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case always = "Always"
    case hover = "On hover"
    case never = "Never"

    var id: String { rawValue }
}

enum PosterBadgeSource: String, Codable, CaseIterable, Identifiable, Sendable {
    case none = "None"
    case rating = "Rating"
    case year = "Year"
    case ratingAndYear = "Rating + year"

    var id: String { rawValue }
}

enum PosterArtSource: String, Codable, CaseIterable, Identifiable, Sendable {
    case tmdb = "Default (TMDB)"
    case pictorium = "Pictorium"

    var id: String { rawValue }
}

struct PosterHoverPreferences: Codable, Hashable, Sendable {
    var enabled = true
    var delaySeconds = 2.0
    var trailers = false
    var sound = false
    var startSeconds = 0.0

    var delay: Double {
        guard delaySeconds.isFinite else { return 2 }
        return min(5, max(0.5, (delaySeconds * 2).rounded() / 2))
    }

    var start: Int {
        guard startSeconds.isFinite else { return 0 }
        return Int(min(5, max(0, startSeconds.rounded())))
    }
}

enum CatalogArtworkMode: String, Codable, CaseIterable {
    case always = "Always", hover = "On hover or focus", off = "Off"

    func permits(highlighted: Bool) -> Bool { self == .always || (self == .hover && highlighted) }
}

enum CardDepthSurface: String, Codable, CaseIterable {
    case posters = "Posters", resume = "Continue Watching", episodes = "Episodes", cast = "Cast", trailers = "Trailers"
}

struct CardDepthStyle: Codable, Hashable, Sendable {
    var enabled = false
    var edge: Double = 28
    var sheen: Double = 10
    var coverage: Double = 0
    var surfaces = Set(CardDepthSurface.allCases)

    func applies(_ surface: CardDepthSurface) -> Bool { enabled && surfaces.contains(surface) }
    var edgeAlpha: Double { min(1, max(0, edge / 100)) }
    var bottomAlpha: Double { edgeAlpha * min(1, max(0, coverage / 100)) }
    var midAlpha: Double { edgeAlpha * 0.33 + bottomAlpha * 0.67 }
    var sheenAlpha: Double { min(1, max(0, sheen / 100)) }
}

struct PosterCustomization: Codable, Hashable, Sendable {
    var shape: PosterShape = .poster
    var labels: PosterLabelMode = .always
    var badgeSource: PosterBadgeSource = .none
    var cardWidth: Double = 126
    // Optional storage lets pre-Desktop profiles keep their poster choices.
    var desktopRadius: Double?
    var preferLandscapeClearlogo: Bool?
    var displayLibraryBadge: Bool?
    var desktopCornerRadius: CGFloat {
        get { min(16, max(0, desktopRadius ?? 12)) }
        set { desktopRadius = newValue.isFinite ? min(16, max(0, newValue)) : 12 }
    }
    var alwaysShowLandscapeClearlogo: Bool {
        get { preferLandscapeClearlogo ?? false }
        set { preferLandscapeClearlogo = newValue }
    }
    var showLibraryBadge: Bool {
        get { displayLibraryBadge ?? true }
        set { displayLibraryBadge = newValue }
    }
    var showBorder: Bool = true
    var showShadow: Bool = true
    var hoverScale: Bool = true
    /// Optional so documents saved before v2 still decode.
    var animatedArtwork: CatalogArtworkMode?
    var cardDepth: CardDepthStyle?
    var depth: CardDepthStyle { cardDepth ?? .init() }
    var templateRevision: UUID?
    var templateSurfaces: Set<CustomPosterSurface>?
    func usesTemplate(on surface: CustomPosterSurface) -> Bool {
        templateRevision != nil && (templateSurfaces?.contains(surface) ?? true)
    }
    var hoverPreview: PosterHoverPreferences?
    var previews: PosterHoverPreferences { hoverPreview ?? .init() }
    var posterArt: PosterArtSource?
    var pictoriumURL: String?

    var width: CGFloat { CGFloat(cardWidth) }
    var artSource: PosterArtSource { posterArt ?? .tmdb }
    var pictoriumInstance: String {
        let trimmed = (pictoriumURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "https://pictorium.elfhosted.com" : trimmed
    }
}

extension Settings {
    var posters: PosterCustomization {
        get { activeProfileData.posters ?? PosterCustomization() }
        set {
            guard let profileID = activeProfileID else { return }
            var profile = activeProfileData
            profile.posters = newValue
            perProfile[profileID.uuidString] = profile
        }
    }
}
