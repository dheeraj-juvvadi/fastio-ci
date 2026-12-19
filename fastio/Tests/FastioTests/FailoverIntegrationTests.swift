import XCTest
@testable import Fastio

private actor ResolveCounter {
    private(set) var calls = 0
    private(set) var hosts: [String] = []
    func record(_ host: String?) -> Int {
        calls += 1
        hosts.append(host ?? "-")
        return calls
    }
}

@MainActor
final class FailoverIntegrationTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-failover-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = directory
    }

    override func tearDown() {
        StoreLocation.overrideDirectory = nil
        try? FileManager.default.removeItem(at: directory)
    }

    func testEveryStreamDeadMintsTwiceThenFailsWithoutFurtherCalls() async throws {
        let counter = ResolveCounter()
        let dead = URL(string: "https://dead.test/v.m3u8")!
        let (events, continuation) = AsyncStream.makeStream(of: NvpDaemonEvent.self)
        let hooks = PlaybackTestHooks(
            events: events,
            resolve: { _ in
                _ = await counter.record(dead.host)
                return dead
            },
            swap: { _ in XCTFail("swap must not run when every replacement is dead"); return false },
            open: { _ in XCTFail("open must not run when every replacement is dead"); return false }
        )
        let identity = PlaybackIdentity(itemID: "failover", mediaType: .movie,
                                        title: "Failover", resumeSeconds: 0)
        var states: [PlaybackState] = []
        let session = DaemonPlaybackSession(
            url: dead, identity: identity, source: nil, torrentID: nil, fileID: nil,
            torboxKey: "", properties: [:], script: nil, timeline: nil,
            onState: { states.append($0) },
            onTelemetry: { _ in },
            onNext: {},
            onAnotherSource: {},
            hooks: hooks
        )
        session.start()

        continuation.yield(NvpDaemonEvent(kind: .originDown, name: "origin_down",
                                          key: nil, at: nil, reason: "dead"))

        for _ in 0..<100 where states.last.map({ if case .failed = $0 { return true }; return false }) != true {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let mintCalls = await counter.calls
        XCTAssertEqual(mintCalls, 2, "a dead stream gets exactly two replacement mints")
        guard case .failed = states.last else {
            return XCTFail("a dead stream must end in a visible failure state, got \(String(describing: states.last))")
        }

        for _ in 0..<60 {
            continuation.yield(NvpDaemonEvent(kind: .originDown, name: "origin_down",
                                              key: nil, at: nil, reason: "still dead"))
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let callsAfterFailure = await counter.calls
        XCTAssertEqual(callsAfterFailure, 2, "no further TorBox calls after terminal failure")
        continuation.finish()
        session.stop()
    }
}
