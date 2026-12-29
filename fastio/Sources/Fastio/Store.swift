import Foundation
import Combine
import CryptoKit
import Darwin
import Dispatch
#if canImport(AppKit)
import AppKit
#endif

// MARK: - fastio persistence
//
// One JSON document per app at ~/Library/Application Support/fastio/settings.json,
// written atomically. Shape:
//
//   AppData
//   ├─ schemaVersion
//   ├─ profiles: [Profile]            (max 6, optional PIN, avatar emoji + colour)
//   ├─ activeProfileID
//   └─ perProfile: [UUID: ProfileData]
//        ├─ addons:   [InstalledAddon]   (name, manifest URL, cached manifest, order, enabled)
//        ├─ debrid:   DebridSettings
//        └─ playback: PlaybackSettings
//
// Keys mirror the concepts Nuvio stores (profile-scoped keys like
// `debrid_torbox_api_key_<n>`, `debrid_preferred_resolver_provider_id_<n>`,
// `installed_addon_urls_<n>`, `addon_enabled_states_<n>`), but scoped per
// profile inside a single document instead of flat property files.

public enum StoreLocation {
    /// Tests point this at a temp folder; production leaves it nil.
    nonisolated(unsafe) static var overrideDirectory: URL?

    public static var directory: URL {
        if let overrideDirectory { return overrideDirectory }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("fastio", isDirectory: true)
    }

    public static var settingsFile: URL {
        directory.appendingPathComponent("settings.json")
    }

    /// Copy a file to `<name>.bak-<epoch>` before a caller mutates it. Used by
    /// the explicit "clear account data" path so settings remain recoverable.
    @discardableResult
    public static func backup(_ url: URL) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        let stamp = Int(Date().timeIntervalSince1970)
        let directory = url.deletingLastPathComponent()
        let base = url.lastPathComponent
        var target = directory.appendingPathComponent("\(base).bak-\(stamp)")
        var counter = 1
        while fm.fileExists(atPath: target.path) {
            target = directory.appendingPathComponent("\(base).bak-\(stamp)-\(counter)")
            counter += 1
        }
        do {
            try fm.copyItem(at: url, to: target)
            return target
        } catch {
            print("[fastio] could not back up \(base): \(error.localizedDescription)")
            return nil
        }
    }

    /// Data safety: never unlink user state. Move it to `<name>.bak-<epoch>`
    /// (adding a numeric suffix on a same-second collision) and return where it
    /// went. Callers use this for cursors, device state and other local files.
    @discardableResult
    public static func moveAside(_ url: URL) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        let stamp = Int(Date().timeIntervalSince1970)
        let directory = url.deletingLastPathComponent()
        let base = url.lastPathComponent
        var target = directory.appendingPathComponent("\(base).bak-\(stamp)")
        var counter = 1
        while fm.fileExists(atPath: target.path) {
            target = directory.appendingPathComponent("\(base).bak-\(stamp)-\(counter)")
            counter += 1
        }
        do {
            try fm.moveItem(at: url, to: target)
            return target
        } catch {
            print("[fastio] could not archive \(base): \(error.localizedDescription)")
            return nil
        }
    }
}

public struct Profile: Codable, Identifiable, Hashable, Sendable {
    public static let maxProfiles = 6
    public static let emojiChoices = ["🍿", "🎬", "🌙", "🔥", "🚀", "🐙", "🦊", "🎧"]
    /// Source `PROFILE_COLORS`, verbatim and in order.
    public static let colorChoices = [
        "#1E88E5", "#E53935", "#43A047", "#FB8C00",
        "#8E24AA", "#00ACC1", "#F4511E", "#3949AB",
        "#C0CA33", "#D81B60", "#00897B", "#5E35B1",
        "#7CB342", "#039BE5", "#FFB300", "#6D4C41"
    ]

    public var id: UUID
    public var name: String
    public var avatarEmoji: String
    public var avatarColorHex: String
    /// "v1:<saltHex>:<sha256Hex>" — never plaintext. This is a profile gate,
    /// not a key-derivation scheme; a 4-digit PIN has little entropy by design.
    public var pinHash: String?
    public var createdAt: Date

    // MARK: Account linkage
    //
    // `profileIndex` is the server's 1-based `profile_index`. It is nil for a
    // profile created on this Mac and never overwritten for local-only rows.
    // The remaining fields mirror the account profile row; they are optional
    // with defaults so documents written before account sync keep decoding.
    public var profileIndex: Int?
    public var remoteOwnerID: String? = nil
    public var remoteOwnerBackend: String? = nil
    public var usesPrimaryAddons: Bool
    public var usesPrimaryPlugins: Bool
    public var avatarID: String?
    public var avatarURL: String?
    public var backgroundID: String?
    public var backgroundURL: String?
    public var pinEnabled: Bool
    public var pinLockedUntil: Date?

    public init(
        id: UUID = UUID(),
        name: String,
        avatarEmoji: String = "🍿",
        avatarColorHex: String = "#1E88E5",
        pin: String? = nil,
        createdAt: Date = Date(),
        profileIndex: Int? = nil,
        usesPrimaryAddons: Bool = false,
        usesPrimaryPlugins: Bool = false,
        avatarID: String? = nil,
        avatarURL: String? = nil,
        backgroundID: String? = nil,
        backgroundURL: String? = nil,
        pinEnabled: Bool? = nil,
        pinLockedUntil: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.avatarEmoji = avatarEmoji
        self.avatarColorHex = avatarColorHex
        let normalizedPIN = pin?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.pinHash = (normalizedPIN?.isEmpty == false) ? normalizedPIN.map(PINHasher.hash) : nil
        self.createdAt = createdAt
        self.profileIndex = profileIndex
        self.usesPrimaryAddons = usesPrimaryAddons
        self.usesPrimaryPlugins = usesPrimaryPlugins
        self.avatarID = avatarID
        self.avatarURL = avatarURL
        self.backgroundID = backgroundID
        self.backgroundURL = backgroundURL
        self.pinEnabled = pinEnabled ?? (self.pinHash != nil)
        self.pinLockedUntil = pinLockedUntil
    }

    enum CodingKeys: String, CodingKey {
        case remoteOwnerID, remoteOwnerBackend
        case id, name, avatarEmoji, avatarColorHex, pinHash, createdAt
        case profileIndex, usesPrimaryAddons, usesPrimaryPlugins
        case avatarID, avatarURL, backgroundID, backgroundURL
        case pinEnabled, pinLockedUntil
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        name = (try? c.decode(String.self, forKey: .name)) ?? "Profile"
        avatarEmoji = (try? c.decode(String.self, forKey: .avatarEmoji)) ?? "🍿"
        avatarColorHex = (try? c.decode(String.self, forKey: .avatarColorHex)) ?? "#1E88E5"
        pinHash = try? c.decodeIfPresent(String.self, forKey: .pinHash)
        createdAt = (try? c.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date()
        remoteOwnerID = try? c.decodeIfPresent(String.self, forKey: .remoteOwnerID)
        remoteOwnerBackend = try? c.decodeIfPresent(String.self, forKey: .remoteOwnerBackend)
        profileIndex = try? c.decodeIfPresent(Int.self, forKey: .profileIndex)
        usesPrimaryAddons = (try? c.decodeIfPresent(Bool.self, forKey: .usesPrimaryAddons)) ?? false
        usesPrimaryPlugins = (try? c.decodeIfPresent(Bool.self, forKey: .usesPrimaryPlugins)) ?? false
        avatarID = try? c.decodeIfPresent(String.self, forKey: .avatarID)
        avatarURL = try? c.decodeIfPresent(String.self, forKey: .avatarURL)
        backgroundID = try? c.decodeIfPresent(String.self, forKey: .backgroundID)
        backgroundURL = try? c.decodeIfPresent(String.self, forKey: .backgroundURL)
        pinEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .pinEnabled)) ?? (pinHash != nil)
        pinLockedUntil = try? c.decodeIfPresent(Date.self, forKey: .pinLockedUntil)
    }

    public var isLocked: Bool { pinHash != nil || (profileIndex != nil && pinEnabled) }

    public func verify(pin: String) -> Bool {
        guard let pinHash else { return !isLocked }
        return PINHasher.verify(pin: pin, stored: pinHash)
    }

    public mutating func setPIN(_ pin: String?) {
        let normalized = pin?.trimmingCharacters(in: .whitespacesAndNewlines)
        pinHash = (normalized?.isEmpty == false) ? normalized.map(PINHasher.hash) : nil
        pinEnabled = pinHash != nil
        pinLockedUntil = nil
    }
}

public enum PINHasher {
    public static func hash(pin: String) -> String {
        let salt = randomSaltHex()
        return "v1:\(salt):\(digestHex(salt: salt, pin: pin))"
    }

    public static func verify(pin: String, stored: String) -> Bool {
        let parts = stored.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "v1" else { return false }
        let salt = String(parts[1])
        let expected = String(parts[2])
        return digestHex(salt: salt, pin: pin) == expected
    }

