import FastioControlKit
import Foundation
import Testing
@testable import Fastio

/// Synthetic and offline: no socket, addon, provider, store or player.
@MainActor
struct AgentSourcesTests {
    private let hash = "0123456789abcdef0123456789abcdef01234567"
    private let movie = MediaItem(id: "tt0000001", type: .movie, name: "Control Film")

    private func row(_ stream: Fastio.Stream, addon: String = "Synthetic addon", base: String? = nil,
                     kind: StreamProviderKind = .addon) -> ScoredStream {
        ScoredStream(stream: stream, addonName: addon, addonLogo: nil, addonBase: base, providerKind: kind)
    }

    private var direct: ScoredStream {
        var hints = BehaviorHints()
        hints.filename = "Control.Film.2024.1080p.WEB.mkv"
        return row(Fastio.Stream(url: "https://cdn.example.invalid/dl/abcdefghijklmnopqrstuvwx.mkv?token=SECRET123",
                          name: "Synthetic\n1080p", title: "Control Film 4.2 GB\nsaved to /Users/someone/Movies/Fastio/a.mkv",
                          behaviorHints: hints), base: "https://addon.invalid/manifest.json")
    }

    private var torrent: ScoredStream {
        var hints = BehaviorHints()
        hints.cached = true
        hints.videoSize = 9_000_000_000
        return row(Fastio.Stream(infoHash: hash, fileIdx: 2, name: "[TB⚡] Synthetic 2160p",
                          title: "Control Film 2160p magnet:?xt=urn:btih:\(hash)", behaviorHints: hints))
    }

    private var pageOnly: ScoredStream { row(Fastio.Stream(externalUrl: "https://site.invalid/watch/1", name: "Website")) }
    private var unavailable: ScoredStream { row(Fastio.Stream(infoHash: hash, name: "[❌] Not on this provider")) }

