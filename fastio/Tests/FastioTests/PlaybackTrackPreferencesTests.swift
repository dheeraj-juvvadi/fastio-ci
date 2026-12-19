import XCTest
@testable import Fastio

final class PlaybackTrackPreferencesTests: XCTestCase {
    func testDeviceOriginalNoneAndForcedArePoliciesRatherThanLanguageCodes() {
        var p = PlaybackSettings()
        p.preferredAudioLanguage = "original"; p.secondaryPreferredAudioLanguage = "fr"
        p.preferredSubtitleLanguage = "none"; p.secondaryPreferredSubtitleLanguage = ""
        let selected = PlaybackTrackPreferences.options(p, device: ["en-US"], original: "ja")
        XCTAssertEqual(selected["alang"], "ja,jpn,fr,fra")
        XCTAssertEqual(selected["sid"], "no")
        p.preferredAudioLanguage = "device"; p.preferredSubtitleLanguage = "forced"
        let forced = PlaybackTrackPreferences.options(p, device: ["fr-CA", "fr"])
        XCTAssertEqual(forced["alang"], "fr-ca,fr,fra")
        XCTAssertEqual(forced["subs-fallback-forced"], "always")
        XCTAssertEqual(forced["sid"], "auto")
        p.preferredSubtitleLanguage = "none"; p.secondaryPreferredSubtitleLanguage = "fi"
        XCTAssertEqual(PlaybackTrackPreferences.options(p)["slang"], "fi,fin")
    }