    private static func digestHex(salt: String, pin: String) -> String {
        let digest = SHA256.hash(data: Data((salt + pin).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func randomSaltHex() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    }
}

public struct InstalledAddon: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var manifestURL: String
    public var manifest: AddonManifest?
    public var order: Int
    public var enabled: Bool
    /// Catalog ids the user enabled; nil means "all catalogs from this addon".
    public var catalogsEnabled: [String]?

    public init(
        id: UUID = UUID(),
        name: String,
        manifestURL: String,
        manifest: AddonManifest? = nil,
        order: Int = 0,
        enabled: Bool = true,
        catalogsEnabled: [String]? = nil
    ) {
        self.id = id
        self.name = name
        self.manifestURL = manifestURL
        self.manifest = manifest
        self.order = order
        self.enabled = enabled
        self.catalogsEnabled = catalogsEnabled
    }

    /// Read-through client for this addon. Constructed on demand; sessions
    /// are cheap and URLSession pools internally.
    public func makeClient() -> AddonClient? {
        AddonClient(urlString: manifestURL)
    }

    /// The capability query the UI needs: does this addon serve resource X?
    public func serves(_ resource: String, type: String? = nil) -> Bool {
        guard enabled else { return false }
        return manifest?.supports(resource: resource, type: type) ?? false
    }

    public var catalogIDs: [String] {
        (manifest?.catalogs ?? []).map { "\($0.type)/\($0.id)" }
    }

    public func isCatalogEnabled(_ catalog: AddonCatalog) -> Bool {
        guard let catalogsEnabled else { return true }
        return catalogsEnabled.contains("\(catalog.type)/\(catalog.id)")
    }
}

// MARK: - Playback settings

public enum SubtitleAlignment: String, Codable, Sendable, CaseIterable {
    case center, left, right
}

/// Mirrors Nuvio's subtitle styling surface (size, background + opacity, text
/// colour, outline, alignment, offsets, spacing, timing offset).
public struct SubtitleStyle: Codable, Hashable, Sendable {
    public var fontSize: Int              // percent of renderer default
    public var backgroundEnabled: Bool
    public var backgroundOpacity: Double  // 0...1
    public var textColorHex: String
    public var outlineEnabled: Bool
    public var outlineColorHex: String
    public var outlineWidth: Double
    public var alignment: SubtitleAlignment
    public var bottomOffset: Double
    public var letterSpacing: Double
    public var lineHeight: Double
    public var delaySeconds: Double
    /// Nuvio 0.1.39 drop shadow (`shadowEnabled`, `shadowOpacity` %, `shadowSize`).
    public var shadowEnabled = false
    public var shadowOpacity = 75
    public var shadowSize = 2
    /// Nuvio 0.1.40 opt-in: apply this style to ASS/SSA subtitles too.
    public var customizeASS = false

    public init(
        fontSize: Int = 100,
        backgroundEnabled: Bool = true,
        backgroundOpacity: Double = 0.6,
        textColorHex: String = "#FFFFFF",
        outlineEnabled: Bool = true,
        outlineColorHex: String = "#000000",
        outlineWidth: Double = 1.5,
        alignment: SubtitleAlignment = .center,
        bottomOffset: Double = 0,
        letterSpacing: Double = 0,
        lineHeight: Double = 1.0,
        delaySeconds: Double = 0
    ) {
        self.fontSize = fontSize
        self.backgroundEnabled = backgroundEnabled
        self.backgroundOpacity = backgroundOpacity
        self.textColorHex = textColorHex
        self.outlineEnabled = outlineEnabled
        self.outlineColorHex = outlineColorHex
        self.outlineWidth = outlineWidth
        self.alignment = alignment
        self.bottomOffset = bottomOffset
        self.letterSpacing = letterSpacing
        self.lineHeight = lineHeight
        self.delaySeconds = delaySeconds
    }
}

extension SubtitleStyle {
    /// Every key is optional so styles saved before a field existed keep their
    /// other values instead of resetting the whole style.
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback
        }
        fontSize = value(.fontSize, fontSize)
        backgroundEnabled = value(.backgroundEnabled, backgroundEnabled)
        backgroundOpacity = value(.backgroundOpacity, backgroundOpacity)
        textColorHex = value(.textColorHex, textColorHex)
        outlineEnabled = value(.outlineEnabled, outlineEnabled)
        outlineColorHex = value(.outlineColorHex, outlineColorHex)
        outlineWidth = value(.outlineWidth, outlineWidth)
        alignment = value(.alignment, alignment)
        bottomOffset = value(.bottomOffset, bottomOffset)
        letterSpacing = value(.letterSpacing, letterSpacing)
        lineHeight = value(.lineHeight, lineHeight)
        delaySeconds = value(.delaySeconds, delaySeconds)
        shadowEnabled = value(.shadowEnabled, shadowEnabled)
        shadowOpacity = min(100, max(0, value(.shadowOpacity, shadowOpacity)))
        shadowSize = min(8, max(1, value(.shadowSize, shadowSize)))
        customizeASS = value(.customizeASS, customizeASS)
    }
}

public struct PlaybackSettings: Codable, Hashable, Sendable {
    var desktopOptions = NuvioPlaybackOptions()
    var torrent = TorrentPreferences()
    var trackPreferences = PlaybackTrackPreferences()
    var playerShortcuts = PlayerShortcuts()
    var videoSizing = VideoSizing.fit
    public enum BufferingProfile: String, Codable, Sendable, CaseIterable {
        case low, balanced, high

        /// Cache budget in MB; `balanced` matches Nuvio's `cacheLimit=1024`.
        public var cacheMB: Int {
            switch self {
            case .low: return 256
            case .balanced: return 1024
            case .high: return 4096
            }
        }

        public var label: String {
            switch self {
            case .low: return "Low (256 MB)"
            case .balanced: return "Balanced (1 GB)"
            case .high: return "High (4 GB)"
            }
        }
    }

    public var preferQuality: String          // "auto" or "2160p"/"1080p"/...
    public var bufferingProfile: BufferingProfile
    public var autoplayNextEpisode: Bool
    public var alwaysResume: Bool
    public var pauseOnLockOrDisplaySleep = false
    public var theaterMode = false
    public var preferredSubtitleLanguage: String
    public var preferredAudioLanguage: String
    /// Secondary fallbacks (`secondary_preferred_*_language`); empty = none.
    public var secondaryPreferredSubtitleLanguage: String
    public var secondaryPreferredAudioLanguage: String
    public var subtitleStyle: SubtitleStyle
    /// Existing profiles inherit their saved style until the first ASS edit.
    public var assSubtitleStyle: SubtitleStyle?
    var effectiveASSStyle: SubtitleStyle { assSubtitleStyle ?? subtitleStyle }

    // MARK: Buffering / caching knobs (wired into the nvp player environment)
    //
    // These mirror the source's buffer + VOD cache surface but map onto the
    // real knobs the Rust player exposes (`NVP_CACHE_*`, `NVP_HOT_MB`,
    // `NVP_COLD_MB`, `NVP_AHEAD_MB`, `NVP_VD_THREADS`, `NVP_CONNS`).

    /// Seconds of video kept buffered ahead of the playhead (`NVP_CACHE_SECS`).
    public var cacheSeconds: Int
    /// Keep the cache on disk instead of RAM (`NVP_CACHE_ON_DISK`).
    public var cacheOnDisk: Bool
    /// Custom cache directory; empty means the player default (`NVP_CACHE_DIR`).
    public var cacheDirectory: String
    /// Read-ahead window in MB (`NVP_AHEAD_MB`).
    public var readAheadMB: Int
    /// Parallel origin connections (`NVP_CONNS`); 0 keeps the player default.
    public var connectionCount: Int
    /// Hard connection ceiling (`NVP_CONNS_MAX`).
    public var maxConnections: Int
    /// Fetch chunk size in MB (`NVP_CHUNK_MB`).
    public var chunkMB: Int
    /// Software-decode thread cap (`NVP_VD_THREADS`); 0 keeps the default.
    public var decodeThreads: Int
    /// VOD disk cache toggle and its budget (`NVP_COLD_MB`).
    public var vodCacheEnabled: Bool
    public var vodCacheSizeMB: Int
    /// Source `bufferEngineEnabled` / `useCachedStreams` equivalents.
    public var bufferEngineEnabled: Bool

    // MARK: Source playback toggles

    /// Master switch for segment skipping (`auto_skip_segments`).
    public var skipSegmentsEnabled: Bool
    /// `skip_intro_enabled` — intro/outro/recap skipping.
    public var skipIntroEnabled: Bool
    public var skipRecap: Bool
    public var skipOutro: Bool
    /// `anime_skip_enabled`.
    public var animeSkipEnabled: Bool
    /// `preload_next_episode_sources`.
    public var upNext = UpNextPreferences()
    /// Nuvio's desktop "Player interface" page; the player applies it.
    public var playerInterface = PlayerInterfacePreferences()
    public var preloadNextEpisodeSources: Bool
    /// `stream_reuse_last_link_enabled` + cache duration.
    public var reuseLastLink: Bool
    public var lastLinkCacheHours: Int
    /// `stream_auto_play_timeout_seconds`.
    public var streamAutoPlayTimeoutSeconds: Int
    /// External player preference (`external_player_enabled`).
    public var externalPlayerEnabled: Bool
    /// Play inside the app's own libmpv window (one app / one Dock icon).
    public var embeddedPlayerEnabled: Bool
    /// `show_loading_overlay`.
    public var showLoadingOverlay: Bool
    /// `subtitle_show_preferred_only`.
    public var showPreferredSubtitlesOnly: Bool
    /// `stream_auto_play_enabled` — pick a stream automatically when ready.
    public var autoPlayStreams: Bool

