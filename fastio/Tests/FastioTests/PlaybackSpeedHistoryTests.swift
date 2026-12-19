import Foundation
import Testing
@testable import Fastio

struct PlaybackSpeedHistoryTests {
    private let date = Date(timeIntervalSince1970: 1_800_000_000)
    private let owner = UUID()
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private var file: URL {
        root.appendingPathComponent("profiles/\(owner.uuidString)/playback-speeds-v1.json")
    }

    private func store() -> PlaybackSpeedHistory {
        let fixed = date
        return PlaybackSpeedHistory(directory: root, now: { fixed })
    }

    private func entry(age: TimeInterval = 10, mbps: Double = 25) -> PlaybackSpeedPlay {
        let server = PlaybackSpeedServer(host: "nexus-1.apac.tb-cdn.pw")
        var play = PlaybackSpeedPlay(id: UUID(), startedAt: date.addingTimeInterval(-age), startupSeconds: 1.75)
        play.samples = 1
        play.medianMbps = mbps
        play.lastServer = server
        play.servers = [PlaybackSpeedRate(server: server, mbps: mbps)]
        return play
    }

    @Test func diskRoundTripIsProfileScopedAndNeverRewritesOldSettings() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let settings = root.appendingPathComponent("settings.json")
        let old = Data(#"{"profiles":[],"unrelated":true}"#.utf8)
        try old.write(to: settings)
        let history = store()
        let first = entry(age: 120)
        let other = UUID()
        await history.record(first, profileID: owner)
        await history.record(entry(age: 50, mbps: 40), profileID: other)
        let restored = store()
        let a = await restored.snapshot(profileID: owner)
        let b = await restored.snapshot(profileID: other)
        #expect(a.plays == [first])
        #expect(b.plays.first?.medianMbps == 40)
        #expect(a.problem == nil)
        await restored.clearCompleted(profileID: owner)
        let fresh = store()
        let empty = await fresh.snapshot(profileID: owner)
        let retained = await fresh.snapshot(profileID: other)
        #expect(empty.plays.isEmpty)
        #expect(retained.plays == b.plays)
        let untouched = try Data(contentsOf: settings)
        #expect(untouched == old)
    }