    @Test func listedSourcesCarryNoLinkHashOrPath() throws {
        let rows = [direct, torrent, pageOnly, unavailable].enumerated().map { index, row in
            AgentSources.describe(row, token: "s1.\(index + 1)", rank: index + 1, recommended: index == 1)
        }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: rows), as: UTF8.self)
        for secret in ["https", "cdn.example", "SECRET123", "abcdefghijklmnop", hash, "/Users", "someone", "magnet",
                       "addon.invalid", "site.invalid", "btih"] {
            #expect(!json.contains(secret), "\(secret) leaked: \(json)")
        }
        #expect(rows.map { $0["kind"] as? String } == ["direct", "torrent", "external", "torrent"])
        #expect(rows.map { $0["availability"] as? String } == ["unknown", "cached", "unknown", "unavailable"])
        #expect(rows.map { $0["canPlay"] as? Bool } == [true, true, false, false])
        #expect(rows.map { $0["canDownload"] as? Bool } == [true, true, false, true])
        #expect(rows[1]["recommended"] as? Bool == true && rows[0]["recommended"] == nil)
        #expect(rows[1]["bytes"] as? Int64 == 9_000_000_000)
        #expect(rows[1]["quality"] as? String == "2160p")
        let label = try #require(rows[0]["label"] as? String)
        #expect(!label.contains("\n") && label.count <= 200 && label.contains("Control Film"))
    }

    @Test func serverAndPluginRowsKeepTheirKind() {
        #expect(AgentSources.kind(row(Fastio.Stream(url: "https://media.invalid/x"), kind: .server)) == "server")
        #expect(AgentSources.kind(row(Fastio.Stream(url: "https://media.invalid/x"), kind: .plugin)) == "plugin")
        #expect(AgentSources.kind(row(Fastio.Stream(name: "Nothing"))) == "unknown")
        #expect(AgentSources.line(String(repeating: "word ", count: 100), 50).count == 50)
    }

    @Test func downloadCandidateMatchesTheQueueDuplicateRule() {
        let target = AgentSourceTarget(item: movie, video: nil)
        let queued = DownloadItem(title: "Control Film", itemID: movie.id, mediaType: "movie", fileName: "a.mkv",
                                  infoHash: hash, fileIdx: 2, state: .queued)
        #expect(DownloadManager.isDuplicate(queued, AgentSources.candidate(torrent, target)))
        var done = queued
        done.state = .completed
        #expect(!DownloadManager.isDuplicate(done, AgentSources.candidate(torrent, target)))
        let other = DownloadItem(title: "Other", itemID: "tt9", mediaType: "movie", fileName: "b.mkv", state: .paused)
        #expect(!DownloadManager.isDuplicate(other, AgentSources.candidate(direct, target)))
        let sameTitle = DownloadItem(title: "Control Film", itemID: movie.id, mediaType: "movie", fileName: "c.mkv", state: .paused)
        #expect(DownloadManager.isDuplicate(sameTitle, AgentSources.candidate(direct, target)))
    }

    @Test func playbackSourceMirrorsAManualPickAndPassesExactSizesOnly() throws {
        let source = try #require(AgentSources.playbackSource(direct, item: movie, video: nil, addons: []))
        #expect(source.addonBase == "https://addon.invalid/manifest.json")
        #expect(source.matchToken == "abcdefghijklmnopqrstuvwx.mkv")
        #expect(source.matchName == "Control.Film.2024.1080p.WEB.mkv")
        #expect(source.sizeBytes == nil, "a size parsed from a title never reaches the player")
        #expect(source.nextEpisode == nil)
        #expect(AgentSources.playbackSource(torrent, item: movie, video: nil, addons: []) == nil,
                "no addon to re-mint from and no link token: the player resolves it as a fresh pick")
        #expect(AgentSources.playbackTitle(movie, nil) == "Control Film")
        #expect(AgentSources.playbackTitle(movie, Video(id: "tt0000001:1:2", title: "Pilot", season: 1, episode: 2))
                .hasPrefix("Control Film "))
    }

    @Test func newArgumentsAreValidatedBeforeTheyReachTheApp() throws {
        let cases: [(String, [String: Any], Bool)] = [
            ("sources.list", ["id": "movie/tt1", "season": 1] as [String: Any], false),
            ("sources.list", ["id": "movie/tt1", "season": 1, "episode": 2], true),
            ("sources.list", ["id": "movie/tt1", "timeout": 31], false),
            ("sources.list", ["id": "movie/tt1", "limit": 0], false),
            ("sources.list", ["id": "movie/tt1", "url": "https://x.invalid"], false),
            ("episodes.list", ["id": "series/tt1", "season": -1], false),
            ("episodes.list", ["id": "series/tt1", "season": 0], true),
            ("wait", [:], false),
            ("wait", ["route": "home", "playing": true], false),
            ("wait", ["download": "x"], false),
            ("wait", ["download": "x", "status": "completed"], true),
            ("wait", ["download": "x", "status": "deleted"], false),
            ("downloads.add", ["source": "s1.1"], true),
            ("downloads.add", ["source": "s1.1", "start": "paused", "confirm": "r1"], true),
            ("downloads.add", ["source": "s1.1", "start": "tomorrow"], false),
            ("downloads.add", ["source": "s1.1", "path": "/tmp/x"], false),
            ("theme.reset", ["target": "other"], false),
            ("theme.set", ["target": "fastio", "preset": "ocean"], true),
            ("search", ["query": "North", "type": "tv"], false),
            ("commands", ["brief": true], true),
            ("context", ["verbose": true], false),
        ]
        for (name, args, valid) in cases {
            let entry = try #require(ControlCatalog.byName[name])
            #expect((entry.problem(args) == nil) == valid, "\(name) \(args): \(entry.problem(args) ?? "accepted")")
        }
    }

    @Test func everyCommandIsDocumentedForModels() {
        #expect(ControlCatalog.entries.count == 46)
        #expect(!ControlCatalog.recipes.isEmpty)
        for name in ["context", "sources.list", "sources.play", "downloads.add", "episodes.list", "wait"] {
            #expect(ControlCatalog.byName[name]?.example != nil, "\(name)")
        }
        for entry in ControlCatalog.entries where entry.args.contains("source") {
            #expect(entry.name.hasPrefix("sources.") || entry.name == "downloads.add", "\(entry.name)")
        }
    }

    // MARK: Look

    @Test func targetEditsOneInterfaceWithoutSwitching() throws {
        let original = AppearanceSettings()
        let next = try AgentPreferences.applying(AgentRequest(id: "a", command: "theme.set", args: [
            "target": "fastio", "preset": "ocean", "amoled": false, "style": "compact"]), to: original)
        #expect(next.interfaceTheme == .nuvio)
        #expect(next.themePreset == "ocean" && !next.amoledEnabled && next.navBarStyle == "compact")
        #expect(next.nuvio == original.nuvio, "Nuvio's own look is untouched")
        #expect(next.activeThemePreset == original.activeThemePreset)
        #expect(throws: AgentError.self) {
            try AgentPreferences.applying(AgentRequest(id: "a", command: "theme.set", args: ["target": "fastio", "navigation": "topBar"]), to: original)
        }
        let switched = try AgentPreferences.applying(AgentRequest(id: "a", command: "theme.set", args: [
            "interface": "fastio", "target": "nuvio", "preset": "jade"]), to: original)
        #expect(switched.interfaceTheme == .fastio)
        var nuvio = switched
        nuvio.interfaceTheme = .nuvio
        #expect(nuvio.activeThemePreset == "jade" && switched.themePreset == original.themePreset)
    }

    @Test func nuvioAccentIsPerProfileAndDefaultsToWhiteOnBlack() throws {
        var first = AppearanceSettings()
        first.appearanceProfileID = UUID()
        #expect(first.activeThemePreset == "white" && first.activeAMOLED)
        let gold = try AgentPreferences.applying(AgentRequest(id: "a", command: "theme.set", args: ["preset": "gold"]), to: first)
        #expect(gold.activeThemePreset == "gold")
        var second = gold
        second.appearanceProfileID = UUID()
        #expect(second.activeThemePreset == "white", "another profile keeps its own accent")
    }

    @Test func resetRestoresOnlyTheTargetInterface() throws {
        var custom = AppearanceSettings()
        custom.appearanceProfileID = UUID()
        custom = try AgentPreferences.applying(AgentRequest(id: "a", command: "theme.set", args: [
            "target": "fastio", "colors": ["112233"], "amoled": false, "style": "classic", "glow": false]), to: custom)
        custom = try AgentPreferences.applying(AgentRequest(id: "a", command: "theme.set", args: [
            "colors": ["445566", "778899", "AABBCC"], "amoled": false, "navigation": "topBar"]), to: custom)
        let fastio = try AgentPreferences.resetting(AgentRequest(id: "a", command: "theme.reset", args: ["target": "fastio"]), custom)
        #expect(fastio.themePreset == "crimson" && fastio.customAccentColors == nil && fastio.amoledEnabled)
        #expect(fastio.navBarStyle == "adaptive" && fastio.navBarGlowEnabled && fastio.interfaceTheme == .nuvio)
        #expect(fastio.nuvio == custom.nuvio && fastio.desktopNavigationLayout == .topBar)
        let nuvio = try AgentPreferences.resetting(AgentRequest(id: "a", command: "theme.reset", args: [:]), fastio)
        #expect(nuvio.activeThemePreset == "white" && nuvio.activeCustomAccentColors == nil && nuvio.activeAMOLED)
        #expect(nuvio.desktopNavigationLayout == .sidebar && nuvio.themePreset == "crimson")
        #expect(try AgentPreferences.resetting(AgentRequest(id: "a", command: "theme.reset", args: [:]), nuvio) == nuvio)
    }

    @Test func themeReadShowsBothInterfacesAndKeepsTheOldKeys() throws {
        let look = AgentPreferences.theme(AppearanceSettings())
        for key in ["interface", "preset", "colors", "amoled", "navigation", "glow", "sounds", "style", "presets", "styles",
                    "nuvio", "fastio", "scope"] {
            #expect(look[key] != nil, "\(key)")
        }
        let fastio = try #require(look["fastio"] as? [String: Any])
        #expect(fastio["preset"] as? String == "crimson" && fastio["amoled"] as? Bool == true)
        #expect(JSONSerialization.isValidJSONObject(look))
    }

    // MARK: Text that leaves the app

    @Test func pathsAreRemovedFromFreeText() {
        let text = AgentRedactor.clean("Could not write /Users/someone/Movies/Fastio/a.mkv or ~/Movies/x at 50% 1/2")
        #expect(!text.contains("someone") && !text.contains("Movies"))
        #expect(text.contains("50%") && text.contains("1/2"))
    }

    @Test func newPreferencesAreAllowlistedWords() {
        let keys = AgentPreferences.keys
        #expect(keys.count == 43)
        for key in ["sources.sort", "sources.autoplay", "sources.cachedOnly", "sources.preferCached", "sources.startupFallback"] {
            #expect(keys.contains(key), "\(key)")
        }
    }
}