    func testDeviceDelayAndDownmixAreIsolatedAndPersistWithOtherSettings() throws {
        var p = PlaybackSettings()
        p.trackPreferences.downmix = true
        p.trackPreferences.layout = .fiveOne
        p.trackPreferences.maintainVolume = false
        p.trackPreferences.rememberDeviceDelay = true
        p.trackPreferences.remember(delay: 0.21, output: "headset")
        p.trackPreferences.remember(delay: -0.13, output: "speakers")
        let restored = try JSONDecoder().decode(PlaybackSettings.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(restored.trackPreferences.delay(for: "headset"), 0.20, accuracy: 0.0001)
        XCTAssertEqual(restored.trackPreferences.delay(for: "speakers"), -0.15, accuracy: 0.0001)
        XCTAssertEqual(restored.trackPreferences.delay(for: "unknown"), 0)
        XCTAssertTrue(PlaybackTrackPreferences.options(restored)["audio-channels"]?.hasPrefix("5.1,") == true)
        XCTAssertEqual(PlaybackTrackPreferences.options(restored)["audio-normalize-downmix"], "yes")
        p.trackPreferences.rememberDeviceDelay = false
        XCTAssertEqual(p.trackPreferences.delay(for: "speakers"), 0)
        p.trackPreferences.downmix = false
        XCTAssertEqual(PlaybackTrackPreferences.options(p)["audio-channels"], "auto-safe")
        let old = try JSONDecoder().decode(PlaybackSettings.self, from: Data(#"{"preferredAudioLanguage":"de"}"#.utf8))
        XCTAssertEqual(old.preferredAudioLanguage, "de"); XCTAssertFalse(old.trackPreferences.downmix)
    }

    @MainActor func testStartupFailureAndFirstFrameDisarmAlternates() async {
        var attempts = 0, started = 0, timeout = 0
        let guardrail = AutomaticSourceStartup()
        guardrail.arm(seconds: 5, retry: { attempts += 1; return true }, success: { started += 1 }, expired: { timeout += 1 })
        XCTAssertTrue(guardrail.failed()); XCTAssertFalse(guardrail.failed())
        guardrail.arm(seconds: 5, retry: { attempts += 1; return true }, success: { started += 1 }, expired: { timeout += 1 })
        guardrail.started(); guardrail.started()
        XCTAssertFalse(guardrail.failed())
        XCTAssertEqual(attempts, 1); XCTAssertEqual(started, 1); XCTAssertEqual(timeout, 0)
    }

    @MainActor func testExpiryOnlyAffectsCurrentAttempt() async {
        var attempted = 0, expired = 0
        let guardrail = AutomaticSourceStartup(wait: { _ in await Task.yield() })
        guardrail.arm(seconds: 20, retry: { attempted += 1; return true }, success: {}, expired: { expired += 1 })
        guardrail.cancel()
        guardrail.arm(seconds: 20, retry: nil, success: {}, expired: { expired += 1 })
        for _ in 0..<200 { if expired > 0 { break }; await Task.yield() }
        XCTAssertEqual(attempted, 0); XCTAssertEqual(expired, 1)
    }

    func testAutoplayProviderScopeNeverHidesManualRowsOrEscapesRegexOnRetry() {
        let a = UUID(), b = UUID()
        let addon = ScoredStream(stream: .init(url: "https://example.invalid/a", title: "Wanted"), addonName: "Addon", addonLogo: nil, addonID: a)
        let plugin = ScoredStream(stream: .init(url: "https://example.invalid/b", title: "Wanted"), addonName: "Plugin", addonLogo: nil, addonID: b, providerKind: .plugin)
        let server = ScoredStream(stream: .init(url: "https://example.invalid/c", title: "Other"), addonName: "Server", addonLogo: nil, providerKind: .server)
        var p = StreamSelectionSettings(); p.autoplayMode = .regexMatch; p.autoplayRegex = "Wanted"; p.sourceScope = .plugins
        let rows = [server, addon, plugin, plugin]
        XCTAssertEqual(StreamSelectionProjection.autoplayCandidates(rows, selection: p).map(\.id), [plugin.id])
        XCTAssertTrue(p.includes(addon)); XCTAssertTrue(p.includes(server))
        p.autoplayPluginIDs = []
        XCTAssertNil(StreamSelectionProjection.autoplayCandidate(rows, selection: p))
        p.sourceScope = .all; p.autoplayPluginIDs = [b]; p.autoplayAddonIDs = [a]
        XCTAssertEqual(StreamSelectionProjection.autoplayCandidates(rows, selection: p).map(\.id), [addon.id, plugin.id])
        p.autoplayMode = .manual
        XCTAssertTrue(StreamSelectionProjection.autoplayCandidates(rows, selection: p).isEmpty)
        p.maximumAttempts = 20; p.startupTimeout = 1
        XCTAssertEqual(p.maximumAttempts, 10); XCTAssertEqual(p.startupTimeout, 5)
    }

    func testTrackSettingsDriveRealMpvWithLocalMultitrackMedia() throws {
        let ffmpeg = "/opt/homebrew/bin/ffmpeg", mpv = "/opt/homebrew/bin/mpv"
        guard FileManager.default.isExecutableFile(atPath: ffmpeg), FileManager.default.isExecutableFile(atPath: mpv) else {
            throw XCTSkip("Local ffmpeg and mpv are needed for this smoke test.")
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: "fastio-tracks-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func run(_ executable: String, _ args: [String]) throws -> String {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: executable); process.arguments = args
            process.environment = ["PATH": "/usr/bin:/bin:/opt/homebrew/bin", "HOME": directory.path,
                                   "TMPDIR": directory.path, "LC_ALL": "C"]
            process.currentDirectoryURL = directory
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = pipe; process.standardError = pipe
            try process.run()
            let result = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, "Local fixture process failed")
            return result
        }
        try "1\n00:00:00,000 --> 00:00:03,000\n[sound] Hello\n".write(to: directory.appending(path: "text.srt"), atomically: true, encoding: .utf8)
        _ = try run(ffmpeg, ["-v","error","-nostdin","-f","lavfi","-i","color=size=160x90:rate=12:duration=3",
            "-f","lavfi","-i","anullsrc=r=48000:cl=5.1","-f","lavfi","-i","anullsrc=r=48000:cl=stereo",
            "-i","text.srt","-i","text.srt","-map","0:v","-map","1:a","-map","2:a","-map","3:s","-map","4:s",
            "-c:v","libx264","-preset","ultrafast","-c:a","aac","-c:s","srt","-metadata:s:a:0","language=eng",
            "-metadata:s:a:1","language=fra","-metadata:s:s:0","language=eng","-metadata:s:s:1","language=eng",
            "-disposition:s:0","default","-disposition:s:1","forced","-t","3","fixture.mkv"])
        func observed(_ p: PlaybackSettings) throws -> String {
            let options = PlaybackTrackPreferences.options(p, device: ["fr"], original: "en")
                .filter { !$0.key.hasPrefix("user-data/") }.map { "--" + $0.key + "=" + $0.value }
            return try run(mpv, ["--no-config","--load-scripts=no","--vo=null","--ao=null","--frames=2",
                "--term-playing-msg=FASTIO|\u{24}{current-tracks/audio/lang}|\u{24}{current-tracks/sub/forced}|\u{24}{audio-out-params/channel-count}|\u{24}{sub-filter-sdh}|\u{24}{sid}"]
                + options + ["fixture.mkv"])
        }
        var p = PlaybackSettings(); p.preferredAudioLanguage = "original"; p.preferredSubtitleLanguage = "en"
        p.trackPreferences.forcedWhenAudioMatches = true; p.trackPreferences.downmix = true; p.trackPreferences.stripSDH = true
        XCTAssertTrue(try observed(p).contains("FASTIO|eng|yes|2|yes|"))
        p.preferredAudioLanguage = "device"; p.preferredSubtitleLanguage = "none"
        p.trackPreferences.layout = .fiveOne // stereo input stays stereo under a surround ceiling
        let none = try observed(p)
        XCTAssertTrue(none.contains("FASTIO|fra|") && none.contains("|2|yes|no"))
        p.preferredSubtitleLanguage = "forced"; p.secondaryPreferredSubtitleLanguage = "en"
        XCTAssertTrue(try observed(p).contains("FASTIO|fra|yes|2|yes|"))
    }
}
