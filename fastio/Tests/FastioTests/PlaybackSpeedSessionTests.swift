import Foundation
import Testing
@testable import Fastio

@MainActor
struct PlaybackSpeedSessionTests {
    @MainActor private final class Clock {
        var profile: UUID? = UUID()
        var uptime: TimeInterval = 50
    }

    private actor LocalCounters {
        private var reads = 0
        func sample(key: String) -> NvpOriginHealth {
            reads += 1
            let observed = reads == 3 ? "another-file" : key
            return NvpOriginHealth(["key": observed, "origin_conns": 3, "bytes_fetched": 10_000_000 * reads,
                                    "ahead_s": 6, "target_ahead_s": 120])
        }
        var count: Int { reads }
    }

    private let playing = LinkRenewalActivity(ready: true)
    private let instant = Date(timeIntervalSince1970: 1_798_000_000)

    private func store() -> (PlaybackSpeedHistory, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let date = instant
        return (PlaybackSpeedHistory(directory: root, now: { date }), root)
    }

    @Test func startupPausesSeeksAndRepeatedEventsAreNotExtraStalls() async throws {
        let (history, root) = store()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = Clock()
        let owner = try #require(clock.profile)
        let session = try #require(PlaybackSpeedSession(profileID: owner, history: history,
            startedAt: instant, currentProfile: { clock.profile }, uptime: { clock.uptime }))
        session.update(LinkRenewalActivity(buffering: true), renewer: nil)
        clock.uptime += 1.75
        session.update(playing, renewer: nil)
        let buffering = LinkRenewalActivity(ready: true, buffering: true)
        session.update(buffering, renewer: nil)
        session.update(buffering, renewer: nil)
        session.update(playing, renewer: nil)
        session.update(LinkRenewalActivity(ready: true, paused: true, buffering: true), renewer: nil)
        session.update(buffering, renewer: nil)
        session.update(playing, renewer: nil)
        session.update(LinkRenewalActivity(ready: true, seeking: true), renewer: nil)
        session.update(buffering, renewer: nil)
        session.update(playing, renewer: nil)
        session.update(buffering, renewer: nil)
        await session.finish().value
        await session.finish().value
        let result = await history.snapshot(profileID: owner)
        #expect(result.plays.count == 1)
        let play = try #require(result.plays.first)
        #expect(play.startupSeconds == 1.75)
        #expect(play.stalls == 2)
        #expect(play.medianMbps == nil)
        #expect(play.servers.isEmpty)
        #expect(play.throttleRemaining == nil)
        #expect(result.liveID == nil)
    }

    @Test func noProfileOrNoFirstFrameDoesNotCreateHistory() async throws {
        let (history, root) = store()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = UUID()
        let noOwner = PlaybackSpeedSession(profileID: nil, history: history, currentProfile: { nil })
        let stale = PlaybackSpeedSession(profileID: UUID(), history: history, currentProfile: { owner })
        #expect(noOwner == nil)
        #expect(stale == nil)
        let session = try #require(PlaybackSpeedSession(profileID: owner, history: history,
            startedAt: instant, currentProfile: { owner }))
        session.update(LinkRenewalActivity(buffering: true), renewer: nil)
        await session.finish().value
        let result = await history.snapshot(profileID: owner)
        #expect(result.plays.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func profileSwitchSealsOldPlayAndRejectsLaterValues() async throws {
        let (history, root) = store()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = Clock()
        let owner = try #require(clock.profile)
        let other = UUID()
        let session = try #require(PlaybackSpeedSession(profileID: owner, history: history,
            startedAt: instant, currentProfile: { clock.profile }, uptime: { clock.uptime }))
        session.update(playing, renewer: nil)
        let health = NvpOriginHealth(["origin_conns": 2, "bitrate_bps": 14_000_000])
        session.observe(health, mbps: 18, host: "nexus-5.eu.tb-cdn.pw")
        clock.profile = other
        session.observe(health, mbps: 99, host: "nexus-36.apac.tb-cdn.pw")
        clock.profile = owner
        session.observe(health, mbps: 200, host: "nexus-36.apac.tb-cdn.pw")
        await session.finish().value
        let old = await history.snapshot(profileID: owner)
        let new = await history.snapshot(profileID: other)
        #expect(old.plays.first?.medianMbps == 18)
        #expect(old.plays.first?.servers.count == 1)
        #expect(new.plays.isEmpty)
    }

    @Test func fallbackUsesFiveSecondWindowsAndDropsUnrelatedOrReplacedFiles() async throws {
        let (history, root) = store()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = Clock()
        let owner = try #require(clock.profile)
        let counter = LocalCounters()
        let candidate = PlaybackSpeedSession(profileID: owner, history: history,
            startedAt: instant, currentProfile: { clock.profile }, uptime: { clock.uptime },
            localStats: { await counter.sample(key: $0) })
        let session = try #require(candidate)
        #expect(session.sampleIfNeeded(cacheKey: "start", host: nil) == nil)
        session.update(playing, renewer: nil)
        for step in 0..<6 {
            clock.uptime = 50 + Double(step) * 5
            let key = step < 4 ? "start" : "pick"
            let read = try #require(session.sampleIfNeeded(cacheKey: key, host: nil))
            await read.value
            #expect(session.sampleIfNeeded(cacheKey: key, host: nil) == nil)
        }
        // 1 = baseline, 2 = rate, 3 = wrong key, 4 = baseline, 5 = new
        // file baseline, 6 = rate. No window spans the source change.
        session.update(LinkRenewalActivity(ready: true, paused: true), renewer: nil)
        clock.uptime += 20
        #expect(session.sampleIfNeeded(cacheKey: "pick", host: nil) == nil)
        session.update(playing, renewer: nil)
        await session.sampleIfNeeded(cacheKey: "pick", host: nil)?.value
        await session.finish().value
        let reads = await counter.count
        let result = await history.snapshot(profileID: owner)
        #expect(reads == 7)
        #expect(result.plays.first?.medianMbps == 16)
        #expect(result.plays.first?.samples == 2)
        #expect(result.plays.first?.lastServer?.label == "Other streams")
    }

    @Test func renewerFeedsExistingHostChoiceWithNoProbeOrSecondReader() async throws {
        let (history, root) = store()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = UUID(), date = instant
        let target = LinkRenewalTarget(cacheKey: "file", torrentID: "fixture", fileID: 2, account: "owner",
                                       profile: owner, resolveKey: nil, playbackKey: "play")
        let environment = LinkRenewalEnvironment(
            mint: { _, _, _ in Issue.record("Unexpected mint"); throw CancellationError() },
            currentAccount: { "owner" }, currentProfile: { owner },
            renew: { _, _ in Issue.record("Unexpected renewal"); return false },
            swap: { _, _ in Issue.record("Unexpected swap"); return false },
            remember: { _, _, _ in Issue.record("Unexpected link cache write") },
            stats: { Issue.record("Unexpected stats request"); return nil },
            events: { AsyncStream { $0.finish() } }, now: { date })
        let book = CDNHostMeasurements()
        let link = try #require(URL(string: "https://nexus-4.eu.tb-cdn.pw/fixture"))
        let renewer = PlaybackLinkRenewer(target: target, url: link, mintedAt: date,
                                          environment: environment, measurements: book)
        let candidate = PlaybackSpeedSession(profileID: owner, history: history,
            startedAt: date, currentProfile: { owner },
            localStats: { _ in Issue.record("A second reader must not run"); return nil })
        let session = try #require(candidate)
        renewer.update(playing)
        session.update(playing, renewer: renewer)
        #expect(session.sampleIfNeeded(cacheKey: "file", host: link.host) == nil)
        for step in 0...3 {
            let health = NvpOriginHealth(["key": "FILE", "bytes_fetched": step * 12_500_000,
                                          "origin_conns": 3, "ahead_s": 25, "target_ahead_s": 100,
                                          "bitrate_bps": 12_000_000, "origin_waits_observed": true])
            renewer.observe(health, now: Double(step) * 5)
        }
        renewer.observe(NvpOriginHealth(["key": "unrelated", "bytes_fetched": 1_000_000_000,
                                         "origin_conns": 10]), now: 20)
        renewer.observe(NvpOriginHealth(["bytes_fetched": 333_000_000, "origin_conns": 11]), now: 25)
        await session.finish().value
        renewer.stop()
        let result = await history.snapshot(profileID: owner)
        let play = try #require(result.plays.first)
        #expect(play.samples == 3)
        #expect(play.medianMbps == 20)
        #expect(play.bitrateMbps == 12)
        #expect(play.peakConnections == 3)
        #expect(play.throttleRemaining == 0)
        #expect(play.lastServer?.label == "TorBox · EU 4")
        #expect(book.median(host: link.host) == 20)
        #expect(renewer.playbackSpeed == nil)
        #expect(renewer.mints == 0)
    }
}
