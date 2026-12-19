import XCTest
@testable import Fastio

@MainActor
final class LocalSkipCoordinatorTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-skip-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // Deterministic chord music, as in the detection tests.
    private static func music(_ seconds: Double, seed: UInt64) -> [Float] {
        var state = seed
        func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; return state >> 33 }
        let rate = AudioFingerprint.sampleRate
        let n = Int(seconds * rate), chord = Int(0.5 * rate)
        var out = [Float](repeating: 0, count: n)
        var i = 0
        while i < n {
            let freqs = (0..<3).map { _ in 440 * pow(2, Double(Int(next() % 36) + 48 - 69) / 12) }
            let end = min(n, i + chord)
            for k in i..<end {
                let t = Double(k) / rate
                out[k] = Float(freqs.reduce(0) { $0 + sin(2 * .pi * $1 * t) } / 4) * 0.3
            }
            i = end
        }
        return out
    }

    private static func fingerprint(_ samples: [Float], start: Double = 0) -> AudioFingerprint {
        let builder = AudioFingerprintBuilder(start: start)
        builder.append(samples: samples)
        return builder.finish()
    }

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        func add(_ value: String) { lock.lock(); values.append(value); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return values }
    }

    private func sources(head: AudioFingerprint?, calls: Calls, delay: UInt64 = 0) -> LocalSkipSources {
        LocalSkipSources(
            fingerprint: { start, length in
                calls.add("fp \(Int(start.rounded())) \(Int(length.rounded()))")
                if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
                return start == 0 ? head : nil
            },
            keyframes: { _, _ in calls.add("kf"); return nil })
    }

    private func eventually(_ condition: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let reached = await condition()
        XCTAssertTrue(reached, "condition not reached", file: file, line: line)
    }

    private let intro = music(30, seed: 900)
    private func episodeAudio(lead: Double, seed: UInt64) -> AudioFingerprint {
        Self.fingerprint(Self.music(lead, seed: seed) + intro + Self.music(90, seed: seed + 1))
    }

    func testPlanWindowsAndReadiness() {
        XCTAssertEqual(LocalSkipPlan.headWindow(duration: 1320).length, 462, accuracy: 0.01)
        XCTAssertEqual(LocalSkipPlan.headWindow(duration: 3600).length, 600)
        XCTAssertEqual(LocalSkipPlan.tailWindow(duration: 1320).start, 960)
        XCTAssertFalse(LocalSkipPlan.headReady(position: 400, duration: 1320))
        XCTAssertTrue(LocalSkipPlan.headReady(position: 470, duration: 1320))
        XCTAssertFalse(LocalSkipPlan.tailReady(position: 1100, duration: 1320))
        XCTAssertTrue(LocalSkipPlan.tailReady(position: 1220, duration: 1320))
        XCTAssertFalse(LocalSkipPlan.tailReady(position: 1310, duration: 1320))
        XCTAssertFalse(LocalSkipPlan.headReady(position: 200, duration: 120), "too short to analyse")
    }

    func testStoreKeepsSeasonsApartAndPersists() async {
        let store = LocalSkipStore(directory: directory)
        await store.update(series: "tt1", season: 1, episode: 3, duration: 1300) { $0.creditsStart = 1200 }
        await store.update(series: "tt1", season: 2, episode: 3, duration: 1300) { $0.creditsStart = 1100 }
        let reopened = LocalSkipStore(directory: directory)
        let s1 = await reopened.episodes(series: "tt1", season: 1)
        let s2 = await reopened.episodes(series: "tt1", season: 2)
        XCTAssertEqual(s1["3"]?.creditsStart, 1200)
        XCTAssertEqual(s2["3"]?.creditsStart, 1100)
        // A different cut of the episode starts fresh.
        let replaced = await reopened.update(series: "tt1", season: 1, episode: 3, duration: 1400) { _ in }
        XCTAssertNil(replaced["3"]?.creditsStart)
    }

    func testSecondEpisodeFindsTheIntroAndMergesWithOnline() async {
        let store = LocalSkipStore(directory: directory)
        let calls = Calls()
        var emitted: [[SkipSegment]] = []
        let first = LocalSkipCoordinator(series: "tt9", season: 1, episode: 1, store: store,
            sources: sources(head: episodeAudio(lead: 20, seed: 1), calls: calls)) { emitted.append($0) }
        first.setOnline([])
        first.observe(position: 0, duration: 1320, stalled: false)
        try? await Task.sleep(nanoseconds: 100_000_000)
        first.observe(position: 470, duration: 1320, stalled: false)
        await eventually { calls.all.contains("fp 0 462") }
        await eventually { await store.episodes(series: "tt9", season: 1)["1"]?.head != nil }
        XCTAssertTrue(first.segments.isEmpty, "one episode alone has nothing to compare")
        first.stop()

        let online = SkipSegment(start: 0, end: 15, kind: "recap", provider: "introdb")
        let second = LocalSkipCoordinator(series: "tt9", season: 1, episode: 2, store: store,
            sources: sources(head: episodeAudio(lead: 45, seed: 5), calls: calls)) { emitted.append($0) }
        second.setOnline([online])
        second.observe(position: 0, duration: 1320, stalled: false)
        try? await Task.sleep(nanoseconds: 100_000_000)
        second.observe(position: 470, duration: 1320, stalled: false)
        await eventually { second.segments.contains { $0.kind == "intro" } }
        let found = second.segments.first { $0.kind == "intro" }
        XCTAssertEqual(found?.start ?? -1, 45, accuracy: 1.0)
        XCTAssertEqual(found?.end ?? -1, 75, accuracy: 1.0)
        XCTAssertEqual(found?.provider, "local")
        XCTAssertEqual(second.segments.first, online, "online recap kept")
        XCTAssertEqual(emitted.last, second.segments)
        second.stop()
    }

    func testRewatchAppliesStoredResultsWithoutDecoding() async {
        let store = LocalSkipStore(directory: directory)
        let head1 = episodeAudio(lead: 20, seed: 1).encoded(), head2 = episodeAudio(lead: 45, seed: 5).encoded()
        await store.update(series: "tt9", season: 1, episode: 1, duration: 1320) { $0.head = head1 }
        await store.update(series: "tt9", season: 1, episode: 2, duration: 1320) {
            $0.head = head2; $0.creditsStart = 1250
        }
        let calls = Calls()
        let again = LocalSkipCoordinator(series: "tt9", season: 1, episode: 2, store: store,
            sources: sources(head: nil, calls: calls)) { _ in }
        again.observe(position: 0, duration: 1320, stalled: false)
        await eventually { again.segments.count == 2 }
        XCTAssertEqual(again.segments.map(\.kind), ["intro", "outro"])
        XCTAssertEqual(again.segments.last?.start, 1250)
        again.observe(position: 470, duration: 1320, stalled: false)
        again.observe(position: 1220, duration: 1320, stalled: false)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(calls.all.isEmpty, "stored head and credits mean no side decoding: \(calls.all)")
        again.stop()
    }

    func testStallCancelsAndRetriesLater() async {
        let store = LocalSkipStore(directory: directory)
        let calls = Calls()
        let coordinator = LocalSkipCoordinator(series: "tt9", season: 1, episode: 1, store: store,
            sources: sources(head: episodeAudio(lead: 20, seed: 1), calls: calls, delay: 500_000_000)) { _ in }
        coordinator.observe(position: 0, duration: 1320, stalled: false)
        try? await Task.sleep(nanoseconds: 100_000_000)
        coordinator.observe(position: 470, duration: 1320, stalled: false)
        await eventually { calls.all.count == 1 }
        coordinator.observe(position: 470, duration: 1320, stalled: true)
        try? await Task.sleep(nanoseconds: 700_000_000)
        let afterCancel = await store.episodes(series: "tt9", season: 1)
        XCTAssertNil(afterCancel["1"]?.head, "a cancelled decode stores nothing")
        coordinator.observe(position: 480, duration: 1320, stalled: false)
        await eventually { calls.all.count == 2 }
        await eventually { await store.episodes(series: "tt9", season: 1)["1"]?.head != nil }
        coordinator.stop()
    }

    func testOnlyOneDecodeAtATimeAndStopEndsIt() async {
        let store = LocalSkipStore(directory: directory)
        let calls = Calls()
        var emitted = 0
        let coordinator = LocalSkipCoordinator(series: "tt9", season: 1, episode: 1, store: store,
            sources: sources(head: episodeAudio(lead: 20, seed: 1), calls: calls, delay: 400_000_000)) { _ in emitted += 1 }
        coordinator.observe(position: 0, duration: 1320, stalled: false)
        try? await Task.sleep(nanoseconds: 100_000_000)
        coordinator.observe(position: 470, duration: 1320, stalled: false)
        coordinator.observe(position: 1220, duration: 1320, stalled: false)
        await eventually { calls.all.count == 1 }
        coordinator.stop()
        coordinator.setOnline([])
        try? await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(calls.all, ["fp 0 462"])
        XCTAssertEqual(emitted, 0, "nothing is emitted after stop")
    }
}
