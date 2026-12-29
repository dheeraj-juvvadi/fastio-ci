import CryptoKit
import Foundation
import XCTest
@testable import Fastio

/// No real cache, DiagnosticReports directory, Dock tile, network transport
/// or profile document is read or changed by this suite.
@MainActor
final class CacheDiagnosticsIconParityTests: XCTestCase {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fastio-parity-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private struct Record: Codable {
        let key: String
        let fetchedAt: Date
        let data: Data
        var schemaVersion: Int?
        var expiresAt: Date?
    }

    private func location(_ key: String, in directory: URL) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest + ".json")
    }

    @discardableResult
    private func seed(_ key: String, in directory: URL, at date: Date, schema: Int? = nil, expiry: Date? = nil) throws -> URL {
        let url = location(key, in: directory)
        let record = Record(key: key, fetchedAt: date, data: Data([7]), schemaVersion: schema, expiresAt: expiry)
        try JSONEncoder().encode(record).write(to: url, options: .atomic)
        return url
    }

    func testPruneKnowsEnvelopeAndExactNamespacesButPreservesNewerBuildsAndLegacyFallback() async throws {
        let root = try folder(), now = Date()
        let cache = ResponseCache(directory: root)
        let schema = ResponseCache.diskSchemaVersion
        let expired = now.addingTimeInterval(-1)
        let old = try [
            seed("past-envelope", in: root, at: now, schema: schema - 1),
            seed("tmdb:v0:movie/9", in: root, at: now),
            seed("scene-v0/abc/1", in: root, at: now),
            seed("timeline-v0/abc/false/1-2", in: root, at: now),
            seed("expired", in: root, at: now, schema: schema, expiry: expired)
        ]
        let future = try [
            seed("future-envelope", in: root, at: now, schema: schema + 1, expiry: expired),
            seed("tmdb:v10:future", in: root, at: now, expiry: expired),
            seed("scene-v2/abc/1", in: root, at: now, expiry: expired)
        ]
        let current = ["tmdb:v1:movie/9", "scene-v1/abc/1", "timeline-v1/abc/false/1-2", "user-v0/catalog",
                       "https://example.invalid/v0/tmdb:v0:movie/9", "https://example.invalid/scene-v0/1"]
        for key in current { try seed(key, in: root, at: now) }
        let staleCatalog = "https://example.invalid/catalog/movie/popular.json"
        try seed(staleCatalog, in: root, at: now.addingTimeInterval(-CacheKind.catalog.ttl - 30))
        for key in ["past-envelope", "tmdb:v0:movie/9", "expired", "future-envelope", "tmdb:v10:future"] {
            let ignored = await cache.lookup(key)
            XCTAssertNil(ignored, "An incompatible entry cannot be used even before the scan")
        }
        let removed = await cache.pruneDisk(now: now)
        XCTAssertEqual(removed, old.count)
        for url in old { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
        for url in future { XCTAssertTrue(FileManager.default.fileExists(atPath: url.path)) }
        for key in current + [staleCatalog] {
            let hit = await cache.lookup(key, retainInMemory: false)
            XCTAssertEqual(hit?.data, Data([7]))
        }
        let second = await cache.pruneDisk(now: now)
        XCTAssertEqual(second, 0)
    }

    func testNewEnvelopeAndLegacyExpiryBoundariesKeepCurrentMemoryAndDiskConsistent() async throws {
        let root = try folder(), cache = ResponseCache(directory: root)
        let key = "torbox:cached:example"
        await cache.store(key, data: Data([42]))
        let stored = try JSONDecoder().decode(Record.self, from: Data(contentsOf: location(key, in: root)))
        let deadline = try XCTUnwrap(stored.expiresAt)
        XCTAssertEqual(stored.schemaVersion, ResponseCache.diskSchemaVersion)
        XCTAssertEqual(deadline.timeIntervalSince(stored.fetchedAt), CacheKind.checkCached.ttl, accuracy: 0.001)
        let early = await cache.pruneDisk(now: deadline.addingTimeInterval(-1))
        XCTAssertEqual(early, 0)
        let ready = await cache.lookup(key)
        XCTAssertEqual(ready?.data, Data([42]))
        let timedOut = await cache.pruneDisk(now: deadline)
        let gone = await cache.lookup(key)
        XCTAssertEqual(timedOut, 1)
        XCTAssertNil(gone)

        let now = Date()
        let lifetimes: [(String, TimeInterval)] = [
            ("scene-v1/key/1", 86_400), ("timeline-v1/key/true/0-1", 86_400),
            ("torbox:requestdl:example", CacheKind.requestLink.ttl),
            ("title-ratings/example", CacheKind.meta.ttl), ("general", 30 * 86_400)
        ]
        for (key, lifetime) in lifetimes {
            try seed(key, in: root, at: now.addingTimeInterval(-lifetime - 1))
            try seed(key + "fresh", in: root, at: now.addingTimeInterval(-lifetime + 10))
        }
        let legacy = await cache.pruneDisk(now: now)
        XCTAssertEqual(legacy, lifetimes.count)
        for (key, _) in lifetimes {
            XCTAssertFalse(FileManager.default.fileExists(atPath: location(key, in: root).path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: location(key + "fresh", in: root).path))
        }
        let old = now.addingTimeInterval(-CacheKind.streams.ttl - 1)
        let listing = try seed("https://addon.invalid/base/stream/series/tt1.json?season=1", in: root, at: old)
        let other = try seed("https://addon.invalid/catalog/movie/popular.json?search=/stream/movie/tt1.json", in: root, at: old)
        let pruned = await cache.pruneDisk(now: now)
        XCTAssertEqual(pruned, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: listing.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    func testPruningNeverFollowsLinksOrDeletesUnknownPayloadsAndSubdirectories() async throws {
        let root = try folder(), external = try folder(), now = Date()
        let fm = FileManager.default
        let target = try seed("link", in: external, at: now, schema: 0)
        let link = location("link", in: root)
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        let nested = location("nested", in: root)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        let child = try seed("child", in: nested, at: now, schema: 0)
        let wrongName = location("wrong-key", in: root)
        try fm.copyItem(at: target, to: wrongName)
        let unrelated = root.appendingPathComponent("preferences-v0.json")
        try fm.copyItem(at: target, to: unrelated)
        let malformed = location("broken", in: root)
        try Data("{".utf8).write(to: malformed)
        let count = await ResponseCache(directory: root).pruneDisk(now: now)
        XCTAssertEqual(count, 0)
        for url in [link, target, nested, child, wrongName, unrelated, malformed] {
            XCTAssertTrue(fm.fileExists(atPath: url.path))
        }
        let redirect = root.appendingPathComponent("redirect")
        try fm.createSymbolicLink(at: redirect, withDestinationURL: external)
        let redirected = await ResponseCache(directory: redirect).pruneDisk(now: now)
        XCTAssertEqual(redirected, 0)
        XCTAssertTrue(fm.fileExists(atPath: target.path))
    }

    func testConcurrentRefreshWinsOverExpiryScan() async throws {
        let root = try folder(), cache = ResponseCache(directory: root)
        let now = Date()
        for index in 0..<32 { try seed("row-\(index)", in: root, at: now, schema: 0) }
        async let scan = cache.pruneDisk(now: now)
        for index in 0..<32 { await cache.store("row-\(index)", data: Data([9]), retainInMemory: false) }
        _ = await scan
        for index in 0..<32 {
            let hit = await cache.lookup("row-\(index)", retainInMemory: false)
            XCTAssertEqual(hit?.data, Data([9]))
        }
    }

    func testSizeBudgetProtectsActiveResponsesAndIgnoresUnrelatedFiles() async throws {
        let root = try folder(), cache = ResponseCache(directory: root)
        let now = Date(), fm = FileManager.default
        let active = try seed("resident", in: root, at: now.addingTimeInterval(-30))
        let idle = try seed("idle", in: root, at: now.addingTimeInterval(-20))
        let latest = try seed("latest", in: root, at: now.addingTimeInterval(-10))
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-30)], ofItemAtPath: active.path)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-20)], ofItemAtPath: idle.path)
        let unrelated = root.appendingPathComponent("unrelated.json")
        try Data(repeating: 1, count: 10_000).write(to: unrelated)
        let hit = await cache.lookup("resident")
        XCTAssertNotNil(hit)
        let cap = try Int64(Data(contentsOf: active).count + Data(contentsOf: latest).count)
        let removed = await cache.pruneDisk(now: now, cap: cap)
        XCTAssertEqual(removed, 1)
        XCTAssertFalse(fm.fileExists(atPath: idle.path))
        XCTAssertTrue(fm.fileExists(atPath: unrelated.path))
        await cache.evictMemory()
        for key in ["resident", "latest"] {
            let preserved = await cache.lookup(key)
            XCTAssertEqual(preserved?.data, Data([7]))
        }
    }

    private let epoch = Date(timeIntervalSince1970: 1_755_000_000)

    private func launch(in root: URL, after seconds: TimeInterval, pid: Int32 = 4_000_001) -> NativeLaunchDiagnostics {
        NativeLaunchDiagnostics(marker: root.appendingPathComponent("running.json"),
                                reports: root.appendingPathComponent("reports", isDirectory: true),
                                run: .init(pid: pid, startedAt: epoch.addingTimeInterval(seconds)))
    }

    private func report(pid: Int32 = 4_000_001, process: String = "fastio", bundle: String = "com.fastio.app",
                        signal: String = "SIGSEGV", type: String = "309") -> String {
        """
        {"bundleID":"\(bundle)","bug_type":"\(type)","name":"Secret Movie"}
        {"pid":\(pid),"procName":"\(process)","procPath":"/Users/private/Secret Movie",
         "bundleInfo":{"CFBundleIdentifier":"\(bundle)"},
         "exception":{"type":"EXC_BAD_ACCESS","signal":"\(signal)","reason":"https://private.invalid/play?token=redact"},
         "asi":{"credentials":"Bearer private","title":"Secret Movie"}}
        """
    }

    @discardableResult
    private func writeReport(_ content: String, to launch: NativeLaunchDiagnostics, name: String = "fastio-01.ips",
                             after seconds: TimeInterval = 30) throws -> URL {
        try FileManager.default.createDirectory(at: launch.reports, withIntermediateDirectories: true)
        let file = launch.reports.appendingPathComponent(name)
        try Data(content.utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: epoch.addingTimeInterval(seconds)], ofItemAtPath: file.path)
        return file
    }

    func testCleanExitUncleanExitAndMarkerOwnership() throws {
        let root = try folder()
        let first = launch(in: root, after: 0)
        XCTAssertNil(first.recordLaunch())
        let raw = try Data(contentsOf: first.marker)
        let marker = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        XCTAssertEqual(Set(marker.keys), ["pid", "startedAt"])
        let attrs = try FileManager.default.attributesOfItem(atPath: first.marker.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        first.finish()
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.marker.path))

        let second = launch(in: root, after: 60), third = launch(in: root, after: 90)
        XCTAssertNil(second.recordLaunch())
        let previous = try XCTUnwrap(third.recordLaunch())
        XCTAssertEqual(previous, second.run)
        XCTAssertEqual(third.summary(for: previous), .interrupted)
        second.finish()
        XCTAssertTrue(FileManager.default.fileExists(atPath: third.marker.path), "A late shutdown cannot remove a new launch")
        third.finish()
        XCTAssertNil(launch(in: root, after: 120).recordLaunch())
    }

    func testBadMarkerAndRunningOwnerDoNotProduceFalseCrashes() throws {
        let root = try folder()
        let live = launch(in: root, after: 0, pid: ProcessInfo.processInfo.processIdentifier)
        try Data("invalid".utf8).write(to: live.marker)
        XCTAssertNil(live.recordLaunch())
        let second = launch(in: root, after: 60)
        XCTAssertNil(second.recordLaunch())
        second.finish()
        let current = try JSONDecoder().decode(NativeLaunchDiagnostics.Marker.self, from: Data(contentsOf: live.marker))
        XCTAssertEqual(current, live.run)
        live.finish()
    }

    func testNativeReportOnlyExposesAllowlistedSignalAndDoesNotMutateTheSystemReport() throws {
        let root = try folder()
        let first = launch(in: root, after: 0), second = launch(in: root, after: 60)
        XCTAssertNil(first.recordLaunch())
        let source = report()
        let url = try writeReport(source, to: second)
        let previous = try XCTUnwrap(second.recordLaunch())
        let summary = second.summary(for: previous)
        XCTAssertEqual(summary, .crash(.segmentation))
        XCTAssertTrue(summary.text.contains("SIGSEGV"))
        for privateText in ["private", "Users", "Secret Movie", "token", "https:", "Bearer", "4000001", url.lastPathComponent] {
            XCTAssertFalse(summary.text.contains(privateText))
        }
        XCTAssertEqual(try Data(contentsOf: url), Data(source.utf8))
        try writeReport(report(signal: "SIGSEGV /Users/private"), to: second)
        let unsafeCode = second.summary(for: previous)
        XCTAssertEqual(unsafeCode, .crash(nil))
        XCTAssertFalse(unsafeCode.text.contains("private"))
        second.finish()
        let third = launch(in: root, after: 90)
        XCTAssertNil(third.recordLaunch(), "A crash already seen is not reported at every launch")
        third.finish()
    }

    func testNativeReportsRequireExactProcessBundleKindAndTimeAndRejectSymlinks() throws {
        let root = try folder(), outside = try folder()
        let previous = launch(in: root, after: 0).run, next = launch(in: root, after: 60)
        try writeReport(report(pid: 8), to: next, name: "fastio-a.ips")
        try writeReport(report(process: "fastio-recs-worker"), to: next, name: "fastio-b.ips")
        try writeReport(report(bundle: "another.app"), to: next, name: "fastio-c.ips")
        try writeReport(report(type: "288"), to: next, name: "fastio-d.ips")
        try writeReport(report(), to: next, name: "fastio-e.ips", after: -1)
        try writeReport(report(), to: next, name: "fastio-f.ips", after: 61)
        try writeReport(report(), to: next, name: "another-01.ips")
        try writeReport("{", to: next, name: "fastio-g.ips")
        let foreign = try writeReport(report(), to: launch(in: outside, after: 60))
        try FileManager.default.createSymbolicLink(at: next.reports.appendingPathComponent("fastio-h.ips"),
                                                   withDestinationURL: foreign)
        XCTAssertEqual(next.summary(for: previous), .interrupted)
        let legacy = """
        Process:               Fastio [4000001]
        Path:                  /Users/private/Secret Movie
        Identifier:            com.fastio.app
        Exception Type:        EXC_CRASH (SIGABRT)
        Application Specific Information: Bearer private
        """
        try writeReport(legacy, to: next, name: "Fastio_legacy.crash", after: 50)
        let summary = next.summary(for: previous)
        XCTAssertEqual(summary, .crash(.abort))
        XCTAssertFalse(summary.text.contains("private"))
    }

    func testLaunchSummaryWorksWithoutEndpointAndNeverJoinsConsentedReportingQueue() async throws {
        for (configured, enabled) in [(false, false), (true, false), (true, true)] {
            let root = try folder()
            let first = launch(in: root, after: 0), next = launch(in: root, after: 60)
            XCTAssertNil(first.recordLaunch())
            try writeReport(report(), to: next)
            let file = root.appendingPathComponent("publisher.json")
            var calls = 0
            let app = CrashReporting(endpoint: configured ? URL(string: "https://publisher.invalid/reports") : nil,
                                     file: file, localDiagnostics: next, send: { _ in
                calls += 1
                return .init(status: 200)
            })
            app.start()
            if enabled { app.setEnabled(true) }
            app.start()
            for _ in 0..<200 {
                if app.previousRun != nil { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(app.previousRun, .crash(.segmentation))
            XCTAssertEqual(app.enabled, enabled)
            if enabled {
                let state = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
                XCTAssertEqual((state["pending"] as? [Any])?.count, 0)
                XCTAssertEqual((state["seen"] as? [Any])?.count, 0)
            } else {
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            }
            XCTAssertEqual(calls, 0)
            app.dismissPreviousRun()
            XCTAssertNil(app.previousRun)
            app.setEnabled(false)
            next.finish()
        }
    }

    func testSingleObjectReportsAndForcedShutdownAreDistinguished() throws {
        let root = try folder()
        let previous = launch(in: root, after: 0).run, next = launch(in: root, after: 60)
        func singleObject(_ signal: String) -> String {
            let body = report(signal: signal).split(separator: "\n", maxSplits: 1)[1]
            return body.replacingOccurrences(of: "\n", with: "") + "\n"
        }
        try writeReport(singleObject("SIGTRAP"), to: next)
        XCTAssertEqual(next.summary(for: previous), .crash(.trap))
        try writeReport(singleObject("SIGKILL"), to: next)
        XCTAssertEqual(next.summary(for: previous), .interrupted)
        let large = try writeReport(singleObject("SIGSEGV"), to: next)
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: 4 * 1024 * 1024 + 1)
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: epoch.addingTimeInterval(30)], ofItemAtPath: large.path)
        XCTAssertEqual(next.summary(for: previous), .interrupted)
    }

    func testIconRestoresLatestChoiceAfterMarketingOrBuildVersionChangesAndRetriesFailure() throws {
        let suite = "fastio-icon-test-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var document = AppData()
        document.appearance.dockIcon = .jade
        let restored = try JSONDecoder().decode(AppData.self, from: JSONEncoder().encode(document))
        var applied: [DockIconStyle] = []
        func apply(_ value: DockIconStyle) -> Bool { applied.append(value); return true }
        let first = AppIconRestoration(defaults: defaults)
        XCTAssertTrue(first.restore(restored.appearance.dockIcon, version: "0.1.45", build: "8", apply: apply))
        let next = AppIconRestoration(defaults: defaults)
        XCTAssertFalse(next.restore(.jade, version: "0.1.45", build: "8", apply: apply))
        XCTAssertTrue(next.restore(.amber, version: "0.1.45", build: "9", apply: apply))
        XCTAssertFalse(next.restore(.midnight, version: "0.1.46", build: "9") { _ in false })
        XCTAssertTrue(next.restore(.midnight, version: "0.1.46", build: "9", apply: apply))
        XCTAssertTrue(next.restore(.standard, version: "0.1.46", build: "10", apply: apply))
        XCTAssertEqual(applied, [.jade, .amber, .midnight, .standard])
        let unknown = try JSONDecoder().decode(AppearanceSettings.self, from: Data(#"{"dockIcon":"removed"}"#.utf8))
        XCTAssertEqual(unknown.dockIcon, .standard)
    }

    func testOptionalHomeMetadataNormalizesAliasesAndOnlyEncodesCanonicalKeys() throws {
        func decode(_ text: String) throws -> MediaItem {
            try JSONDecoder().decode(MediaItem.self, from: Data(text.utf8))
        }
        let legacy = try decode(#"{"id":"a"}"#)
        let make = MediaItem.init(id:type:name:year:poster:background:logo:description:rating:genres:releaseInfo:runtime:videos:)
        XCTAssertEqual(make("a", .movie, "a", nil, nil, nil, nil, nil, nil, nil, nil, nil, nil), legacy)
        XCTAssertNil(legacy.status)
        XCTAssertNil(legacy.ageRating)
        XCTAssertNil(legacy.language)
        let alternate = try decode(#"{"id":"b","status":" Returning Series ","ageRating":{},"certification":12,"language":" ","originalLanguage":false,"original_language":" ja "}"#)
        XCTAssertEqual(alternate.status, "Returning Series")
        XCTAssertEqual(alternate.ageRating, "12")
        XCTAssertEqual(alternate.language, "ja")
        let current = try decode(#"{"id":"c","ageRating":"PG","certification":"R","language":"es","originalLanguage":"fr","original_language":"it"}"#)
        XCTAssertEqual(current.ageRating, "PG")
        XCTAssertEqual(current.language, "es")
        let messy = try decode(#"{"id":"d","status":[],"ageRating":null,"certification":false,"originalLanguage":"de","original_language":"it"}"#)
        XCTAssertNil(messy.status)
        XCTAssertNil(messy.ageRating)
        XCTAssertEqual(messy.language, "de")
        let bytes = try JSONEncoder().encode(alternate)
        let encoded = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(encoded["ageRating"] as? String, "12")
        XCTAssertEqual(encoded["language"] as? String, "ja")
        XCTAssertNil(encoded["originalLanguage"])
        XCTAssertNil(encoded["original_language"])
        XCTAssertNil(encoded["certification"])
        XCTAssertEqual(try JSONDecoder().decode(MediaItem.self, from: bytes), alternate)
    }

    func testPlaybackOptionsSupportLegacyAndPartialDataAndRemainProfileScoped() throws {
        for json in [#"{"preferQuality":"720p"}"#, #"{"preferQuality":"720p","desktopOptions":false}"#] {
            let item = try JSONDecoder().decode(PlaybackSettings.self, from: Data(json.utf8))
            XCTAssertEqual(item.desktopOptions, .init())
            XCTAssertEqual(item.preferQuality, "720p")
        }
        let raw = #"{"desktopOptions":{"streamDisplay":{"showSizeBadges":false,"placement":"unknown","showAddonLogo":false,"showInPlayer":true}}}"#
        var settings = try JSONDecoder().decode(PlaybackSettings.self, from: Data(raw.utf8))
        let display = settings.desktopOptions.streamDisplay
        XCTAssertFalse(display.showSizeBadges)
        XCTAssertFalse(display.showAddonLogo)
        XCTAssertTrue(display.showInPlayer)
        XCTAssertEqual(display.placement, NuvioStreamDisplay().placement)
        settings.desktopOptions.streamDisplay.placement = .top
        settings.desktopOptions.streamDisplay.groups = [.audio, .codec]
        let document = AppData(perProfile: ["A": ProfileData(playback: settings), "B": ProfileData()])
        let saved = try JSONDecoder().decode(AppData.self, from: JSONEncoder().encode(document))
        XCTAssertEqual(saved.perProfile["A"]?.playback.desktopOptions, settings.desktopOptions)
        XCTAssertEqual(saved.perProfile["B"]?.playback.desktopOptions, NuvioPlaybackOptions())
    }

    func testDesktopBadgesPreferLiveFactsAndFilterURLsLocallyWithoutStoringSignedLinks() throws {
        let raw = #"{"fusionBadgeURLs":["https://media.invalid/","https://user@site.invalid","https://site.invalid/private","https://site.invalid/?private","file:///Users/private"]}"#
        var display = try JSONDecoder().decode(NuvioStreamDisplay.self, from: Data(raw.utf8))
        XCTAssertEqual(display.fusionBadgeURLs, ["https://media.invalid"])
        XCTAssertTrue(display.allowsBadges(for: URL(string: "https://media.invalid/film?private")))
        XCTAssertFalse(display.allowsBadges(for: URL(string: "https://media.invalid.example/film")))
        XCTAssertFalse(display.allowsBadges(for: nil))
        let live = DetailSourceFacts(Stream(title: "1080p AVC AAC"))
        let release = DetailSourceFacts(Stream(title: "2160p BluRay HDR10 HEVC Atmos"))
        XCTAssertEqual(display.badges(for: live, fallback: release), ["1080p", "Blu-ray", "HDR10", "AVC", "AAC"])
        display.groups = [.codec, .range]
        XCTAssertEqual(display.badges(for: live, fallback: release), ["HDR10", "AVC"])
        XCTAssertTrue(display.badges(for: DetailSourceFacts(Stream(title: "Secret Movie"))).isEmpty)
        XCTAssertNil(StreamTitleParser.sizeBytes(in: "999999999999999999999999999999999 GB"))
        XCTAssertEqual(StreamTitleParser.sizeBytes(in: "14.2 GB"), 14_200_000_000)
    }

    func testDesktopSearchTargetsCatalogsPlaybackDisplayAndLocalMaintenance() throws {
        let index = SettingsSearchIndex.desktopIndex
        func page(_ title: String) throws -> NuvioSettingsPage {
            let row = try XCTUnwrap(index.first { $0.title == title })
            return NuvioSettingsPage(search: row)
        }
        XCTAssertEqual(NuvioSettingsPage.catalogs.category, .media)
        XCTAssertEqual(NuvioSettingsPage.catalogs.parent, .route(.contentDiscovery))
        XCTAssertEqual(NuvioSettingsPage.catalogs.title, "Catalogs")
        for title in ["Catalogs", "Follow addons order", "Custom title", "Use as hero source"] {
            XCTAssertEqual(try page(title), .catalogs, title)
        }
        let dynamic = SettingsSearchEntry(id: "home-shelf-fake", title: "Test", subtitle: "", context: "Home",
                                          systemImage: "house", route: .home)
        XCTAssertEqual(NuvioSettingsPage(search: dynamic), .catalogs)
        XCTAssertEqual(ServiceSettingsSearch.target(for: dynamic), dynamic.id)
        XCTAssertEqual(try page("Hero Catalogs"), .route(.home))
        for title in ["Autoplay", "Filters", "Clear filters", "Wait for sources", "Preferred quality",
                      "Stream selection", "Stream selection and autoplay", "Prefer cached streams",
                      "Maximum results per addon", "Hide resolutions", "Required language tag"] {
            XCTAssertEqual(try page(title), .playback(.streamSelection), title)
        }
        for title in ["Addon logo", "Size badges", "Badge position", "Fusion badge URLs", "Show in player"] {
            XCTAssertEqual(try page(title), .route(.streams), title)
        }
        XCTAssertEqual(try page("Show loading overlay"), .playback(.interface))
        XCTAssertEqual(try page("Decoder priority"), .playback(.video))
        XCTAssertEqual(try page("Decode threads"), .playback(.video))
        XCTAssertEqual(try page("Diagnostics"), .maintenance)
        XCTAssertEqual(try page("Export diagnostics"), .maintenance)
        XCTAssertEqual(try page("Include player log in export"), .maintenance)
        XCTAssertEqual(try page("Remove expired responses"), .maintenance)
        XCTAssertFalse(index.contains { $0.id == "stream-background" || $0.title == "Stream background" })
    }
}