    public init(
        preferQuality: String = "auto",
        bufferingProfile: BufferingProfile = .balanced,
        autoplayNextEpisode: Bool = true,
        alwaysResume: Bool = true,
        preferredSubtitleLanguage: String = "en",
        preferredAudioLanguage: String = "en",
        secondaryPreferredSubtitleLanguage: String = "",
        secondaryPreferredAudioLanguage: String = "",
        subtitleStyle: SubtitleStyle = SubtitleStyle(),
        cacheSeconds: Int = 90,
        cacheOnDisk: Bool = false,
        cacheDirectory: String = "",
        readAheadMB: Int = 1024,
        connectionCount: Int = 12,
        maxConnections: Int = 24,
        chunkMB: Int = 16,
        decodeThreads: Int = 0,
        vodCacheEnabled: Bool = true,
        vodCacheSizeMB: Int = 4096,
        bufferEngineEnabled: Bool = true,
        skipSegmentsEnabled: Bool = true,
        skipIntroEnabled: Bool = true,
        skipRecap: Bool = true,
        skipOutro: Bool = true,
        animeSkipEnabled: Bool = false,
        preloadNextEpisodeSources: Bool = true,
        reuseLastLink: Bool = true,
        lastLinkCacheHours: Int = 6,
        streamAutoPlayTimeoutSeconds: Int = 20,
        externalPlayerEnabled: Bool = false,
        embeddedPlayerEnabled: Bool = true,
        showLoadingOverlay: Bool = true,
        showPreferredSubtitlesOnly: Bool = false,
        autoPlayStreams: Bool = true
    ) {
        self.preferQuality = preferQuality
        self.bufferingProfile = bufferingProfile
        self.autoplayNextEpisode = autoplayNextEpisode
        self.alwaysResume = alwaysResume
        self.preferredSubtitleLanguage = preferredSubtitleLanguage
        self.preferredAudioLanguage = preferredAudioLanguage
        self.secondaryPreferredSubtitleLanguage = secondaryPreferredSubtitleLanguage
        self.secondaryPreferredAudioLanguage = secondaryPreferredAudioLanguage
        self.subtitleStyle = subtitleStyle
        self.cacheSeconds = cacheSeconds
        self.cacheOnDisk = cacheOnDisk
        self.cacheDirectory = cacheDirectory
        self.readAheadMB = readAheadMB
        self.connectionCount = connectionCount
        self.maxConnections = maxConnections
        self.chunkMB = chunkMB
        self.decodeThreads = decodeThreads
        self.vodCacheEnabled = vodCacheEnabled
        self.vodCacheSizeMB = vodCacheSizeMB
        self.bufferEngineEnabled = bufferEngineEnabled
        self.skipSegmentsEnabled = skipSegmentsEnabled
        self.skipIntroEnabled = skipIntroEnabled
        self.skipRecap = skipRecap
        self.skipOutro = skipOutro
        self.animeSkipEnabled = animeSkipEnabled
        self.preloadNextEpisodeSources = preloadNextEpisodeSources
        self.reuseLastLink = reuseLastLink
        self.lastLinkCacheHours = lastLinkCacheHours
        self.streamAutoPlayTimeoutSeconds = streamAutoPlayTimeoutSeconds
        self.externalPlayerEnabled = externalPlayerEnabled
        self.embeddedPlayerEnabled = embeddedPlayerEnabled
        self.showLoadingOverlay = showLoadingOverlay
        self.showPreferredSubtitlesOnly = showPreferredSubtitlesOnly
        self.autoPlayStreams = autoPlayStreams
    }

    enum CodingKeys: String, CodingKey {
        case desktopOptions
        case preferQuality, bufferingProfile, autoplayNextEpisode, alwaysResume
        case pauseOnLockOrDisplaySleep
        case theaterMode
        case preferredSubtitleLanguage, preferredAudioLanguage, subtitleStyle, assSubtitleStyle
        case secondaryPreferredSubtitleLanguage, secondaryPreferredAudioLanguage
        case cacheSeconds, cacheOnDisk, cacheDirectory, readAheadMB
        case connectionCount, maxConnections, chunkMB
        case decodeThreads, vodCacheEnabled, vodCacheSizeMB
        case bufferEngineEnabled
        case skipSegmentsEnabled, skipIntroEnabled, skipRecap, skipOutro, animeSkipEnabled
        case upNext, preloadNextEpisodeSources, reuseLastLink, lastLinkCacheHours
        case playerInterface
        case torrent, trackPreferences, videoSizing, playerShortcuts
        case streamAutoPlayTimeoutSeconds, externalPlayerEnabled, embeddedPlayerEnabled, showLoadingOverlay
        case showPreferredSubtitlesOnly, autoPlayStreams
    }

    /// Tolerant decode: documents written before the buffering knobs existed
    /// carry only the original keys and must keep loading.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        desktopOptions = (try? c.decode(NuvioPlaybackOptions.self, forKey: .desktopOptions)) ?? NuvioPlaybackOptions()
        videoSizing = (try? c.decode(VideoSizing.self, forKey: .videoSizing)) ?? .fit
        playerShortcuts = (try? c.decode(PlayerShortcuts.self, forKey: .playerShortcuts)) ?? PlayerShortcuts()
        trackPreferences = (try? c.decode(PlaybackTrackPreferences.self, forKey: .trackPreferences)) ?? PlaybackTrackPreferences()
        preferQuality = (try? c.decodeIfPresent(String.self, forKey: .preferQuality)) ?? "auto"
        bufferingProfile = (try? c.decodeIfPresent(BufferingProfile.self, forKey: .bufferingProfile)) ?? .balanced
        autoplayNextEpisode = (try? c.decodeIfPresent(Bool.self, forKey: .autoplayNextEpisode)) ?? true
        alwaysResume = (try? c.decodeIfPresent(Bool.self, forKey: .alwaysResume)) ?? true
        pauseOnLockOrDisplaySleep = (try? c.decode(Bool.self, forKey: .pauseOnLockOrDisplaySleep)) ?? false
        theaterMode = (try? c.decode(Bool.self, forKey: .theaterMode)) ?? false
        preferredSubtitleLanguage = (try? c.decodeIfPresent(String.self, forKey: .preferredSubtitleLanguage)) ?? "en"
        preferredAudioLanguage = (try? c.decodeIfPresent(String.self, forKey: .preferredAudioLanguage)) ?? "en"
        secondaryPreferredSubtitleLanguage = (try? c.decodeIfPresent(String.self, forKey: .secondaryPreferredSubtitleLanguage)) ?? ""
        secondaryPreferredAudioLanguage = (try? c.decodeIfPresent(String.self, forKey: .secondaryPreferredAudioLanguage)) ?? ""
        subtitleStyle = (try? c.decodeIfPresent(SubtitleStyle.self, forKey: .subtitleStyle)) ?? SubtitleStyle()
        assSubtitleStyle = try? c.decodeIfPresent(SubtitleStyle.self, forKey: .assSubtitleStyle)
        cacheSeconds = (try? c.decodeIfPresent(Int.self, forKey: .cacheSeconds)) ?? 90
        cacheOnDisk = (try? c.decodeIfPresent(Bool.self, forKey: .cacheOnDisk)) ?? false
        cacheDirectory = (try? c.decodeIfPresent(String.self, forKey: .cacheDirectory)) ?? ""
        readAheadMB = (try? c.decodeIfPresent(Int.self, forKey: .readAheadMB)) ?? 1024
        connectionCount = (try? c.decodeIfPresent(Int.self, forKey: .connectionCount)) ?? 12
        maxConnections = (try? c.decodeIfPresent(Int.self, forKey: .maxConnections)) ?? 24
        chunkMB = (try? c.decodeIfPresent(Int.self, forKey: .chunkMB)) ?? 16
        decodeThreads = (try? c.decodeIfPresent(Int.self, forKey: .decodeThreads)) ?? 0
        vodCacheEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .vodCacheEnabled)) ?? true
        vodCacheSizeMB = (try? c.decodeIfPresent(Int.self, forKey: .vodCacheSizeMB)) ?? 4096
        bufferEngineEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .bufferEngineEnabled)) ?? true
        skipSegmentsEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .skipSegmentsEnabled)) ?? true
        skipIntroEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .skipIntroEnabled)) ?? true
        skipRecap = (try? c.decodeIfPresent(Bool.self, forKey: .skipRecap)) ?? true
        skipOutro = (try? c.decodeIfPresent(Bool.self, forKey: .skipOutro)) ?? true
        animeSkipEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .animeSkipEnabled)) ?? false
        upNext = (try? c.decode(UpNextPreferences.self, forKey: .upNext)) ?? UpNextPreferences()
        playerInterface = (try? c.decodeIfPresent(PlayerInterfacePreferences.self, forKey: .playerInterface)) ?? PlayerInterfacePreferences()
        preloadNextEpisodeSources = (try? c.decodeIfPresent(Bool.self, forKey: .preloadNextEpisodeSources)) ?? true
        reuseLastLink = (try? c.decodeIfPresent(Bool.self, forKey: .reuseLastLink)) ?? true
        lastLinkCacheHours = (try? c.decodeIfPresent(Int.self, forKey: .lastLinkCacheHours)) ?? 6
        streamAutoPlayTimeoutSeconds = (try? c.decodeIfPresent(Int.self, forKey: .streamAutoPlayTimeoutSeconds)) ?? 20
        externalPlayerEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .externalPlayerEnabled)) ?? false
        torrent = (try? c.decodeIfPresent(TorrentPreferences.self, forKey: .torrent)) ?? TorrentPreferences()
        embeddedPlayerEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .embeddedPlayerEnabled)) ?? true
        showLoadingOverlay = (try? c.decodeIfPresent(Bool.self, forKey: .showLoadingOverlay)) ?? true
        showPreferredSubtitlesOnly = (try? c.decodeIfPresent(Bool.self, forKey: .showPreferredSubtitlesOnly)) ?? false
        autoPlayStreams = (try? c.decodeIfPresent(Bool.self, forKey: .autoPlayStreams)) ?? true
    }

    /// Effective cache budget in MB: the explicit profile wins unless the
    /// buffer engine is off, in which case the player's small default applies.
    public var effectiveCacheMB: Int {
        bufferEngineEnabled ? bufferingProfile.cacheMB : 256
    }
}

// MARK: - Debrid settings

public struct DebridSettings: Codable, Hashable, Sendable {
    /// Providers the source exposes. TorBox is the only one with a native
    /// client in this build; the rest are stored for the shared credential
    /// surface and resolve through `extraKeys`.
    public struct Provider: Identifiable, Hashable, Sendable {
        public let id: String
        public let displayName: String
        public init(id: String, displayName: String) {
            self.id = id
            self.displayName = displayName
        }
    }

    public static let providers: [Provider] = [
        Provider(id: "torbox", displayName: "TorBox"),
        Provider(id: "realdebrid", displayName: "Real-Debrid"),
        Provider(id: "premiumize", displayName: "Premiumize"),
        Provider(id: "alldebrid", displayName: "AllDebrid"),
        Provider(id: "debridlink", displayName: "Debrid-Link"),
        Provider(id: "offcloud", displayName: "Offcloud")
    ]

    public var enabled: Bool
    /// Resolver preference; mirrors `debrid_preferred_resolver_provider_id_<n>`.
    public var providerID: String
    /// Mirrors `debrid_torbox_api_key_<n>`; empty means unset.
    public var torboxAPIKey: String
    /// `useCachedStreams` from Nuvio's main settings object.
    public var useCachedStreams: Bool
    /// Slot for future providers (realdebrid_api_key, premiumize_api_key, ...).
    public var extraKeys: [String: String]
    /// Source `debrid_cloud_library_enabled`.
    public var cloudLibraryEnabled: Bool
    /// Source instant-playback preparation (`0` disables it).
    public var instantPlaybackLimit: Int
    /// Source `debrid_stream_max_results`.
    public var maxResults: Int