    @Test func readingCapsDeduplicatesAndRejectsBadOrExpiredRecords() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let size = PlaybackSpeedHistory.limit
        var rows = (1...(size + 6)).map { entry(age: Double($0), mbps: Double($0)) }
        rows.append(rows[0])
        rows.append(entry(age: -30))
        rows.append(entry(age: PlaybackSpeedHistory.lifetime + 1))
        rows.append(entry(age: 0, mbps: -1))
        var corrupt = entry(age: 0)
        corrupt.stalls = Int.max
        rows.append(corrupt)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode(rows.reversed().map { $0 }).write(to: file)
        let snapshot = await store().snapshot(profileID: owner)
        #expect(snapshot.plays.count == size)
        #expect(Set(snapshot.plays.map(\.id)).count == size)
        #expect(snapshot.plays.first?.medianMbps == 1)
        #expect(snapshot.plays.last?.medianMbps == Double(size))
        #expect(snapshot.savedCount == size)
    }

    @Test func noLinksHostsArbitraryLabelsOrCacheKeysReachTheFile() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let health = NvpOriginHealth(["key": "private-file-key", "origin_conns": 2,
                                      "origin_down": ["reason": "private-provider-response"]])
        var accumulator = PlaybackSpeedAccumulator(id: UUID(), startedAt: date, startupSeconds: 1)
        let hosts = [
            "https://nexus-170.apac.tb-cdn.pw/private-path?key=redact-me",
            "redact-me@private-host.example", "private-node.unknown-label.tb-cdn.pw",
            "nexus-170.apac.tb-cdn.pw", "nexus-3.eu.tb-cdn.pw:8080"
        ]
        for host in hosts {
            let sample = PlaybackSpeedObservation(health, mbps: 16, server: PlaybackSpeedServer(host: host))
            accumulator.append(PlaybackSpeedUpdate(startupSeconds: 1, stalls: 0, playing: true, observation: sample))
        }
        let history = store()
        await history.record(accumulator.summary(), profileID: owner)
        let contents = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        for marker in ["http", "private", "redact-me", "tb-cdn", "unknown-label", "8080", "nexus-"] {
            #expect(!contents.contains(marker))
        }
        #expect(PlaybackSpeedServer(host: hosts[0]).label == "Other streams")
        #expect(PlaybackSpeedServer(host: hosts[2]).label == "TorBox")
        #expect(PlaybackSpeedServer(host: hosts[3]).label == "TorBox · APAC 170")
        #expect(PlaybackSpeedServer(host: "NEXUS-170.APAC.TB-CDN.PW.") == PlaybackSpeedServer(host: hosts[3]))
    }

    @Test func expiryAndDeduplicationDoNotDependOnTheCountLimit() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let history = store()
        let recent = entry(age: 3)
        await history.record(recent, profileID: owner)
        await history.record(recent, profileID: owner)
        await history.record(entry(age: PlaybackSpeedHistory.lifetime + 1), profileID: owner)
        await history.record(entry(age: -1), profileID: owner)
        let snapshot = await history.snapshot(profileID: owner)
        #expect(snapshot.plays == [recent])
        let tomorrow = date.addingTimeInterval(PlaybackSpeedHistory.lifetime)
        let later = PlaybackSpeedHistory(directory: root, now: { tomorrow })
        let expired = await later.snapshot(profileID: owner)
        #expect(expired.plays.isEmpty)
        let restored = await store().snapshot(profileID: owner)
        #expect(restored.plays.isEmpty)
    }

    @Test func malformedOrOversizedFileIsNotSilentlyOverwritten() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        for data in [Data("broken".utf8), Data(repeating: 0, count: PlaybackSpeedHistory.byteLimit + 1)] {
            try data.write(to: file)
            let history = store()
            let initial = await history.snapshot(profileID: owner)
            #expect(initial.problem == .read)
            #expect(initial.plays.isEmpty)
            await history.record(entry(), profileID: owner)
            let next = await history.snapshot(profileID: owner)
            #expect(next.plays.count == 1)
            #expect(next.problem == .read)
            let untouched = try Data(contentsOf: file)
            #expect(untouched == data)
            await history.clearCompleted(profileID: owner)
            let cleared = await history.snapshot(profileID: owner)
            #expect(cleared.problem == nil)
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
    }

    @Test func deletionDropsLiveAndLateWritesWithoutTouchingSiblingStores() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let history = store()
        await history.record(entry(), profileID: owner)
        let sibling = file.deletingLastPathComponent().appendingPathComponent("track-choices.json")
        try Data("keep".utf8).write(to: sibling)
        let stream = await history.snapshots(profileID: owner)
        var observer = stream.makeAsyncIterator()
        let initial = await observer.next()
        #expect(initial?.savedCount == 1)
        let (events, sink) = AsyncStream.makeStream(of: PlaybackSpeedUpdate.self)
        let capture = Task { await history.capture(profileID: owner, startedAt: date, events: events) }
        sink.yield(PlaybackSpeedUpdate(startupSeconds: 2, stalls: 1, playing: true))
        let live = await observer.next()
        #expect(live?.liveID != nil)
        #expect(live?.plays.count == 2)
        await history.profileRemoved(owner)
        let blank = await observer.next()
        let end = await observer.next()
        #expect(blank?.plays.isEmpty == true)
        #expect(end == nil)
        sink.finish()
        await capture.value
        await history.record(entry(), profileID: owner)
        let late = await history.snapshot(profileID: owner)
        #expect(late.plays.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: sibling.path))
    }

    @Test func livePlayIsPublishedOnceAndSavedOnlyOnCompletion() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let history = store()
        let stream = await history.snapshots(profileID: owner)
        var observer = stream.makeAsyncIterator()
        _ = await observer.next()
        let (events, sink) = AsyncStream.makeStream(of: PlaybackSpeedUpdate.self)
        let capture = Task { await history.capture(profileID: owner, startedAt: date, events: events) }
        sink.yield(PlaybackSpeedUpdate(startupSeconds: 1, stalls: 0, playing: true))
        let live = await observer.next()
        #expect(live?.isPlaying == true)
        #expect(live?.savedCount == 0)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        await history.clearCompleted(profileID: owner)
        let cleared = await observer.next()
        #expect(cleared?.liveID == live?.liveID)
        sink.finish()
        await capture.value
        let saved = await observer.next()
        #expect(saved?.plays.first?.id == live?.liveID)
        #expect(saved?.savedCount == 1)
        #expect(saved?.liveID == nil)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }
}
