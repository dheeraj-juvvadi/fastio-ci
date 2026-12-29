import Foundation

/// The desktop "Player interface" page of NuvioDesktop 0.1.44
/// (`PlaybackInterfaceSettings.kt`, `PlayerSettingsUiState`). Names follow
/// Nuvio's fields; defaults are Nuvio's desktop defaults. Android-only rows
/// (legacy layout, touch gestures) are left out.
///
/// The app stores these; the embedded player and its OSC apply them.
public struct PlayerInterfacePreferences: Codable, Hashable, Sendable {
    /// Nuvio `HoldToSpeedValueDialog` choices.
    public static let holdSpeeds: [Double] = [1.25, 1.5, 1.75, 2, 2.5, 3]
    public static let defaultHoldSpeed = 2.0

    /// "Show loading status": step-by-step progress while the player starts.
    public var showPlayerLoadingStatus = true
    /// "Pause overlay": details after 5 seconds paused.
    public var pauseOverlayEnabled = true
    /// "Content warnings": parental guidance when playback starts.
    public var showParentalGuide = true
    /// "Hold to speed": a long press boosts speed while held.
    public var holdToSpeedEnabled = true
    /// One of `holdSpeeds`.
    public var holdToSpeedValue = PlayerInterfacePreferences.defaultHoldSpeed
    /// "Show chapters" on the rail and in the player (Nuvio
    /// `androidExoChaptersEnabled`, on by default on desktop).
    public var chaptersEnabled = true
    /// "Show chapter title" above the rail. Only applies with chapters on.
    public var chapterTitleEnabled = true

    public init() {}

    /// The nearest offered speed, so a stored or typed value never leaves the list.
    public static func clampHoldSpeed(_ value: Double) -> Double {
        guard value.isFinite else { return defaultHoldSpeed }
        return holdSpeeds.min { abs($0 - value) < abs($1 - value) } ?? defaultHoldSpeed
    }

    /// Effective chapter title: Nuvio disables the row while chapters are off.
    public var showsChapterTitle: Bool { chaptersEnabled && chapterTitleEnabled }

    static func speedLabel(_ value: Double) -> String {
        var text = String(format: "%.2f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text + "×"
    }

    enum CodingKeys: String, CodingKey {
        case showPlayerLoadingStatus, pauseOverlayEnabled, showParentalGuide
        case holdToSpeedEnabled, holdToSpeedValue, chaptersEnabled, chapterTitleEnabled
    }

    /// Every key optional: a document saved before a field existed keeps the
    /// others, and a bad value falls back to its default alone.
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback
        }
        showPlayerLoadingStatus = value(.showPlayerLoadingStatus, showPlayerLoadingStatus)
        pauseOverlayEnabled = value(.pauseOverlayEnabled, pauseOverlayEnabled)
        showParentalGuide = value(.showParentalGuide, showParentalGuide)
        holdToSpeedEnabled = value(.holdToSpeedEnabled, holdToSpeedEnabled)
        holdToSpeedValue = Self.clampHoldSpeed(value(.holdToSpeedValue, holdToSpeedValue))
        chaptersEnabled = value(.chaptersEnabled, chaptersEnabled)
        chapterTitleEnabled = value(.chapterTitleEnabled, chapterTitleEnabled)
    }
}