    public init(
        enabled: Bool = false,
        providerID: String = "torbox",
        torboxAPIKey: String = "",
        useCachedStreams: Bool = true,
        extraKeys: [String: String] = [:],
        cloudLibraryEnabled: Bool = false,
        instantPlaybackLimit: Int = 4,
        maxResults: Int = 20
    ) {
        self.enabled = enabled
        self.providerID = providerID
        self.torboxAPIKey = torboxAPIKey
        self.useCachedStreams = useCachedStreams
        self.extraKeys = extraKeys
        self.cloudLibraryEnabled = cloudLibraryEnabled
        self.instantPlaybackLimit = instantPlaybackLimit
        self.maxResults = maxResults
    }

    enum CodingKeys: String, CodingKey {
        case enabled, providerID, torboxAPIKey, useCachedStreams, extraKeys
        case cloudLibraryEnabled, instantPlaybackLimit, maxResults
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
        providerID = (try? c.decodeIfPresent(String.self, forKey: .providerID)) ?? "torbox"
        torboxAPIKey = (try? c.decodeIfPresent(String.self, forKey: .torboxAPIKey)) ?? ""
        useCachedStreams = (try? c.decodeIfPresent(Bool.self, forKey: .useCachedStreams)) ?? true
        extraKeys = (try? c.decodeIfPresent([String: String].self, forKey: .extraKeys)) ?? [:]
        cloudLibraryEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .cloudLibraryEnabled)) ?? false
        instantPlaybackLimit = (try? c.decodeIfPresent(Int.self, forKey: .instantPlaybackLimit)) ?? 4
        maxResults = (try? c.decodeIfPresent(Int.self, forKey: .maxResults)) ?? 20
    }

    public var hasCredentials: Bool { providerID == "torbox" && !apiKey(for: providerID).isEmpty }

    /// Empty string means "not set" for every provider.
    public func apiKey(for providerID: String) -> String {
        let value: String
        if providerID == "torbox" {
            value = torboxAPIKey
        } else {
            value = extraKeys["\(providerID)_api_key"] ?? ""
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public mutating func setAPIKey(_ key: String, for providerID: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if providerID == "torbox" {
            torboxAPIKey = trimmed
        } else if trimmed.isEmpty {
            extraKeys.removeValue(forKey: "\(providerID)_api_key")
        } else {
            extraKeys["\(providerID)_api_key"] = trimmed
        }
    }

    public var connectedProviders: [String] {
        torboxAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : ["torbox"]
    }
}

// MARK: - Appearance settings

/// App-wide appearance. Persisted at the document root (the source stores
/// theme/amoled/nav style outside the per-profile blobs as well).
public enum TitleDisplayMode: String, Codable, CaseIterable, Sendable {
    case logo, text

    func artwork(_ url: String?) -> String? {
        guard self == .logo, let url, !url.isEmpty else { return nil }
        return url
    }
}

public struct AppearanceSettings: Codable, Hashable, Sendable {
    /// Preserve the earlier Fastio controls and their wire format, independently
    /// of the Desktop presentation and its profile-specific accent.
    public var interfaceTheme: InterfaceTheme = .nuvio
    public var desktopNavigationLayout: DesktopNavigationLayout = .sidebar
    public var controllerNavigationSounds = true
    public var controllerInputEnabled = true
    var nuvio = NuvioPreferences()
    /// Runtime context only. The active profile is already stored in AppData.
    var appearanceProfileID: UUID?
    public var dockIcon: DockIconStyle = .standard
    public var customAccentColors: [String]?
    public var themePreset: String       // ThemePreset rawValue
    public var titleDisplay: TitleDisplayMode
    public var amoledEnabled: Bool
    public var navBarStyle: String       // adaptive/expanded/compact/classic
    public var navBarGlowEnabled: Bool
    public var appLanguage: String
    /// Source `remember_last_profile_enabled`.
    public var rememberLastProfile: Bool

    public init(
        themePreset: String = "crimson",
        amoledEnabled: Bool = true,
        navBarStyle: String = "adaptive",
        navBarGlowEnabled: Bool = true,
        appLanguage: String = "en",
        rememberLastProfile: Bool = true,
        titleDisplay: TitleDisplayMode = .logo,
        interfaceTheme: InterfaceTheme = .nuvio
    ) {
        self.interfaceTheme = interfaceTheme
        self.themePreset = themePreset
        self.titleDisplay = titleDisplay
        self.amoledEnabled = amoledEnabled
        self.navBarStyle = navBarStyle
        self.navBarGlowEnabled = navBarGlowEnabled
        self.appLanguage = appLanguage
        self.rememberLastProfile = rememberLastProfile
    }

    enum CodingKeys: String, CodingKey {
        case dockIcon, customAccentColors, themePreset, titleDisplay, amoledEnabled, navBarStyle, navBarGlowEnabled, appLanguage
        case rememberLastProfile, interfaceTheme, desktopNavigationLayout, controllerNavigationSounds, controllerInputEnabled, nuvio
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        interfaceTheme = (try? c.decode(InterfaceTheme.self, forKey: .interfaceTheme)) ?? .nuvio
        desktopNavigationLayout = (try? c.decode(DesktopNavigationLayout.self, forKey: .desktopNavigationLayout)) ?? .sidebar
        controllerNavigationSounds = (try? c.decode(Bool.self, forKey: .controllerNavigationSounds)) ?? true
        controllerInputEnabled = (try? c.decode(Bool.self, forKey: .controllerInputEnabled)) ?? true
        nuvio = (try? c.decode(NuvioPreferences.self, forKey: .nuvio)) ?? NuvioPreferences()
        dockIcon = (try? c.decode(DockIconStyle.self, forKey: .dockIcon)) ?? .standard
        customAccentColors = try? c.decode([String].self, forKey: .customAccentColors)
        themePreset = (try? c.decodeIfPresent(String.self, forKey: .themePreset)) ?? "crimson"
        titleDisplay = (try? c.decode(TitleDisplayMode.self, forKey: .titleDisplay)) ?? .logo
        amoledEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .amoledEnabled)) ?? true
        navBarStyle = (try? c.decodeIfPresent(String.self, forKey: .navBarStyle)) ?? "adaptive"
        navBarGlowEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .navBarGlowEnabled)) ?? true
        appLanguage = (try? c.decodeIfPresent(String.self, forKey: .appLanguage)) ?? "en"
        rememberLastProfile = (try? c.decodeIfPresent(Bool.self, forKey: .rememberLastProfile)) ?? true
    }
}

public enum NavBarStyle: String, CaseIterable, Identifiable, Sendable {
    case adaptive, expanded, compact, classic, topBar

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .adaptive: return "Adaptive"
        case .expanded: return "Expanded"
        case .compact: return "Compact"
        case .classic: return "Classic"
        case .topBar: return "Top bar"
        }
    }
}

// MARK: - Per-profile + root documents

public struct ProfileData: Codable, Hashable, Sendable {
    public var addons: [InstalledAddon]
    public var debrid: DebridSettings
    public var playback: PlaybackSettings
    public var streamSelection: StreamSelectionSettings?
    /// Detail-page section order/visibility and episode presentation.
    var meta: MetaScreenSettings?
    var home: HomePreferences?
    /// Poster shape/labels/badges/card chrome (Poster Customization).
    var posters: PosterCustomization?
    var letterboxdUsername: String?
    /// Per-profile watch history snapshot (source isolates progress by profile).
    /// Optional so documents written before isolation keep decoding.
    public var watchHistory: [WatchHistoryEntry]?

    public init(
        addons: [InstalledAddon] = [],
        debrid: DebridSettings = DebridSettings(),
        playback: PlaybackSettings = PlaybackSettings(),
        watchHistory: [WatchHistoryEntry]? = nil
    ) {
        self.addons = addons
        self.debrid = debrid
        self.playback = playback
        self.streamSelection = nil
        self.meta = nil
        self.home = nil
        self.posters = nil
        self.watchHistory = watchHistory
    }

    enum CodingKeys: String, CodingKey {
        case addons, debrid, playback, streamSelection, meta, home, posters, watchHistory, letterboxdUsername
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        addons = (try? c.decodeIfPresent([InstalledAddon].self, forKey: .addons)) ?? []
        debrid = (try? c.decodeIfPresent(DebridSettings.self, forKey: .debrid)) ?? DebridSettings()
        playback = (try? c.decodeIfPresent(PlaybackSettings.self, forKey: .playback)) ?? PlaybackSettings()
        streamSelection = try? c.decodeIfPresent(StreamSelectionSettings.self, forKey: .streamSelection)
        meta = try? c.decodeIfPresent(MetaScreenSettings.self, forKey: .meta)
        home = try? c.decodeIfPresent(HomePreferences.self, forKey: .home)
        posters = try? c.decodeIfPresent(PosterCustomization.self, forKey: .posters)
        letterboxdUsername = try? c.decodeIfPresent(String.self, forKey: .letterboxdUsername)
        watchHistory = try? c.decodeIfPresent([WatchHistoryEntry].self, forKey: .watchHistory)
    }
}

public struct AppData: Codable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var profiles: [Profile]
    public var activeProfileID: UUID?
    public var perProfile: [String: ProfileData]
    /// Document-root appearance block; absent in pre-appearance files.
    public var appearance: AppearanceSettings

    public init(
        schemaVersion: Int = AppData.currentSchemaVersion,
        profiles: [Profile] = [],
        activeProfileID: UUID? = nil,
        perProfile: [String: ProfileData] = [:],
        appearance: AppearanceSettings = AppearanceSettings()
    ) {
        self.schemaVersion = schemaVersion
        self.profiles = profiles
        self.activeProfileID = activeProfileID
        self.perProfile = perProfile
        self.appearance = appearance
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, profiles, activeProfileID, perProfile, appearance
    }

    /// Tolerant of partial/older documents: anything missing falls back to
    /// defaults rather than failing the whole load.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? c.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? AppData.currentSchemaVersion
        profiles = (try? c.decodeIfPresent([Profile].self, forKey: .profiles)) ?? []
        activeProfileID = try? c.decodeIfPresent(UUID.self, forKey: .activeProfileID)
        perProfile = (try? c.decodeIfPresent([String: ProfileData].self, forKey: .perProfile)) ?? [:]
        appearance = (try? c.decodeIfPresent(AppearanceSettings.self, forKey: .appearance)) ?? AppearanceSettings()
    }
}

// MARK: - Playback domain store
//
// Playback settings live in their own small ObservableObject so a slider drag
// (or the player's environment refresh) never republishes the profile document
// and re-renders every screen. `Settings.playback` is a computed passthrough;
// the active profile's value is mirrored here so profile switches stay cheap.

public final class PlaybackStore: ObservableObject {
    public static let shared = PlaybackStore()

    @Published public internal(set) var settings = PlaybackSettings()

    private init() {}

    func replace(_ value: PlaybackSettings) {
        if settings != value { settings = value }
    }
}

/// Appearance is app-wide, so it needs even less machinery than the playback
/// domain: one small publisher instead of the whole profile document (audit A1).
public final class AppearanceStore: ObservableObject {
    public static let shared = AppearanceStore()

    @Published public internal(set) var settings = AppearanceSettings()

    private init() {}

    func replace(_ value: AppearanceSettings) {
        if settings != value { settings = value }
    }
}

/// Addons are scoped to the active profile. The store mirrors that slice so
/// addon screens re-render without observing the profile document (audit A1).
public final class AddonStore: ObservableObject {
    public static let shared = AddonStore()

    @Published public internal(set) var addons: [InstalledAddon] = []

    private init() {}

    func replace(_ value: [InstalledAddon]) {
        if addons != value { addons = value }
    }
}

/// Debrid credentials/settings for the active profile, published separately
/// from the profile document (audit A1).
public final class DebridStore: ObservableObject {
    public static let shared = DebridStore()

    @Published public internal(set) var settings = DebridSettings()

    private init() {}

    func replace(_ value: DebridSettings) {
        if settings != value { settings = value }
    }
}

// MARK: - Off-main persistence writer
//
// One serial utility queue coalesces settings writes: each `schedule` keeps the
// latest snapshot and resets a 1 s timer, then encodes + atomically writes off
// the main thread. `flush` force-writes the pending snapshot (app termination,
// backup export). Encoding never happens inside an objectWillChange sink.

final class PersistenceWriter {
    static let shared = PersistenceWriter()

    private let queue = DispatchQueue(label: "com.fastio.settings.persistence", qos: .utility)
    private let lock = NSLock()
    private var pending: AppData?
    private var scheduled: DispatchWorkItem?
    /// Delivered on the main queue so `Settings` can publish it.
    var onError: ((String) -> Void)?

    private init() {}

    func schedule(_ document: AppData) {
        schedule(document, immediately: false)
    }

    func schedule(_ document: AppData, immediately: Bool) {
        lock.lock()
        pending = document
        scheduled?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.drain() }
        scheduled = immediately ? nil : item
        lock.unlock()
        if immediately { queue.async(execute: item) }
        else { queue.asyncAfter(deadline: .now() + 1.0, execute: item) }
    }

    /// Runs non-document work (per-profile history files) on the same serial
    /// queue so every store writes in a single, ordered pipeline (audit A2).
    func enqueue(_ work: @escaping () -> Void) {
        queue.async(execute: work)
    }

    /// Synchronous variant for termination/profile-switch flushes.
    func perform(_ work: () -> Void) {
        queue.sync(execute: work)
    }

    /// Blocks until the latest pending snapshot is on disk. Safe to call from
    /// the main queue: `drain` never hops back to main synchronously.
    func flush() {
        lock.lock()
        scheduled?.cancel()
        scheduled = nil
        lock.unlock()
        queue.sync { self.drain() }
    }

    private func drain() {
        lock.lock()
        guard let document = pending else { lock.unlock(); return }
        pending = nil
        lock.unlock()
        write(document)
    }

    private func write(_ document: AppData) {
        do {
            try FileManager.default.createDirectory(
                at: StoreLocation.directory,
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            // Diffs stay readable; pretty-printing is dropped so the file gets
            // smaller (audit A2). Release builds keep the compact encoding.
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(document)
            try data.write(to: StoreLocation.settingsFile, options: .atomic)
        } catch {
            let message = "Could not save settings: \(error.localizedDescription)"
            print("[fastio] settings save failed: \(error.localizedDescription)")
            DispatchQueue.main.async { [weak self] in self?.onError?(message) }
        }
    }
}

// MARK: - Settings singleton
//
// ObservableObject so SwiftUI views bind directly (`@ObservedObject var
// settings = Settings.shared` or `@EnvironmentObject`). Writes are debounced
// and persisted atomically; call `saveNow()` when a hard flush is needed.

public final class Settings: ObservableObject {
    public static let shared = Settings()

    @Published private(set) var sessionProfileID: UUID?

    func clearProfileSession() { sessionProfileID = nil }

    @Published public var profiles: [Profile]
    @Published public var activeProfileID: UUID? {
        didSet {
            guard oldValue != activeProfileID else { return }
            AddonActivityCenter.switched(from: oldValue)
            appearance.appearanceProfileID = activeProfileID
            loadActiveDomainSettings()
            bindProfileDocuments(deferred: false)
        }
    }
    /// Structural profile data (addons, debrid, last-known playback). Watch
    /// history is intentionally *not* mirrored here any more (audit A1/A2).
    @Published public var perProfile: [String: ProfileData] {
        didSet { domainDataDidChange(from: oldValue) }
    }
    /// Appearance lives in `AppearanceStore`; this passthrough keeps settings
    /// documents and existing call sites source compatible.
    public var appearance: AppearanceSettings {
        get { AppearanceStore.shared.settings }
        set {
            var value = newValue
            value.appearanceProfileID = activeProfileID
            AppearanceStore.shared.replace(value)
        }
    }
    /// Last write failure, surfaced in the shell banner (audit B8).
    @Published public private(set) var lastError: String?

    /// Active playback value per profile key; the live copy is in
    /// `PlaybackStore` so editing it never republishes the document.
    private var playbackByProfile: [String: PlaybackSettings] = [:]
    /// Rows live in `WatchHistory` and persist to one per-profile file
    /// off-main; there is no in-memory copy to stash or restore.
    private var saveCancellable: AnyCancellable?
    private var playbackCancellable: AnyCancellable?
    private var appearanceCancellable: AnyCancellable?
    /// False when the root could neither be read nor safely archived. A
    /// fallback profile must not claim legacy data or replace that document.
    let settingsAvailable: Bool
    /// Invalidates a stale background history read when the profile changes.
    private var historyLoadGeneration = 0
    /// True while the active profile's file is being read; live rows are not
    /// authoritative yet, so flushes must leave the file alone.
    private var pendingHistoryLoad = false
    var launchHistoryReady: Bool { !pendingHistoryLoad }
    /// Captured by one-shot imports. Even switching away and back changes the generation.
    var stremioImportOwner: StremioImportOwner? {
        guard let profile = activeProfile, !pendingHistoryLoad,
              !profile.isLocked || sessionProfileID == profile.id else { return nil }
        return StremioImportOwner(id: profile.id, generation: historyLoadGeneration)
    }
    /// Per-session wrong-PIN counter per profile; the lock window itself lives
    /// on the profile row so it outlives the process.
    private var pinFailures: [UUID: Int] = [:]

    private init() {
        let document = Self.readDocument(at: StoreLocation.settingsFile)
        settingsAvailable = document != nil
        let loaded = document ?? AppData()
        var profiles = loaded.profiles
        var perProfile = loaded.perProfile

        // Keys are written as UUID.uuidString (uppercase) but an imported or
        // hand-written file can use lowercase ids — normalise so a migrated
        // config is never silently read as "no addons, no debrid key".
        // Watch history used to live inside settings.json. Pull any embedded
        // snapshot out into `history/<uuid>.json` and strip it from the
        // in-memory document so profile switches read one authoritative copy
        // (audit A1/A2). Old documents still decode because the field is
        // optional.
        var normalised: [String: ProfileData] = [:]
        var migratedHistory: [String: [WatchHistoryEntry]] = [:]
        for (key, value) in perProfile {
            var data = value
            if let rows = data.watchHistory {
                migratedHistory[key.uppercased()] = rows
                data.watchHistory = nil
            }
            normalised[key.uppercased()] = data
        }
        perProfile = normalised

        // First launch: guarantee one profile so `activeProfileID` is always
        // usable by the UI.
        if profiles.isEmpty {
            let first = Profile(name: "You")
            profiles = [first]
            perProfile[first.id.uuidString] = ProfileData()
        }

        let loadedProfiles = Array(profiles.prefix(Profile.maxProfiles))
        self.profiles = loadedProfiles
        // `remember_last_profile_enabled=false` means launch does not reopen
        // the profile that was active at quit; start on the first profile.
        if loaded.appearance.rememberLastProfile,
           let active = loaded.activeProfileID,
           loadedProfiles.contains(where: { $0.id == active }) {
            self.activeProfileID = active
        } else {
            self.activeProfileID = loadedProfiles.first?.id
        }
        self.perProfile = perProfile
        var initialAppearance = loaded.appearance
        initialAppearance.appearanceProfileID = activeProfileID
        AppearanceStore.shared.replace(initialAppearance)
        Self.applyAppearance(initialAppearance)
        #if canImport(AppKit)
        Task { @MainActor in AppIconRestoration.shared.prepareForLaunch() }
        #endif

        // Property observers do not fire during init, so seed the playback
        // index and every domain store explicitly.
        for (key, value) in perProfile { playbackByProfile[key] = value.playback }
        loadActiveDomainSettings()
        // Offscreen fixtures read synchronously immediately after creating Settings.
        bindProfileDocuments(deferred: StoreLocation.overrideDirectory == nil)

        // Migrate embedded/legacy rows to the active profile's file (never
        // overwriting an existing file), then read that file off-main.
        if !settingsAvailable {
            pendingHistoryLoad = true
            WatchHistory.shared.setSavesSuspended(true)
            lastError = "Could not read settings. Check folder permissions and reopen fastio."
        } else if let key = self.activeProfileID?.uuidString {
            bootstrapWatchHistory(activeKey: key, embedded: migratedHistory)
        }
        applyPlayerEnvironment()
        PersistenceWriter.shared.onError = { [weak self] message in
            self?.lastError = message
        }

        // Debounced autosave: objectWillChange precedes each mutation, so the
        // sink always sees the settled value. Encoding + writing happen off the
        // main thread in `PersistenceWriter`.
        saveCancellable = objectWillChange
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleSave() }

        // Playback edits no longer touch `Settings`' published properties, so
        // mirror them into the profile index and persist them from here. The
        // publisher fires in `willSet`; use the emitted value, not the getter.
        playbackCancellable = PlaybackStore.shared.$settings
            .dropFirst()
            .sink { [weak self] value in
                guard let self else { return }
                if let key = self.activeProfileID?.uuidString {
                    self.playbackByProfile[key] = value
                }
                self.scheduleSave()
            }

        // Appearance writes apply the theme and persist, but do not republish
        // the rest of `Settings` (audit A1).
        appearanceCancellable = AppearanceStore.shared.$settings
            .dropFirst()
            .sink { [weak self] value in
                Settings.applyAppearance(value)
                // The published getter still holds the previous value in willSet.
                // Persist the value that the user just selected, even if idle.
                guard let self, self.settingsAvailable else { return }
                var snapshot = self.documentSnapshot()
                // An updater can relaunch immediately after an icon change.
                // Bypass the debounce while keeping the write off the main thread.
                let changedIcon = snapshot.appearance.dockIcon != value.dockIcon
                snapshot.appearance = value
                PersistenceWriter.shared.schedule(snapshot, immediately: changedIcon)
            }

        // Crash durability is handled by `WatchHistory.save()` itself: every
        // progress tick writes the active profile's file off-main, so there is
        // no separate periodic snapshot to maintain.

        #if canImport(AppKit)
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                PlayerBridge.shared.flushProgress()
                NuvioResumeSession.terminating()
                TrackingScrobbleRuntime.shared.terminate()
            }
            self?.flushPersistence()
        }
        #endif
    }

    // MARK: Profile access

    public var activeProfile: Profile? {
        guard let id = activeProfileID else { return nil }
        return profiles.first { $0.id == id }
    }

    public var activeProfileData: ProfileData {
        get {
            guard let key = activeProfileID?.uuidString, var data = perProfile[key] else {
                return ProfileData()
            }
            if let playback = playbackByProfile[key] { data.playback = playback }
            return data
        }
        set {
            guard let key = activeProfileID?.uuidString else { return }
            playbackByProfile[key] = newValue.playback
            perProfile[key] = newValue
        }
    }

    /// Live playback settings for the active profile. Reads/writes go through
    /// `PlaybackStore` so slider edits do not republish the profile document.
    public var playback: PlaybackSettings {
        get { PlaybackStore.shared.settings }
        set {
            guard newValue != PlaybackStore.shared.settings else { return }
            PlaybackStore.shared.settings = newValue
            if let key = activeProfileID?.uuidString { playbackByProfile[key] = newValue }
            applyPlayerEnvironment()
        }
    }

    private func activePlaybackSettings() -> PlaybackSettings {
        guard let key = activeProfileID?.uuidString, let value = playbackByProfile[key] else {
            return PlaybackSettings()
        }
        return value
    }

    /// Re-seeds the domain stores after a bulk `perProfile` assignment.
    ///
    /// Playback edits live only in `playbackByProfile` until the next flush, so
    /// an unrelated addon/debrid write must not clobber them. A profile's
    /// stored playback is adopted only when it actually changed (bulk restore
    /// or import); unchanged documents keep the live value.
    private func domainDataDidChange(from old: [String: ProfileData]) {
        var rebuilt: [String: PlaybackSettings] = [:]
        for (key, value) in perProfile {
            let path = key.uppercased()
            let oldPlayback = old[key]?.playback ?? old[path]?.playback
            if let live = playbackByProfile[path], oldPlayback == value.playback {
                rebuilt[path] = live
            } else {
                rebuilt[path] = value.playback
            }
        }
        playbackByProfile = rebuilt
        loadActiveDomainSettings()
    }

    /// Pushes the active profile's slices into their small domain stores so
    /// only the relevant views re-render (audit A1).
    private func loadActiveDomainSettings() {
        PlaybackStore.shared.replace(activePlaybackSettings())
        AddonStore.shared.replace(addonsForActiveProfile())
        DebridStore.shared.replace(activeProfileData.debrid)
    }

    /// Only launch and a change of identity select files. Editing addons,
    /// playback or Home must never repeat the legacy ownership check.
    private func bindProfileDocuments(deferred: Bool) {
        guard settingsAvailable else { return }
        let batch = activeProfileID.map { ProfileLibraryBootstrap(profileID: $0, pending: LibraryStore.shared.pending) }
        LibraryStore.shared.bind(batch)
        CollectionStore.shared.bind(batch)
        LibraryDisplaySettings.shared.bind(batch)
        WatchedStore.shared.bind(batch)
        guard let batch else { return }
        if deferred {
            batch.whenReady { Self.hydrateProfileDocuments($0) }
        } else {
            Self.hydrateProfileDocuments(batch)
        }
    }

    private static func hydrateProfileDocuments(_ batch: ProfileLibraryBootstrap) {
        LibraryStore.shared.hydrate(batch)
        CollectionStore.shared.hydrate(batch)
        LibraryDisplaySettings.shared.hydrate(batch)
        WatchedStore.shared.hydrate(batch)
    }

    private func addonsForActiveProfile() -> [InstalledAddon] {
        guard let key = addonStorageKey else { return [] }
        return (perProfile[key]?.addons ?? []).sorted { $0.order < $1.order }
    }

    @discardableResult
    public func addProfile(
        name: String,
        emoji: String = "🍿",
        colorHex: String = "#1E88E5",
        pin: String? = nil
    ) -> Profile? {
        guard profiles.count < Profile.maxProfiles else { return nil }
        let profile = Profile(name: name, avatarEmoji: emoji, avatarColorHex: colorHex, pin: pin)
        profiles.append(profile)
        perProfile[profile.id.uuidString] = ProfileData()
        return profile
    }

    public func updateProfile(_ profile: Profile) {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        profiles[index] = profile
        guard profile.id == activeProfileID else { return }
        loadActiveDomainSettings()
        Task { @MainActor in PluginStore.shared.reload() }
    }

    public func removeProfile(id: UUID) {
        guard profiles.count > 1 else { return } // never delete the last profile
        let wasActive = activeProfileID == id
        let existed = profiles.contains { $0.id == id }
        let key = id.uuidString
        IPTVStore.clearCredentials(profile: id)
        profiles.removeAll { $0.id == id }
        if appearance.nuvio.profiles[id.uuidString] != nil {
            appearance.nuvio.profiles.removeValue(forKey: id.uuidString)
        }
        // Remembered per-show audio/subtitle choices and remembered stream
        // sources belong to the profile only.
        // Only a profile that really existed; never another profile's folder.
        if existed {
            Task { @MainActor in
                IntegrationsDebridDiagnostics.shared.clear(profile: id)
                IntegrationsMoctaleReceipts.shared.clear(profile: id)
                await MusicLibraryConnection.shared.profileRemoved(id)
            }
            Task {
                await TrackChoiceMemory.shared.profileRemoved(id)
                await StreamSourceMemory.shared.profileRemoved(id)
                await EpisodeAutomationStore.shared.profileRemoved(id)
                await ResumeMatchStore.shared.profileRemoved(id)
                await PlaybackSpeedHistory.shared.profileRemoved(id)
            }
        }
        if perProfile[key]?.posters?.templateRevision != nil {
            Task { @MainActor in CustomPosterVault.shared.clear(id) }
        }
        perProfile.removeValue(forKey: key)
        playbackByProfile.removeValue(forKey: key)
        // Never delete a history file: move it aside so an accidental profile
        // deletion can still be recovered by hand.
        let file = Settings.historyFile(profileKey: key)
        PersistenceWriter.shared.enqueue {
            let fm = FileManager.default
            guard fm.fileExists(atPath: file.path) else { return }
            let stamp = Int(Date().timeIntervalSince1970)
            let target = file.deletingPathExtension()
                .appendingPathExtension("deleted-\(stamp).json")
            do {
                try fm.moveItem(at: file, to: target)
            } catch {
                print("[fastio] could not set aside profile history: \(error.localizedDescription)")
            }
        }
        if wasActive {
            activeProfileID = profiles.first?.id
            restoreActiveWatchHistory()
        }
    }

    /// Source `ProfileRepository.selectProfile` isolates watch progress per
    /// profile. Activation points `WatchHistory` at that profile's file before
    /// any rows are loaded, so progress ticks always land in the right file.
    public func selectProfile(id: UUID) {
        guard let profile = profiles.first(where: { $0.id == id }), !profile.isLocked else { return }
        activateProfile(id: id)
    }

    public func activateProfile(id: UUID) {
        guard profiles.contains(where: { $0.id == id }) else { return }
        sessionProfileID = id
        guard activeProfileID != id else { return }
        activeProfileID = id
        restoreActiveWatchHistory()
        applyPlayerEnvironment()
    }

    /// Compatibility wrapper for callers that used to force a snapshot before
    /// export. `WatchHistory.save()` already persists every tick; this only
    /// makes sure a pending write targets the active profile's file.
    public func stashActiveWatchHistory() {
        guard let key = activeProfileID?.uuidString, !pendingHistoryLoad,
              WatchHistory.shared.fileURL == Settings.historyFile(profileKey: key) else { return }
        writeHistorySnapshot(WatchHistory.shared.entries, profileKey: key)
    }

    /// Compatibility wrapper used by Settings (refresh) and backup restore.
    /// Reads off-main; embedded rows from an imported document still win.
    public func restoreActiveWatchHistory() {
        guard settingsAvailable, let key = activeProfileID?.uuidString else { return }
        let url = Settings.historyFile(profileKey: key)
        historyLoadGeneration += 1
        let generation = historyLoadGeneration

        // A restored backup can carry an embedded snapshot. Adopting it is an
        // explicit user action, so overwriting the profile file is expected.
        if let embedded = perProfile[key]?.watchHistory {
            perProfile[key]?.watchHistory = nil
            WatchHistory.shared.fileURL = url
            pendingHistoryLoad = false
            writeHistorySnapshot(embedded, profileKey: key)
            Self.loadHistory(embedded)
            WatchHistory.shared.setSavesSuspended(false)
            return
        }

        pendingHistoryLoad = true
        WatchHistory.shared.fileURL = url
        WatchHistory.shared.setSavesSuspended(true)
        // Do not expose the previous profile's resume position while this read is pending.
        Self.loadHistory([])
        PersistenceWriter.shared.enqueue {
            let rows = Self.readHistory(at: url)
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      generation == self.historyLoadGeneration,
                      self.activeProfileID?.uuidString == key else { return }
                guard let rows else {
                    self.lastError = "Could not read watch history. The existing file is protected."
                    return
                }
                WatchHistory.shared.fileURL = url
                Self.loadHistory(rows)
                WatchHistory.shared.setSavesSuspended(false)
                self.pendingHistoryLoad = false
            }
        }
    }

    // MARK: Per-profile history files

    static func historyFile(profileKey: String) -> URL {
        StoreLocation.directory
            .appendingPathComponent("history", isDirectory: true)
            .appendingPathComponent("\(profileKey.lowercased()).json")
    }

    /// A rescued or absent file can start empty. If it is still present or
    /// inaccessible, keep saves suspended until an authoritative read succeeds.
    static func readHistory(at file: URL) -> [WatchHistoryEntry]? {
        if let rows = WatchHistory.read(from: file) { return rows }
        do {
            _ = try FileManager.default.attributesOfItem(atPath: file.path)
            return nil
        } catch { return ProfileLibraryStorage.isMissing(error) ? [] : nil }
    }

    /// One-time launch migration, all on the persistence queue. Embedded rows
    /// are written only when that profile has no file yet; the legacy global
    /// file is copied to the active profile (when absent) and then renamed, so
    /// no user data is ever deleted or replaced by an older copy.
    private func bootstrapWatchHistory(
        activeKey: String,
        embedded: [String: [WatchHistoryEntry]]
    ) {
        historyLoadGeneration += 1
        let generation = historyLoadGeneration
        let activeURL = Settings.historyFile(profileKey: activeKey)
        let global = StoreLocation.directory.appendingPathComponent("watch-history.json")
        let migratedGlobal = StoreLocation.directory
            .appendingPathComponent("watch-history.migrated.json")

        pendingHistoryLoad = true
        WatchHistory.shared.fileURL = activeURL
        WatchHistory.shared.setSavesSuspended(true)

        PersistenceWriter.shared.enqueue {
            // H3: keep the pre-split document once, before stripping embedded
            // history from the in-memory settings document.
            if !embedded.isEmpty {
                Self.copyPreSplitSettingsIfNeeded()
            }
            for (key, rows) in embedded {
                let url = Settings.historyFile(profileKey: key)
                guard !FileManager.default.fileExists(atPath: url.path) else { continue }
                Self.writeHistoryFile(rows, at: url)
            }
            if FileManager.default.fileExists(atPath: global.path) {
                if !FileManager.default.fileExists(atPath: activeURL.path),
                   let rows = WatchHistory.read(from: global) {
                    Self.writeHistoryFile(rows, at: activeURL)
                }
                Self.renameLegacyHistory(global, to: migratedGlobal)
            }
            let rows = Self.readHistory(at: activeURL)
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      generation == self.historyLoadGeneration,
                      self.activeProfileID?.uuidString == activeKey else { return }
                guard let rows else {
                    self.lastError = "Could not read watch history. The existing file is protected."
                    return
                }
                WatchHistory.shared.fileURL = activeURL
                Self.loadHistory(rows)
                WatchHistory.shared.setSavesSuspended(false)
                self.pendingHistoryLoad = false
            }
        }
    }

    private static func copyPreSplitSettingsIfNeeded() {
        let fm = FileManager.default
        let source = StoreLocation.settingsFile
        let target = StoreLocation.directory.appendingPathComponent("settings.pre-split.json")
        guard !fm.fileExists(atPath: target.path),
              fm.fileExists(atPath: source.path) else { return }
        do {
            try fm.copyItem(at: source, to: target)
        } catch {
            print("[fastio] settings.pre-split.json copy failed: \(error.localizedDescription)")
        }
    }

    /// Renames (never deletes) the legacy global file. If a previous migrated
    /// copy already exists, the new one gets a timestamp suffix.
    private static func renameLegacyHistory(_ url: URL, to preferred: URL) {
        let fm = FileManager.default
        var target = preferred
        if fm.fileExists(atPath: target.path) {
            let stamp = Int(Date().timeIntervalSince1970)
            target = StoreLocation.directory
                .appendingPathComponent("watch-history.migrated-\(stamp).json")
        }
        do {
            try fm.moveItem(at: url, to: target)
        } catch {
            print("[fastio] legacy watch history rename failed: \(error.localizedDescription)")
        }
    }

    private func writeHistorySnapshot(_ rows: [WatchHistoryEntry], profileKey: String) {
        PersistenceWriter.shared.enqueue {
            Self.writeHistoryFile(rows, profileKey: profileKey)
        }
    }

    private func writeHistorySnapshotSync(_ rows: [WatchHistoryEntry], profileKey: String) {
        PersistenceWriter.shared.perform {
            Self.writeHistoryFile(rows, profileKey: profileKey)
        }
    }

    private static func writeHistoryFile(_ rows: [WatchHistoryEntry], profileKey: String) {
        writeHistoryFile(rows, at: Settings.historyFile(profileKey: profileKey))
    }

    private static func writeHistoryFile(_ rows: [WatchHistoryEntry], at url: URL) {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(rows)
            try data.write(to: url, options: .atomic)
        } catch {
            print("[fastio] profile history save failed: \(error.localizedDescription)")
        }
    }

    /// Replaces the live history from a stored profile snapshot. No save: the
    /// caller read these rows from the file that is now authoritative.
    static func loadHistory(_ rows: [WatchHistoryEntry]) {
        WatchHistory.shared.replaceEntries(rows)
    }

    /// Clears the active profile's rows (used before deleting a profile). The
    /// previous file is archived as `.bak-<ts>` rather than lost.
    public func discardActiveWatchHistory() {
        guard let key = activeProfileID?.uuidString else { return }
        historyLoadGeneration += 1
        pendingHistoryLoad = false
        WatchHistory.shared.fileURL = Settings.historyFile(profileKey: key)
        WatchHistory.shared.setSavesSuspended(false)
        WatchHistory.shared.clear()
        let file = Settings.historyFile(profileKey: key)
        PersistenceWriter.shared.enqueue {
            StoreLocation.moveAside(file)
        }
        writeHistorySnapshot([], profileKey: key)
    }

    // MARK: Appearance

    public static func applyAppearance(_ appearance: AppearanceSettings) {
        Theme.apply(appearance)
    }

    /// Validates the PIN (if any) and switches profiles on success.
    ///
    /// Source parity (`ProfileSelectionScreen.kt` / `ProfileEditScreen.kt`):
    /// five wrong entries lock the profile for five minutes, and the lock
    /// survives relaunch because `pinLockedUntil` lives in the profile row.
    /// Attempts are counted per session — only the lock window needs to persist.
    public static let pinFailureLimit = 5
    public static let pinLockDuration: TimeInterval = 5 * 60

    @discardableResult
    public func unlockProfile(id: UUID, pin: String) -> Bool {
        guard verifyLocalProfilePIN(id: id, pin: pin) else { return false }
        activateProfile(id: id)
        return true
    }

    func verifyLocalProfilePIN(id: UUID, pin: String) -> Bool {
        guard let profile = profiles.first(where: { $0.id == id }) else { return false }
        guard pinLockRemaining(id: id) == 0 else { return false }
        guard profile.verify(pin: pin) else {
            registerFailedPIN(id: id)
            return false
        }
        pinFailures[id] = nil
        return true
    }

    /// Seconds left on a lockout, or 0 when the profile may be unlocked now.
    public func pinLockRemaining(id: UUID) -> TimeInterval {
        guard let profile = profiles.first(where: { $0.id == id }),
              let until = profile.pinLockedUntil else { return 0 }
        return max(0, until.timeIntervalSinceNow)
    }

    private func registerFailedPIN(id: UUID) {
        let attempts = (pinFailures[id] ?? 0) + 1
        guard attempts >= Settings.pinFailureLimit else {
            pinFailures[id] = attempts
            return
        }
        pinFailures[id] = 0
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[index].pinLockedUntil = Date().addingTimeInterval(Settings.pinLockDuration)
    }

    // MARK: Addons (scoped to the active profile)

    /// Active profile's addons, published by `AddonStore` so addon screens do
    /// not observe the profile document (audit A1).
    public var addons: [InstalledAddon] {
        AddonStore.shared.addons
    }

    /// The active profile borrows the primary profile's addon list.
    public var inheritsPrimaryAddons: Bool {
        guard let active = activeProfile, let primary = profiles.first else { return false }
        return active.id != primary.id && active.usesPrimaryAddons
    }

    /// The active profile borrows the primary profile's plugin repositories.
    public var inheritsPrimaryPlugins: Bool {
        guard let active = activeProfile, let primary = profiles.first else { return false }
        return active.id != primary.id && active.usesPrimaryPlugins
    }

    /// Addons are read from — and edited in — the primary profile when the
    /// active profile opts into "use primary". Returns the storage key.
    private var addonStorageKey: String? {
        guard inheritsPrimaryAddons, let primary = profiles.first else {
            return activeProfileID?.uuidString
        }
        return primary.id.uuidString
    }

    private func mutateAddons(_ body: (inout ProfileData) -> Void) {
        guard let key = addonStorageKey else { return }
        if key == activeProfileID?.uuidString {
            var data = activeProfileData
            body(&data)
            activeProfileData = data
        } else if var data = perProfile[key] {
            body(&data)
            perProfile[key] = data
        }
    }

    @discardableResult
    public func addAddon(
        name: String,
        manifestURL: String,
        manifest: AddonManifest? = nil
    ) -> InstalledAddon {
        let order = addons.map(\.order).max() ?? -1
        let addon = InstalledAddon(
            name: name,
            manifestURL: manifestURL,
            manifest: manifest,
            order: order + 1
        )
        mutateAddons { $0.addons.append(addon) }
        return addon
    }

    public func removeAddon(id: UUID) {
        AddonActivityCenter.changedInstallation(id, profiles: profiles.map(\.id), revoke: true)
        mutateAddons { $0.addons.removeAll { $0.id == id } }
    }

    public func setAddonEnabled(_ enabled: Bool, id: UUID) {
        if !enabled { AddonActivityCenter.changedInstallation(id, profiles: profiles.map(\.id), revoke: false) }
        mutateAddons { data in
            guard let index = data.addons.firstIndex(where: { $0.id == id }) else { return }
            data.addons[index].enabled = enabled
        }
    }

    public func updateAddon(id: UUID, manifest: AddonManifest?, name: String? = nil) {
        if let old = addons.first(where: { $0.id == id }) {
            var next = old
            next.manifest = manifest
            if old.activitySignature != next.activitySignature {
                AddonActivityCenter.changedInstallation(id, profiles: profiles.map(\.id), revoke: true)
            }
        }
        mutateAddons { data in
            guard let index = data.addons.firstIndex(where: { $0.id == id }) else { return }
            data.addons[index].manifest = manifest
            if let name { data.addons[index].name = name }
        }
    }

    public func setCatalogEnabled(_ enabled: Bool, catalog: AddonCatalog, addonID: UUID) {
        mutateAddons { data in
            guard let index = data.addons.firstIndex(where: { $0.id == addonID }) else { return }
            let key = "\(catalog.type)/\(catalog.id)"
            var enabledList = data.addons[index].catalogsEnabled ?? data.addons[index].catalogIDs
            if enabled { if !enabledList.contains(key) { enabledList.append(key) } }
            else { enabledList.removeAll { $0 == key } }
            data.addons[index].catalogsEnabled = enabledList
        }
    }

    /// Moves an addon within the ordered list (indices are into `addons`).
    public func moveAddon(from source: Int, to destination: Int) {
        mutateAddons { data in
            var sorted = data.addons.sorted { $0.order < $1.order }
            guard sorted.indices.contains(source), destination >= 0, destination <= sorted.count else {
                return
            }
            let moved = sorted.remove(at: source)
            let adjusted = destination > source ? destination - 1 : destination
            sorted.insert(moved, at: min(adjusted, sorted.count))
            for index in sorted.indices { sorted[index].order = index }
            data.addons = sorted
        }
    }

    // MARK: Debrid + playback (scoped to the active profile)

    /// Active profile's debrid settings, published by `DebridStore` (A1).
    public var debrid: DebridSettings {
        get { DebridStore.shared.settings }
        set {
            var data = activeProfileData
            data.debrid = newValue
            activeProfileData = data
        }
    }

    // MARK: Player environment
    //
    // PlayerBridge launches nvp with `ProcessInfo.processInfo.environment`,
    // so the playback knobs are exported into the app's own environment. The
    // Rust player reads exactly these variables (see player/src/cache.rs and
    // player/src/engine.rs); no invented flags are used.

    /// Applies the active profile's playback settings to the process
    /// environment. Called on load, profile switch and every playback edit.
    public func applyPlayerEnvironment() {
        let p = playback

        setEnv("NVP_CACHE_SECS", p.cacheSeconds > 0 ? String(p.cacheSeconds) : nil)
        setEnv("NVP_CACHE_ON_DISK", p.cacheOnDisk ? "1" : "0")
        setEnv("NVP_CACHE_DIR", p.cacheDirectory.isEmpty ? nil : p.cacheDirectory)
        // Absolute tier sizes are no longer exported: the fixed hot 1024 /
        // cold 4096 / ahead 1024 MB budgets contradicted the real file and made
        // the player fetch far ahead of the playhead. nvp derives its budgets
        // from the file size and duration the app now passes per open.
        setEnv("NVP_HOT_MB", nil)
        setEnv("NVP_COLD_MB", nil)
        setEnv("NVP_AHEAD_MB", nil)
        setEnv("NVP_AHEAD_SECS", nil)
        setEnv("NVP_RATE_BPS", nil)
        setEnv("NVP_CONNS", p.connectionCount > 0 ? String(p.connectionCount) : nil)
        setEnv("NVP_CONNS_MAX", p.maxConnections > 0 ? String(p.maxConnections) : nil)
        setEnv("NVP_CHUNK_MB", p.chunkMB > 0 ? String(p.chunkMB) : nil)
        setEnv("NVP_VD_THREADS", p.decodeThreads > 0 ? String(p.decodeThreads) : nil)

        // Player/OSC preferences. The Lua overlay reads these at load time.
        setEnv("FASTIO_SHOW_LOADING", p.showLoadingOverlay ? "1" : "0")
        setEnv("FASTIO_PREFERRED_SUBS_ONLY", p.showPreferredSubtitlesOnly ? "1" : "0")
        setEnv("FASTIO_SKIP_ENABLED", p.skipSegmentsEnabled ? "1" : "0")
        setEnv("FASTIO_SKIP_INTRO", p.skipIntroEnabled ? "1" : "0")
        setEnv("FASTIO_SKIP_RECAP", p.skipRecap ? "1" : "0")
        setEnv("FASTIO_SKIP_OUTRO", p.skipOutro ? "1" : "0")
        setEnv("FASTIO_AUTOPLAY_NEXT", p.autoplayNextEpisode ? "1" : "0")
        let subs = [p.preferredSubtitleLanguage, p.secondaryPreferredSubtitleLanguage]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        setEnv("FASTIO_PREFERRED_SUBS", subs.isEmpty ? nil : subs.joined(separator: ","))

        // Reuse-last-link row: 0 disables reuse, and the 2 h 15 m ceiling keeps
        // a cached TorBox link from expiring mid-play (provider hard cap 3 h).
        let hours = min(Double(p.lastLinkCacheHours), 2.25)
        DebridLinkCache.linkLifetime = p.reuseLastLink ? max(0, hours * 3600) : 0
    }

    private func setEnv(_ key: String, _ value: String?) {
        if let value {
            setenv(key, value, 1)
        } else {
            unsetenv(key)
        }
    }

    /// Builds the configured debrid provider from stored credentials.
    /// RealDebrid/Premiumize plug in by conforming to DebridProvider and
    /// adding a case here.
    public func makeDebridProvider() -> DebridProvider? {
        let settings = debrid
        guard settings.enabled, settings.hasCredentials else { return nil }
        switch settings.providerID {
        case "torbox":
            return TorBoxClient(apiKey: settings.torboxAPIKey)
        default:
            return nil
        }
    }

    // MARK: Persistence

    /// Hard flush: settings + the active history snapshot land on disk before
    /// returning. Used by backup export, profile restore and app termination.
    public func saveNow() { flushPersistence() }

    /// Synchronously writes settings + the active history snapshot. Wired to
    /// `NSApplication.willTerminateNotification` and used by backup export.
    public func flushPersistence() {
        LibraryStore.shared.flushSaves()
        guard settingsAvailable else { return }
        // While a profile file is being loaded the live rows still belong to
        // the previous profile; leave the new file untouched.
        if let key = activeProfileID?.uuidString, !pendingHistoryLoad,
           WatchHistory.shared.fileURL == Settings.historyFile(profileKey: key) {
            let rows = WatchHistory.shared.entries
            writeHistorySnapshotSync(rows, profileKey: key)
        }
        // Feed the freshest snapshot, then force it out (a pending debounce may
        // not have fired yet, e.g. terminate right after a toggle).
        PersistenceWriter.shared.schedule(documentSnapshot())
        PersistenceWriter.shared.flush()
    }

    private func scheduleSave() {
        guard settingsAvailable else { return }
        PersistenceWriter.shared.schedule(documentSnapshot())
    }

    /// Pulls merge with the latest local playback choices, including edits
    /// that have not yet reached the debounced settings document.
    func profileRestoreSnapshot() -> AppData {
        var stored = perProfile
        for (key, playback) in playbackByProfile where stored[key]?.playback != playback {
            stored[key]?.playback = playback
        }
        return AppData(profiles: profiles, activeProfileID: activeProfileID, perProfile: stored, appearance: appearance)
    }

    /// Builds the persisted document: per-profile history is stripped (rows
    /// live in `history/<uuid>.json`) and the freshest playback value from the
    /// domain store is folded in.
    private func documentSnapshot() -> AppData {
        var snapshot = profileRestoreSnapshot()
        for (key, value) in snapshot.perProfile where value.watchHistory != nil {
            snapshot.perProfile[key]?.watchHistory = nil
        }
        return snapshot
    }

    static func loadFromDisk() -> AppData {
        readDocument(at: StoreLocation.settingsFile) ?? AppData()
    }

    static func readDocument(at file: URL, read: ProfileLibraryStorage.Reader = { try Data(contentsOf: $0) }) -> AppData? {
        let raw: Data
        do { raw = try read(file) }
        catch { return ProfileLibraryStorage.isMissing(error) ? AppData() : nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(AppData.self, from: raw)
        } catch {
            // Unreadable document: keep it aside rather than clobbering, and
            // start from defaults.
            let stamp = "\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))"
            let backup = file.appendingPathExtension("corrupt-\(stamp)")
            do { try FileManager.default.moveItem(at: file, to: backup) }
            catch { return nil }
            print("[fastio] settings.json unreadable; moved to \(backup.lastPathComponent)")
            return AppData()
        }
    }
}

