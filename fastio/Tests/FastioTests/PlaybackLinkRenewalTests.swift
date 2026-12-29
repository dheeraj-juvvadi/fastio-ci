import XCTest
@testable import Fastio

/// Scripted TorBox mint: never touches the network.
private actor FakeTorBox {
    struct Call: Equatable { let torrentID: String; let fileID: Int?; let avoid: String? }
    private(set) var calls: [Call] = []
    private var answers: [Result<URL, Error>]
    private var fallback: URL
    private var hold: CheckedContinuation<Void, Never>?
    private var holding = false

    init(answers: [Result<URL, Error>], fallback: URL) {
        self.answers = answers
        self.fallback = fallback
    }

    func holdNext() { holding = true }
    func release() { hold?.resume(); hold = nil }
    var waiting: Bool { hold != nil }

    func mint(_ torrentID: String, _ fileID: Int?, _ avoid: String?) async throws -> URL {
        calls.append(Call(torrentID: torrentID, fileID: fileID, avoid: avoid))
        if holding {
            holding = false
            await withCheckedContinuation { hold = $0 }
        }
        let answer = answers.isEmpty ? .success(fallback) : answers.removeFirst()
        return try answer.get()
    }
}

/// Records what the renewer handed to nvp.
private actor FakeDaemon {
    enum Op: Equatable { case renew(String), swap(String) }
    private(set) var ops: [Op] = []
    private(set) var remembered: [String] = []
    var accept = true
    var health: NvpOriginHealth?

    func renew(_ key: String, _ url: String) -> Bool { ops.append(.renew(url)); return accept }
    func swap(_ key: String, _ url: String) -> Bool { ops.append(.swap(url)); return accept }
    func remember(_ url: URL) { remembered.append(url.absoluteString) }
    func setAccept(_ value: Bool) { accept = value }
    func setHealth(_ value: NvpOriginHealth?) { health = value }
}

@MainActor
private final class Clock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var uptime: TimeInterval = 1_000
    var profile: UUID? = UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")
    var account: String? = "acct"
}

@MainActor
private final class Counter { var value = 0 }

@MainActor
final class PlaybackLinkRenewalTests: XCTestCase {
    private let start = URL(string: "https://nexus-1.apac.tb-cdn.pw/dl/abc?token=old")!
    private let fresh = URL(string: "https://nexus-1.apac.tb-cdn.pw/dl/abc?token=new")!
    private let other = URL(string: "https://store-7.apac.tb-cdn.pw/dl/abc?token=other")!
    private let third = URL(string: "https://node-3.eu.tb-cdn.pw/dl/abc?token=third")!

    private func target(_ clock: Clock, key: String = "hash/1/100") -> LinkRenewalTarget {
        LinkRenewalTarget(cacheKey: key, torrentID: "42", fileID: 7, account: "acct", profile: clock.profile,
                          resolveKey: "acct/hash|1|f2", playbackKey: "tt1")
    }

    private func environment(_ torbox: FakeTorBox, _ daemon: FakeDaemon, _ clock: Clock,
                             events: AsyncStream<NvpDaemonEvent>? = nil) -> LinkRenewalEnvironment {
        LinkRenewalEnvironment(
            mint: { try await torbox.mint($0, $1, $2) },
            currentAccount: { clock.account },
            currentProfile: { clock.profile },
            renew: { await daemon.renew($0, $1) },
            swap: { await daemon.swap($0, $1) },
            remember: { _, url, _ in await daemon.remember(url) },
            stats: { await daemon.health },
            events: { events ?? AsyncStream { $0.finish() } },
            now: { MainActor.assumeIsolated { clock.now } },
            uptime: { MainActor.assumeIsolated { clock.uptime } },
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
    }

    private let playing = LinkRenewalActivity(ready: true, paused: false, seeking: false, buffering: false)

    private func settle(_ condition: @MainActor () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func idle(_ renewer: PlaybackLinkRenewer) async throws {
        try await settle { !renewer.renewing }
    }

    // MARK: Policy and target

    func testProactiveGapDoesNotHoldAnUrgentRenewalAndProviderLimitsWin() {
        let t0 = Date(timeIntervalSince1970: 0)
        XCTAssertFalse(LinkRenewalPolicy.ageDue(mintedAt: t0, now: t0.addingTimeInterval(8099)))
        XCTAssertTrue(LinkRenewalPolicy.ageDue(mintedAt: t0, now: t0.addingTimeInterval(8100)))
        var policy = LinkRenewalPolicy()
        XCTAssertTrue(policy.allows(.expiring, now: t0))
        policy.began(.expiring, now: t0)
        for reason in [LinkRenewalReason.expiring, .degraded] {
            XCTAssertFalse(policy.allows(reason, now: t0.addingTimeInterval(44)))
            XCTAssertTrue(policy.allows(reason, now: t0.addingTimeInterval(45)))
        }
        XCTAssertFalse(policy.allows(.expired, now: t0.addingTimeInterval(1)))
        XCTAssertTrue(policy.allows(.expired, now: t0.addingTimeInterval(2)))
        XCTAssertTrue(policy.allows(.outage, now: t0.addingTimeInterval(2)))
        policy.failed(now: t0)
        XCTAssertFalse(policy.allows(.expiring, now: t0.addingTimeInterval(89)))
        policy.began(.expired, now: t0)
        policy.failed(now: t0, retryAfter: 600)
        XCTAssertFalse(policy.allows(.expired, now: t0.addingTimeInterval(599)), "a rate limit is respected")
        XCTAssertTrue(policy.allows(.expired, now: t0.addingTimeInterval(601)))
        policy.succeeded()
        XCTAssertEqual(policy.gap, LinkRenewalPolicy.minGap)
    }

    func testUrgentBackoffRunsFromFailureAndDoesNotSpendSwitchesOnErrors() {
        for reason in [LinkRenewalReason.expired, .outage] {
            var policy = LinkRenewalPolicy()
            var now = Date(timeIntervalSince1970: 0)
            for delay: TimeInterval in [2, 5, 15, 30, 30] {
                XCTAssertTrue(policy.allows(reason, now: now))
                policy.began(reason, now: now)
                now.addTimeInterval(3) // The provider took time to fail.
                policy.failed(now: now)
                XCTAssertEqual(policy.hostSwitches, 0)
                XCTAssertFalse(policy.allows(reason, now: now.addingTimeInterval(delay - 0.01)))
                now.addTimeInterval(delay)
                XCTAssertTrue(policy.allows(reason, now: now))
            }
            policy.began(reason, now: now)
            policy.succeeded()
            XCTAssertTrue(policy.allows(reason, now: now.addingTimeInterval(2)))
        }
    }

    func testUrgentRenewalsWakeWithoutAStatsTickAndStopAfterSuccess() async throws {
        for reason in [LinkRenewalReason.expired, .outage] {
            let clock = Clock(), daemon = FakeDaemon()
            let torbox = FakeTorBox(answers: Array(repeating: .failure(DebridError.emptyResponse), count: 4),
                                    fallback: other)
            var env = environment(torbox, daemon, clock)
            let startTime = clock.now
            env.sleep = { delay in
                await MainActor.run { clock.now.addTimeInterval(delay) }
            }
            let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: startTime,
                                              environment: env, measurements: CDNHostMeasurements())
            defer { renewer.stop() }
            renewer.update(playing)
            renewer.handle(NvpDaemonEvent(kind: reason == .expired ? .linkExpiring : .originDown,
                name: reason.rawValue, key: nil, at: nil, reason: reason == .expired ? "status" : "origin_down"))
            try await settle { renewer.lastOutcome == .renewed(reason) && !renewer.renewing }
            XCTAssertEqual(renewer.lastOutcome, .renewed(reason))
            XCTAssertNil(renewer.pending)
            XCTAssertEqual(renewer.mints, 5)
            XCTAssertEqual(clock.now.timeIntervalSince(startTime), 2 + 5 + 15 + 30)
            XCTAssertEqual(renewer.policy.hostSwitches, reason == .outage ? 1 : 0)
        }
    }

    func testOneSwitchReturnsOnlyAfterTenMinutesOfUninterruptedPlayback() async throws {
        let clock = Clock(), daemon = FakeDaemon()
        let torbox = FakeTorBox(answers: [.success(other), .success(third)], fallback: fresh)
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now,
                                          environment: environment(torbox, daemon, clock),
                                          measurements: CDNHostMeasurements())
        defer { renewer.stop() }
        let down = NvpDaemonEvent(kind: .originDown, name: "origin_down", key: nil, at: nil, reason: "origin_down")
        func advance(_ seconds: TimeInterval) {
            clock.now.addTimeInterval(seconds)
            clock.uptime += seconds
            renewer.evaluate()
        }
        renewer.update(playing)
        for _ in 0..<2 {
            renewer.handle(down)
            try await idle(renewer)
            advance(3)
        }
        XCTAssertEqual(renewer.policy.hostSwitches, 2)
        XCTAssertFalse(renewer.policy.allows(.outage, now: clock.now))
        XCTAssertTrue(renewer.policy.allows(.expired, now: clock.now))
        for interruption in [LinkRenewalActivity(ready: true, paused: true),
                             LinkRenewalActivity(ready: true, seeking: true),
                             LinkRenewalActivity(ready: true, buffering: true)] {
            advance(590)
            renewer.update(interruption)
            advance(610)
            renewer.update(playing)
            XCTAssertEqual(renewer.policy.hostSwitches, 2)
        }
        advance(599)
        XCTAssertEqual(renewer.policy.hostSwitches, 2)
        advance(1)
        XCTAssertEqual(renewer.policy.hostSwitches, 1)
        renewer.handle(down)
        try await idle(renewer)
        XCTAssertEqual(renewer.renewals, 3)
        XCTAssertEqual(renewer.policy.hostSwitches, 2)
    }

    func testOnlyTorBoxMediaLinksOfAKnownFileQualify() {
        var identity = PlaybackIdentity(itemID: "tt1", mediaType: .movie, title: "Film", resumeSeconds: 0)
        XCTAssertNil(LinkRenewalTarget.make(identity: identity, cacheKey: "k", url: start, profile: nil),
                     "no torrent file: nothing to mint")
        identity.cloudCaptions = CloudCaptionSource(torrentID: "42", videoID: 7, account: "acct", knownFiles: nil)
        let made = LinkRenewalTarget.make(identity: identity, cacheKey: "k", url: start, profile: nil)
        XCTAssertEqual(made?.torrentID, "42")
        XCTAssertEqual(made?.fileID, 7)
        XCTAssertNil(LinkRenewalTarget.make(identity: identity, cacheKey: "k",
                                            url: URL(string: "https://addon.example/resolve/abc")!, profile: nil),
                     "addon redirects are never swapped for a minted link")
        XCTAssertNil(LinkRenewalTarget.make(identity: identity, cacheKey: "",
                                            url: start, profile: nil))
        XCTAssertNil(LinkRenewalTarget.make(torrentID: "42", fileID: 7, torboxKey: "key", providerID: "realdebrid",
                                            cacheKey: "k", url: start, profile: nil, playbackKey: "tt1"))
        XCTAssertNil(LinkRenewalTarget.make(torrentID: "42", fileID: 7, torboxKey: "", providerID: "torbox",
                                            cacheKey: "k", url: start, profile: nil, playbackKey: "tt1"))
        XCTAssertEqual(LinkRenewalTarget.make(torrentID: "42", fileID: 7, torboxKey: "key", providerID: "TorBox",
                                              cacheKey: "k", url: start, profile: nil, playbackKey: "tt1")?.account,
                       DownloadItem.identity(for: "key"))
    }

    // MARK: Proactive expiry

    func testOldLinkRenewsGentlyOnceWhilePlayingAndRemembersIt() async throws {
        let clock = Clock(), torbox = FakeTorBox(answers: [], fallback: fresh), daemon = FakeDaemon()
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start,
                                          mintedAt: clock.now.addingTimeInterval(-2 * 3600),
                                          environment: environment(torbox, daemon, clock))
        var installed: [URL] = []
        renewer.onRenewed = { installed.append($0) }
        renewer.update(playing)
        renewer.evaluate()
        try await idle(renewer)
        let early = await torbox.calls
        XCTAssertTrue(early.isEmpty, "a 2 h link is not renewed yet")

        clock.now = clock.now.addingTimeInterval(16 * 60)
        renewer.update(LinkRenewalActivity(ready: true, paused: true))
        renewer.evaluate()
        try await idle(renewer)
        let paused = await torbox.calls
        XCTAssertTrue(paused.isEmpty, "no mint while paused")

        renewer.update(LinkRenewalActivity(ready: true, paused: false, seeking: true))
        renewer.evaluate()
        try await idle(renewer)
        let seeking = await torbox.calls
        XCTAssertTrue(seeking.isEmpty, "a proactive renewal never competes with a seek")

        renewer.update(playing)
        try await idle(renewer)
        let calls = await torbox.calls
        XCTAssertEqual(calls, [.init(torrentID: "42", fileID: 7, avoid: nil)], "same torrent file, no host avoided")
        let ops = await daemon.ops
        XCTAssertEqual(ops, [.renew(fresh.absoluteString)], "proactive renewal keeps streaming bodies")
        let remembered = await daemon.remembered
        XCTAssertEqual(remembered, [fresh.absoluteString])
        XCTAssertEqual(installed, [fresh])
        XCTAssertEqual(renewer.mintedAt, clock.now)
        XCTAssertEqual(renewer.lastOutcome, .renewed(.expiring))

        clock.now = clock.now.addingTimeInterval(600)
        renewer.evaluate()
        try await idle(renewer)
        let after = await torbox.calls
        XCTAssertEqual(after.count, 1, "a fresh link is not renewed again")
        renewer.stop()
    }

    func testExpiredStatusSwapsEvenMidSeekButNotWhilePaused() async throws {
        let clock = Clock(), torbox = FakeTorBox(answers: [], fallback: fresh), daemon = FakeDaemon()
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now,
                                          environment: environment(torbox, daemon, clock))
        renewer.update(LinkRenewalActivity(ready: true, paused: true))
        renewer.handle(NvpDaemonEvent(kind: .linkExpiring, name: "link_expiring", key: "HASH/1/100", at: nil, reason: "status"))
        try await idle(renewer)
        let pausedCalls = await torbox.calls
        XCTAssertTrue(pausedCalls.isEmpty)
        XCTAssertEqual(renewer.pending, .expired)

        renewer.update(LinkRenewalActivity(ready: true, paused: false, seeking: true))
        try await idle(renewer)
        let ops = await daemon.ops
        XCTAssertEqual(ops, [.swap(fresh.absoluteString)], "a dead link takes the full swap")
        XCTAssertNil(renewer.pending)
        renewer.stop()
    }

    func testAgeNoticeRenewsGentlyAndOtherKeysAreIgnored() async throws {
        let clock = Clock(), torbox = FakeTorBox(answers: [], fallback: fresh), daemon = FakeDaemon()
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now,
                                          environment: environment(torbox, daemon, clock))
        renewer.update(playing)
        renewer.handle(NvpDaemonEvent(kind: .linkExpiring, name: "link_expiring", key: "other/1/1", at: nil, reason: "status"))
        try await idle(renewer)
        let ignored = await torbox.calls
        XCTAssertTrue(ignored.isEmpty, "another file's link is not ours")
        renewer.handle(NvpDaemonEvent(kind: .linkExpiring, name: "link_expiring", key: "hash/1/100", at: nil, reason: "age"))
        try await idle(renewer)
        let ops = await daemon.ops
        XCTAssertEqual(ops, [.renew(fresh.absoluteString)])
        renewer.stop()
    }

    // MARK: Session, profile and account checks

    func testProfileSwitchDuringMintDropsTheLink() async throws {
        let clock = Clock(), torbox = FakeTorBox(answers: [], fallback: fresh), daemon = FakeDaemon()
        await torbox.holdNext()
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now,
                                          environment: environment(torbox, daemon, clock))
        renewer.update(playing)
        renewer.handle(NvpDaemonEvent(kind: .linkExpiring, name: "link_expiring", key: nil, at: nil, reason: "status"))
        try await settle { await torbox.waiting }
        clock.profile = UUID()
        await torbox.release()
        try await idle(renewer)
        let ops = await daemon.ops
        XCTAssertTrue(ops.isEmpty, "a link minted for one profile never reaches another profile's player")
        renewer.stop()
    }

    func testChangedAccountNeverMints() async throws {
        let clock = Clock(), torbox = FakeTorBox(answers: [], fallback: fresh), daemon = FakeDaemon()
        clock.account = "someone-else"
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start,
                                          mintedAt: clock.now.addingTimeInterval(-9000),
                                          environment: environment(torbox, daemon, clock))
        renewer.update(playing)
        renewer.evaluate()
        try await idle(renewer)
        let calls = await torbox.calls
        XCTAssertTrue(calls.isEmpty, "another TorBox key must not mint for this session")
        renewer.stop()
    }

    func testStopDuringMintNeverSwaps() async throws {
        let clock = Clock(), torbox = FakeTorBox(answers: [], fallback: fresh), daemon = FakeDaemon()
        await torbox.holdNext()
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now,
                                          environment: environment(torbox, daemon, clock))
        renewer.update(playing)
        renewer.handle(NvpDaemonEvent(kind: .linkExpiring, name: "link_expiring", key: nil, at: nil, reason: "status"))
        try await settle { await torbox.waiting }
        renewer.stop()
        await torbox.release()
        try await Task.sleep(nanoseconds: 50_000_000)
        let ops = await daemon.ops
        XCTAssertTrue(ops.isEmpty)
    }

    func testRemovedKeyDisablesAndRateLimitBlocks() async throws {
        let clock = Clock(), daemon = FakeDaemon()
        let removed = FakeTorBox(answers: [.failure(DebridError.torboxKeyRemoved)], fallback: fresh)
        let gone = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now.addingTimeInterval(-9000),
                                       environment: environment(removed, daemon, clock))
        gone.update(playing)
        gone.evaluate()
        try await idle(gone)
        XCTAssertEqual(gone.lastOutcome, .disabled)
        clock.now = clock.now.addingTimeInterval(3600)
        gone.evaluate()
        try await idle(gone)
        let removedCalls = await removed.calls
        XCTAssertEqual(removedCalls.count, 1, "no further mints once the key is gone")
        gone.stop()

        let limited = FakeTorBox(answers: [.failure(DebridError.rateLimited(retryAfter: 300))], fallback: fresh)
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now.addingTimeInterval(-9000),
                                          environment: environment(limited, daemon, clock))
        renewer.update(playing)
        renewer.evaluate()
        try await idle(renewer)
        clock.now = clock.now.addingTimeInterval(200)
        renewer.evaluate()
        try await idle(renewer)
        let blocked = await limited.calls
        XCTAssertEqual(blocked.count, 1, "the rate limit holds the next mint")
        clock.now = clock.now.addingTimeInterval(120)
        renewer.evaluate()
        try await idle(renewer)
        let resumed = await limited.calls
        XCTAssertEqual(resumed.count, 2)
        let ops = await daemon.ops
        XCTAssertEqual(ops, [.renew(fresh.absoluteString)])
        renewer.stop()
    }

    func testNonMediaAnswerIsNeverInstalled() async throws {
        let clock = Clock(), daemon = FakeDaemon()
        let torbox = FakeTorBox(answers: [.success(URL(string: "https://addon.example/redirect")!)], fallback: fresh)
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now.addingTimeInterval(-9000),
                                          environment: environment(torbox, daemon, clock))
        renewer.update(playing)
        renewer.evaluate()
        try await idle(renewer)
        let ops = await daemon.ops
        XCTAssertTrue(ops.isEmpty)
        XCTAssertEqual(renewer.lastOutcome, .failed(.expiring))
        renewer.stop()
    }

    // MARK: Measured server switches

    private func sample(_ seconds: Int, mbps: Int = 8, early: Int = 0, limited: Int = 0,
                        throttle: Double = 0, budget: Double = 0, cooldownUS: Int = 0) -> NvpLinkSample {
        NvpLinkSample(["key": "HASH/1/100", "origin_conns": 2, "origin_waits_observed": true,
                       "origin_throttle_remaining_s": throttle, "origin_budget_wait_remaining_s": budget,
                       "origin_cooldown_wait_us": cooldownUS, "status_429": limited, "ended_early": early,
                       "bytes_fetched": seconds * mbps * 125_000, "bitrate_bps": 73_700_000,
                       "ahead_s": max(0, 40 - seconds), "target_ahead_s": 120])
    }

    func testSevereEdgeCanSwitchTenSecondsAfterAnOrdinaryRenewal() async throws {
        let clock = Clock(), daemon = FakeDaemon()
        let torbox = FakeTorBox(answers: [.success(fresh), .success(other)], fallback: third)
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start,
            mintedAt: clock.now.addingTimeInterval(-9_000), environment: environment(torbox, daemon, clock),
            measurements: CDNHostMeasurements())
        defer { renewer.stop() }
        renewer.update(playing)
        try await idle(renewer)
        XCTAssertEqual(renewer.lastOutcome, .renewed(.expiring))
        let began = clock.now
        for second in [0, 5, 9, 10] {
            clock.now = began.addingTimeInterval(Double(second))
            clock.uptime = 1_000 + Double(second)
            renewer.observe(sample(second), now: clock.uptime)
            if second < 10 { XCTAssertFalse(renewer.renewing) }
        }
        try await idle(renewer)
        let calls = await torbox.calls
        XCTAssertEqual(calls.map(\.avoid), [nil, start.host])
        XCTAssertEqual(renewer.lastOutcome, .renewed(.degraded))
        XCTAssertEqual(renewer.policy.lastAttempt, began.addingTimeInterval(10))
        XCTAssertTrue(renewer.policy.fastDegradedUsed)
        XCTAssertFalse(renewer.policy.allows(.expiring, now: clock.now.addingTimeInterval(44)))
    }

    func testTwoNewShortBodiesTriggerEvenWhenThroughputIsHigh() async throws {
        let clock = Clock(), daemon = FakeDaemon(), torbox = FakeTorBox(answers: [], fallback: other)
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now,
            environment: environment(torbox, daemon, clock), measurements: CDNHostMeasurements())
        defer { renewer.stop() }
        renewer.update(playing)
        // Existing cumulative counts predate this playback and are a baseline.
        for step in 0...2 {
            if step > 0 { clock.now.addTimeInterval(5); clock.uptime += 5 }
            renewer.observe(sample(step * 5, mbps: 95, early: 8 + step, limited: 3), now: clock.uptime)
            if step < 2 { XCTAssertFalse(renewer.renewing) }
        }
        try await idle(renewer)
        let calls = await torbox.calls
        XCTAssertEqual(calls.map(\.avoid), [start.host])
        let ops = await daemon.ops
        XCTAssertEqual(ops, [.swap(other.absoluteString)])
        XCTAssertEqual(renewer.lastOutcome, .renewed(.degraded))
    }

    func testPressureErasesBothFastSignalsAndBlocksEvenAnExpiryNotice() async throws {
        for pressure in [sample(10, early: 2, limited: 1), sample(10, early: 2, throttle: 45),
                         sample(10, early: 2, budget: 10), sample(10, early: 2, cooldownUS: 100)] {
            let clock = Clock(), daemon = FakeDaemon(), torbox = FakeTorBox(answers: [], fallback: other)
            let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now,
                environment: environment(torbox, daemon, clock), measurements: CDNHostMeasurements())
            defer { renewer.stop() }
            renewer.update(playing)
            renewer.observe(sample(0), now: clock.uptime)
            clock.now.addTimeInterval(5); clock.uptime += 5
            renewer.observe(sample(5, early: 1), now: clock.uptime)
            clock.now.addTimeInterval(5); clock.uptime += 5
            renewer.observe(pressure, now: clock.uptime)
            XCTAssertNil(renewer.pending)
            XCTAssertFalse(renewer.policy.fastDegradedUsed)
            renewer.handle(.init(kind: .linkExpiring, name: "link_expiring", key: nil, at: nil, reason: "status"))
            try await idle(renewer)
            XCTAssertGreaterThan(renewer.policy.blockedUntil, clock.now)
            XCTAssertEqual(renewer.mints, 0)
            let calls = await torbox.calls
            XCTAssertTrue(calls.isEmpty)
        }
    }

    func testThrottleArrivingBetweenDetectionAndMintCancelsTheSwitch() async throws {
        let clock = Clock(), daemon = FakeDaemon(), torbox = FakeTorBox(answers: [], fallback: other)
        var env = environment(torbox, daemon, clock)
        let pressure = sample(10, limited: 1, throttle: 310)
        env.linkSample = { pressure }
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now,
            environment: env, measurements: CDNHostMeasurements())
        defer { renewer.stop() }
        renewer.update(playing)
        for step in 0...2 {
            if step > 0 { clock.now.addTimeInterval(5); clock.uptime += 5 }
            renewer.observe(sample(step * 5), now: clock.uptime)
        }
        try await idle(renewer)
        XCTAssertEqual(renewer.mints, 0)
        XCTAssertEqual(renewer.policy.blockedUntil, clock.now.addingTimeInterval(310))
        XCTAssertNil(renewer.pending)
        let calls = await torbox.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testSharedProviderCooldownAndUpgradeCannotBypassTheGuard() async throws {
        let clock = Clock(), daemon = FakeDaemon(), torbox = FakeTorBox(answers: [], fallback: other)
        var env = environment(torbox, daemon, clock)
        let initialHost = start.host
        env.cooldown = { url in
            XCTAssertEqual(url.host, initialHost)
            return 7200
        }
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now,
            environment: env, measurements: CDNHostMeasurements())
        defer { renewer.stop() }
        renewer.update(playing)
        for step in 0...2 {
            if step > 0 { clock.now.addTimeInterval(5); clock.uptime += 5 }
            renewer.observe(sample(step * 5), now: clock.uptime)
        }
        try await idle(renewer)
        let upgraded = LinkRenewalTarget(cacheKey: "new", torrentID: "43", fileID: 8, account: "acct",
                                         profile: clock.profile, resolveKey: nil, playbackKey: "tt1")
        renewer.adopt(target: upgraded, url: other, mintedAt: clock.now)
        XCTAssertTrue(renewer.policy.fastDegradedUsed)
        XCTAssertEqual(renewer.policy.blockedUntil, clock.now.addingTimeInterval(7200))
        renewer.handle(.init(kind: .originDown, name: "origin_down", key: "new", at: nil, reason: "origin_down"))
        try await idle(renewer)
        XCTAssertEqual(renewer.mints, 0)
        let calls = await torbox.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testUnknownPressureAndInterruptedMeasurementsDoNotQualifyForFastRenewal() {
        let clock = Clock(), daemon = FakeDaemon(), torbox = FakeTorBox(answers: [], fallback: other)
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now,
            environment: environment(torbox, daemon, clock), measurements: CDNHostMeasurements())
        defer { renewer.stop() }
        renewer.update(playing)
        for time in [0, 5, 10] {
            renewer.observe(NvpOriginHealth(["key": "hash/1/100", "origin_conns": 1, "bitrate_bps": 73_700_000,
                                             "bytes_fetched": time * 100_000, "ahead_s": 30 - time]),
                            now: Double(time))
        }
        XCTAssertFalse(renewer.renewing)
        renewer.observe(sample(15), now: 15)
        renewer.observe(sample(20, early: 1), now: 20)
        renewer.update(.init(ready: true, seeking: true))
        renewer.update(playing)
        renewer.observe(sample(25, early: 2), now: 25)
        renewer.observe(sample(30, early: 3), now: 30)
        XCTAssertFalse(renewer.renewing)
        renewer.handle(.init(kind: .linkExpiring, name: "link_expiring", key: nil, at: nil, reason: "HTTP 429"))
        XCTAssertNil(renewer.pending)
        XCTAssertEqual(renewer.policy.blockedUntil, clock.now.addingTimeInterval(300))
    }

    func testSevereSwitchRequiresTenCleanMinutesBeforeAnotherFastAttempt() async throws {
        let clock = Clock(), daemon = FakeDaemon()
        let torbox = FakeTorBox(answers: [.success(other), .success(third)], fallback: fresh)
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now,
            environment: environment(torbox, daemon, clock), measurements: CDNHostMeasurements())
        defer { renewer.stop() }
        renewer.update(playing)
        func advance(_ seconds: Double) {
            clock.uptime += seconds
            clock.now.addTimeInterval(seconds)
        }
        func severeRun() {
            for step in 0...2 {
                if step > 0 { advance(5) }
                renewer.observe(sample(step * 5), now: clock.uptime)
                renewer.evaluate()
            }
        }
        severeRun()
        try await idle(renewer)
        XCTAssertEqual(renewer.mints, 1)
        severeRun()
        try await idle(renewer)
        XCTAssertEqual(renewer.mints, 1)
        // Neither the additional slow period nor a pause earns clean time.
        advance(600); renewer.evaluate()
        XCTAssertTrue(renewer.policy.fastDegradedUsed)
        renewer.update(.init(ready: true, paused: true))
        advance(610); renewer.update(playing)
        advance(599); renewer.evaluate()
        XCTAssertTrue(renewer.policy.fastDegradedUsed)
        advance(1); renewer.evaluate()
        XCTAssertFalse(renewer.policy.fastDegradedUsed)
        severeRun()
        try await idle(renewer)
        let calls = await torbox.calls
        XCTAssertEqual(calls.map(\.avoid), [start.host, other.host])
        XCTAssertEqual(renewer.currentHost, third.host)
    }

    func testFastSameServerAnswerStopsAtOneMintAndConsumesAllowance() async throws {
        let clock = Clock(), daemon = FakeDaemon(), torbox = FakeTorBox(answers: [.success(fresh)], fallback: other)
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now,
            environment: environment(torbox, daemon, clock), measurements: CDNHostMeasurements())
        defer { renewer.stop() }
        renewer.update(playing)
        for step in 0...2 {
            if step > 0 { clock.now.addTimeInterval(5); clock.uptime += 5 }
            renewer.observe(sample(step * 5), now: clock.uptime)
        }
        try await idle(renewer)
        XCTAssertEqual(renewer.mints, 1)
        XCTAssertTrue(renewer.policy.fastDegradedUsed)
        XCTAssertNil(renewer.pending)
        XCTAssertEqual(renewer.lastOutcome, .sameServer(.degraded))
        let ops = await daemon.ops
        XCTAssertTrue(ops.isEmpty)
    }

    private func slowSamples(_ renewer: PlaybackLinkRenewer, clock: Clock, from: inout Int64, ahead: inout Double, count: Int) {
        for _ in 0..<count {
            clock.uptime += 2.5
            from += 2_500_000 // 8 Mbps over 2.5 s
            ahead -= 0.5
            renewer.observe(NvpOriginHealth(["key": "hash/1/100", "bytes_fetched": NSNumber(value: from),
                                             "origin_conns": 4, "ahead_s": ahead, "target_ahead_s": 120.0,
                                             "bitrate_bps": 20_000_000]), now: clock.uptime)
        }
    }

    func testSlowServerSwitchesQuietlyAwayFromTheMeasuredHost() async throws {
        let clock = Clock(), daemon = FakeDaemon(), book = CDNHostMeasurements()
        let torbox = FakeTorBox(answers: [.success(other)], fallback: third)
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now,
                                          environment: environment(torbox, daemon, clock), measurements: book)
        renewer.update(playing)
        var bytes: Int64 = 0, ahead = 40.0
        slowSamples(renewer, clock: clock, from: &bytes, ahead: &ahead, count: 12)
        try await idle(renewer)
        let calls = await torbox.calls
        XCTAssertEqual(calls, [.init(torrentID: "42", fileID: 7, avoid: "nexus-1.apac.tb-cdn.pw")])
        let ops = await daemon.ops
        XCTAssertEqual(ops, [.swap(other.absoluteString)])
        XCTAssertEqual(renewer.currentHost, "store-7.apac.tb-cdn.pw")
        XCTAssertGreaterThanOrEqual(book.sampleCount(host: "nexus-1.apac.tb-cdn.pw"), 3, "the slow host was measured passively")
        renewer.stop()
    }

    func testSameServerStopsRenewalAndRepeatedDegradationCannotRefillSwitches() async throws {
        let clock = Clock(), daemon = FakeDaemon(), book = CDNHostMeasurements()
        let torbox = FakeTorBox(answers: [], fallback: fresh) // TorBox keeps answering nexus-1
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now,
                                          environment: environment(torbox, daemon, clock), measurements: book)
        renewer.update(playing)
        var bytes: Int64 = 0, ahead = 40.0
        for _ in 0..<4 {
            slowSamples(renewer, clock: clock, from: &bytes, ahead: &ahead, count: 30)
            clock.now = clock.now.addingTimeInterval(400)
            try await idle(renewer)
            XCTAssertNil(renewer.pending)
        }
        let ops = await daemon.ops
        XCTAssertTrue(ops.isEmpty, "the same server is never swapped in as a 'switch'")
        let calls = await torbox.calls
        XCTAssertEqual(calls.count, LinkRenewalPolicy.maxHostSwitches,
                       "One mint per degraded attempt and no extra attempts without clean playback")
        XCTAssertEqual(renewer.lastOutcome, .sameServer(.degraded))
        renewer.stop()
    }

    func testOutageStopsIfTorBoxStillReturnsTheSameHost() async throws {
        let clock = Clock(), torbox = FakeTorBox(answers: [], fallback: fresh)
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now,
                                          environment: environment(torbox, FakeDaemon(), clock))
        defer { renewer.stop() }
        renewer.update(playing)
        renewer.handle(NvpDaemonEvent(kind: .originDown, name: "origin_down", key: nil, at: nil, reason: "origin_down"))
        try await idle(renewer)
        clock.now.addTimeInterval(120)
        renewer.evaluate()
        try await idle(renewer)
        XCTAssertEqual(renewer.lastOutcome, .sameServer(.outage))
        XCTAssertEqual(renewer.mints, 2)
        XCTAssertNil(renewer.pending)
    }

    func testMeasuredSlowAnswerIsSentBackOnceOnRenewal() async throws {
        let clock = Clock(), daemon = FakeDaemon(), book = CDNHostMeasurements()
        for _ in 0..<5 {
            book.record(host: "nexus-1.apac.tb-cdn.pw", mbps: 90)
            book.record(host: "store-7.apac.tb-cdn.pw", mbps: 9)
        }
        let torbox = FakeTorBox(answers: [.success(other), .success(third)], fallback: fresh)
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now.addingTimeInterval(-9000),
                                          environment: environment(torbox, daemon, clock), measurements: book)
        renewer.update(playing)
        renewer.evaluate()
        try await idle(renewer)
        let calls = await torbox.calls
        XCTAssertEqual(calls.map(\.avoid), [nil, "store-7.apac.tb-cdn.pw"])
        let ops = await daemon.ops
        XCTAssertEqual(ops, [.renew(third.absoluteString)])
        renewer.stop()
    }

    func testOutageSwitchesOnlyWhenOwnedAndNeverForPlaceholders() async throws {
        let clock = Clock(), daemon = FakeDaemon()
        let torbox = FakeTorBox(answers: [], fallback: other)
        let owner = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now,
                                        environment: environment(torbox, daemon, clock))
        owner.update(playing)
        owner.handle(NvpDaemonEvent(kind: .originDown, name: "origin_down", key: nil, at: nil,
                                    reason: "source size is below 1% of the hint and under 64 MiB; likely placeholder/error video"))
        try await idle(owner)
        let afterPlaceholder = await torbox.calls
        XCTAssertTrue(afterPlaceholder.isEmpty, "a placeholder file is a bad source, not a bad server")
        owner.handle(NvpDaemonEvent(kind: .originDown, name: "origin_down", key: nil, at: nil, reason: "origin transport failed"))
        try await idle(owner)
        let ops = await daemon.ops
        XCTAssertEqual(ops, [.swap(other.absoluteString)])
        owner.stop()

        let quiet = FakeTorBox(answers: [], fallback: other)
        let delegated = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now, handlesOutage: false,
                                            environment: environment(quiet, daemon, clock))
        delegated.update(playing)
        delegated.handle(NvpDaemonEvent(kind: .originDown, name: "origin_down", key: nil, at: nil, reason: "origin transport failed"))
        try await idle(delegated)
        let quietCalls = await quiet.calls
        XCTAssertTrue(quietCalls.isEmpty)
        delegated.stop()
    }

    func testAdoptFollowsAnUpgradeAndStopsForANonMediaLink() async throws {
        let clock = Clock(), daemon = FakeDaemon()
        let torbox = FakeTorBox(answers: [], fallback: fresh)
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now,
                                          environment: environment(torbox, daemon, clock))
        renewer.update(playing)
        let upgraded = LinkRenewalTarget(cacheKey: "hash2/0/200", torrentID: "43", fileID: 1, account: "acct",
                                         profile: clock.profile, resolveKey: nil, playbackKey: "tt1")
        renewer.adopt(target: upgraded, url: other, mintedAt: clock.now.addingTimeInterval(-9000))
        renewer.evaluate()
        try await idle(renewer)
        let calls = await torbox.calls
        XCTAssertEqual(calls, [.init(torrentID: "43", fileID: 1, avoid: nil)])
        renewer.adopt(target: upgraded, url: URL(string: "file:///tmp/local.mkv")!, mintedAt: clock.now)
        clock.now = clock.now.addingTimeInterval(9000)
        renewer.evaluate()
        try await idle(renewer)
        let after = await torbox.calls
        XCTAssertEqual(after.count, 1, "a local file is never renewed")
    }

    func testRefusedInstallIsRetriedAfterTheGap() async throws {
        let clock = Clock(), daemon = FakeDaemon()
        await daemon.setAccept(false)
        let torbox = FakeTorBox(answers: [], fallback: fresh)
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now.addingTimeInterval(-9000),
                                          environment: environment(torbox, daemon, clock))
        renewer.update(playing)
        renewer.evaluate()
        try await idle(renewer)
        XCTAssertEqual(renewer.lastOutcome, .refused(.expiring))
        await daemon.setAccept(true)
        clock.now = clock.now.addingTimeInterval(30)
        renewer.evaluate()
        try await idle(renewer)
        let early = await torbox.calls
        XCTAssertEqual(early.count, 1)
        clock.now = clock.now.addingTimeInterval(91)
        renewer.evaluate()
        try await idle(renewer)
        XCTAssertEqual(renewer.lastOutcome, .renewed(.expiring))
        renewer.stop()
    }

    func testClockSamplesOnlyWhilePlaying() async throws {
        let clock = Clock(), daemon = FakeDaemon(), torbox = FakeTorBox(answers: [], fallback: fresh)
        await daemon.setHealth(NvpOriginHealth(["key": "hash/1/100", "bytes_fetched": 0]))
        let counter = Counter()
        var env = environment(torbox, daemon, clock)
        let base = env.stats
        env.stats = { await MainActor.run { counter.value += 1 }; return await base() }
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now, environment: env)
        renewer.update(LinkRenewalActivity(ready: true, paused: true))
        await renewer.tick()
        XCTAssertEqual(counter.value, 0, "a paused player costs nothing")
        renewer.update(playing)
        await renewer.tick()
        XCTAssertEqual(counter.value, 1)
        renewer.stop()
        await renewer.tick()
        XCTAssertEqual(counter.value, 1)
    }
}

/// Mint dating, recovery hand-off and the pure dating helpers.
@MainActor
final class LinkRenewalTimingTests: XCTestCase {
    private let start = URL(string: "https://nexus-1.apac.tb-cdn.pw/dl/abc?token=old")!
    private let fresh = URL(string: "https://nexus-1.apac.tb-cdn.pw/dl/abc?token=new")!
    private let playing = LinkRenewalActivity(ready: true, paused: false, seeking: false, buffering: false)

    private func target(_ clock: Clock) -> LinkRenewalTarget {
        LinkRenewalTarget(cacheKey: "hash/1/100", torrentID: "42", fileID: 7, account: "acct", profile: clock.profile,
                          resolveKey: "acct/hash|1|f2", playbackKey: "tt1")
    }

    private func environment(_ torbox: FakeTorBox, _ daemon: FakeDaemon, _ clock: Clock) -> LinkRenewalEnvironment {
        LinkRenewalEnvironment(
            mint: { try await torbox.mint($0, $1, $2) },
            currentAccount: { clock.account },
            currentProfile: { clock.profile },
            renew: { await daemon.renew($0, $1) },
            swap: { await daemon.swap($0, $1) },
            remember: { _, url, _ in await daemon.remember(url) },
            stats: { nil },
            events: { AsyncStream { $0.finish() } },
            now: { MainActor.assumeIsolated { clock.now } },
            uptime: { MainActor.assumeIsolated { clock.uptime } },
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
    }

    private func settle(_ condition: @MainActor () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func testFreshLinkIsDatedWhenItsMintWasRequestedNotWhenItWasInstalled() async throws {
        let clock = Clock(), daemon = FakeDaemon()
        let torbox = FakeTorBox(answers: [], fallback: fresh)
        await torbox.holdNext()
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now.addingTimeInterval(-9000),
                                          environment: environment(torbox, daemon, clock))
        renewer.update(playing)
        renewer.evaluate()
        let requested = clock.now
        try await settle { await torbox.waiting }
        clock.now = clock.now.addingTimeInterval(40) // a slow mint and swap
        await torbox.release()
        try await settle { !renewer.renewing }
        XCTAssertEqual(renewer.lastOutcome, .renewed(.expiring))
        XCTAssertEqual(renewer.mintedAt, requested, "the next renewal must not be late by the mint time")
        renewer.stop()
    }

    func testRecoveryTakingOverDropsTheRenewalInFlight() async throws {
        let clock = Clock(), daemon = FakeDaemon()
        let torbox = FakeTorBox(answers: [], fallback: fresh)
        await torbox.holdNext()
        let renewer = PlaybackLinkRenewer(target: target(clock), url: start, mintedAt: clock.now.addingTimeInterval(-9000),
                                          environment: environment(torbox, daemon, clock))
        renewer.update(playing)
        renewer.evaluate()
        try await settle { await torbox.waiting }
        renewer.cancelInFlight()
        XCTAssertFalse(renewer.renewing)
        await torbox.release()
        try await Task.sleep(nanoseconds: 30_000_000)
        let ops = await daemon.ops
        XCTAssertTrue(ops.isEmpty, "recovery's link is never overwritten by a stale renewal")
        XCTAssertEqual(renewer.pending, .expiring, "the wish waits for the owner to be ready again")
        renewer.stop()
    }

    func testEarliestMatchingMintWinsAndTheCacheKeyMatchesTorBox() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertNil(LinkRenewalEnvironment.earliestMint([]))
        XCTAssertEqual(LinkRenewalEnvironment.earliestMint([t0, t0.addingTimeInterval(-7200), t0.addingTimeInterval(5)]),
                       t0.addingTimeInterval(-7200),
                       "a link stored late in DebridLinkCache keeps its real (older) TorBox mint time")
        XCTAssertEqual(LinkRenewalEnvironment.torboxResponseKey(account: "acc", torrentID: "42", fileID: 7),
                       "torbox:requestdl:acc:https://api.torbox.app/v1/api:42:7")
        XCTAssertEqual(LinkRenewalEnvironment.torboxResponseKey(account: "acc", torrentID: "42", fileID: nil),
                       "torbox:requestdl:acc:https://api.torbox.app/v1/api:42:all")
        XCTAssertNil(LinkRenewalEnvironment.torboxResponseKey(account: "", torrentID: "42", fileID: 7))
    }
}

/// The embedded player: the renewer starts after the first frame, only for an
/// unambiguous TorBox file, and never outlives the session.
@MainActor
final class EmbeddedSessionLinkRenewalTests: XCTestCase {
    private var directory: URL!
    private let start = URL(string: "https://nexus-1.apac.tb-cdn.pw/dl/abc?token=old")!
    private let fresh = URL(string: "https://nexus-1.apac.tb-cdn.pw/dl/abc?token=new")!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-embedded-renewal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = directory
    }

    override func tearDown() {
        StoreLocation.overrideDirectory = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func identity(account: String = "acct") -> PlaybackIdentity {
        var identity = PlaybackIdentity(itemID: "tt-embedded", mediaType: .movie, title: "Embedded", resumeSeconds: 0)
        identity.cacheKey = "hash/1/100"
        identity.cloudCaptions = CloudCaptionSource(torrentID: "42", videoID: 7, account: account, knownFiles: nil)
        return identity
    }

    private func session(renewal: LinkRenewalEnvironment) -> EmbeddedPlaybackSession {
        EmbeddedPlaybackSession(url: start, identity: identity(), source: nil, torrentID: nil, fileID: nil, torboxKey: "",
                                properties: [:], script: nil, timeline: nil, onState: { _ in }, onTelemetry: { _ in },
                                onNext: {}, onAnotherSource: {},
                                hooks: PlaybackTestHooks(events: AsyncStream { $0.finish() }, embeddedCommand: { _ in },
                                                         renewal: renewal))
    }

    private func renewal(_ torbox: FakeTorBox, _ daemon: FakeDaemon,
                         events: AsyncStream<NvpDaemonEvent>) -> LinkRenewalEnvironment {
        let profile = Settings.shared.activeProfileID
        return LinkRenewalEnvironment(
            mint: { try await torbox.mint($0, $1, $2) },
            currentAccount: { "acct" },
            currentProfile: { profile },
            renew: { await daemon.renew($0, $1) },
            swap: { await daemon.swap($0, $1) },
            remember: { _, _, _ in },
            stats: { nil },
            events: { events },
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
    }

    private func settle(_ condition: @MainActor () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func testRenewerStartsAfterTheFirstFrameAndRenewsTheSameFileQuietly() async throws {
        let daemon = FakeDaemon(), torbox = FakeTorBox(answers: [], fallback: fresh)
        let (events, continuation) = AsyncStream.makeStream(of: NvpDaemonEvent.self)
        let session = session(renewal: renewal(torbox, daemon, events: events))
        session.start()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertNil(session.linkRenewerForTests, "startup owns the daemon and network until the first frame")
        session.handle("playback-restart", nil)
        try await settle { session.linkRenewerForTests != nil }
        XCTAssertNotNil(session.linkRenewerForTests)
        continuation.yield(NvpDaemonEvent(kind: .linkExpiring, name: "link_expiring", key: "HASH/1/100", at: nil, reason: "age"))
        try await settle { await !daemon.ops.isEmpty }
        let ops = await daemon.ops
        XCTAssertEqual(ops, [.renew(fresh.absoluteString)], "an old link renews gently, bodies keep streaming")
        let calls = await torbox.calls
        XCTAssertEqual(calls, [.init(torrentID: "42", fileID: 7, avoid: nil)], "the same torrent file, nothing else")
        session.stop()
        XCTAssertNil(session.linkRenewerForTests)
        continuation.finish()
    }

    func testPausedSessionDefersAnExpiringRenewalAndStopEndsIt() async throws {
        let daemon = FakeDaemon(), torbox = FakeTorBox(answers: [], fallback: fresh)
        let (events, continuation) = AsyncStream.makeStream(of: NvpDaemonEvent.self)
        let session = session(renewal: renewal(torbox, daemon, events: events))
        session.start()
        session.handle("playback-restart", nil)
        try await settle { session.linkRenewerForTests != nil }
        session.handle("pause", true)
        continuation.yield(NvpDaemonEvent(kind: .linkExpiring, name: "link_expiring", key: "hash/1/100", at: nil, reason: "age"))
        try await Task.sleep(nanoseconds: 40_000_000)
        let whilePaused = await torbox.calls
        XCTAssertTrue(whilePaused.isEmpty, "no mint while the viewer is paused")
        session.stop()
        session.handle("pause", false)
        try await Task.sleep(nanoseconds: 40_000_000)
        let afterStop = await torbox.calls
        XCTAssertTrue(afterStop.isEmpty, "a stopped session never renews")
        continuation.finish()
    }

    func testOnlyAnUnambiguousTorBoxFileQualifies() {
        let base = identity()
        func target(_ identity: PlaybackIdentity, url: URL? = nil, torrentID: String? = nil, fileID: Int? = nil,
                    key: String = "", direct: Bool = false, quickStart: Bool = false) -> LinkRenewalTarget? {
            EmbeddedPlaybackSession.renewalTarget(identity: identity, cacheKey: identity.cacheKey, url: url ?? start,
                                                  torrentID: torrentID, fileID: fileID, torboxKey: key, profile: nil,
                                                  direct: direct, quickStart: quickStart)
        }
        XCTAssertEqual(target(base)?.torrentID, "42")
        XCTAssertEqual(target(base, torrentID: "42", fileID: 7)?.fileID, 7)
        XCTAssertNil(target(base, quickStart: true), "a quick-start source is replaced by the pick: never renewed")
        XCTAssertNil(target(base, direct: true), "direct, authenticated and local streams are never renewed")
        XCTAssertNil(target(base, torrentID: "42", fileID: 8), "a cloud file that disagrees with the resolved file")
        XCTAssertNil(target(base, torrentID: "43", fileID: 7))
        XCTAssertNil(target(identity(account: "someone-else"), key: "test-key"),
                     "an account other than the one whose key minted the link")
        XCTAssertNotNil(target(identity(account: DownloadItem.identity(for: "test-key")!), key: "test-key"))
        XCTAssertNil(target(base, url: URL(string: "https://addon.example/resolve/abc")!))
        var noKey = base
        noKey.cacheKey = nil
        XCTAssertNil(target(noKey))
    }
}

/// The legacy daemon session: a TorBox file renews through the quiet renewer,
/// anything else keeps the old full re-resolve.
@MainActor
final class DaemonSessionLinkRenewalTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-renewal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        StoreLocation.overrideDirectory = directory
    }

    override func tearDown() {
        StoreLocation.overrideDirectory = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeSession(url: URL, events: AsyncStream<NvpDaemonEvent>, daemon: FakeDaemon, torbox: FakeTorBox,
                         resolves: Counter, states: @escaping @MainActor (PlaybackState) -> Void) -> DaemonPlaybackSession {
        let profile = Settings.shared.activeProfileID
        let account = DownloadItem.identity(for: "test-key")
        let renewal = LinkRenewalEnvironment(
            mint: { try await torbox.mint($0, $1, $2) },
            currentAccount: { account },
            currentProfile: { profile },
            renew: { await daemon.renew($0, $1) },
            swap: { await daemon.swap($0, $1) },
            remember: { _, _, _ in },
            stats: { nil },
            events: { AsyncStream { $0.finish() } },
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        let hooks = PlaybackTestHooks(
            events: events,
            resolve: { _ in
                await MainActor.run { resolves.value += 1 }
                return URL(string: "https://mirror.example/v.mkv")!
            },
            swap: { _ in true },
            open: { _ in true },
            renewal: renewal)
        var identity = PlaybackIdentity(itemID: "tt-renew", mediaType: .movie, title: "Renew", resumeSeconds: 0)
        identity.cacheKey = "hash/1/100"
        return DaemonPlaybackSession(url: url, identity: identity, source: nil, torrentID: "42", fileID: 7,
                                     torboxKey: "test-key", properties: [:], script: nil, timeline: nil,
                                     onState: states, onTelemetry: { _ in }, onNext: {}, onAnotherSource: {},
                                     hooks: hooks)
    }

    func testTorBoxLinkExpiryRenewsQuietlyWithoutTheSwitchingState() async throws {
        try XCTSkipUnless(Settings.shared.debrid.providerID.lowercased() == "torbox",
                          "renewal targets TorBox sessions only")
        let start = URL(string: "https://nexus-1.apac.tb-cdn.pw/dl/abc?token=old")!
        let fresh = URL(string: "https://nexus-1.apac.tb-cdn.pw/dl/abc?token=new")!
        let daemon = FakeDaemon(), torbox = FakeTorBox(answers: [], fallback: fresh), resolves = Counter()
        let (events, continuation) = AsyncStream.makeStream(of: NvpDaemonEvent.self)
        var states: [PlaybackState] = []
        let session = makeSession(url: start, events: events, daemon: daemon, torbox: torbox, resolves: resolves,
                              states: { states.append($0) })
        session.start()
        XCTAssertNotNil(session.linkRenewerForTests)
        continuation.yield(NvpDaemonEvent(kind: .firstFrame, name: "first_frame", key: "hash/1/100", at: nil, reason: nil))
        continuation.yield(NvpDaemonEvent(kind: .linkExpiring, name: "link_expiring", key: "hash/1/100", at: nil, reason: "status"))
        for _ in 0..<200 {
            let installed = await daemon.ops
            if !installed.isEmpty { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let ops = await daemon.ops
        XCTAssertEqual(ops, [.swap(fresh.absoluteString)])
        let calls = await torbox.calls
        XCTAssertEqual(calls.map(\.torrentID), ["42"])
        XCTAssertEqual(resolves.value, 0, "the old full re-resolve did not run")
        XCTAssertFalse(states.contains { if case .switchingServer = $0 { return true }; return false },
                       "no switching state on the player for a renewal")
        continuation.finish()
        session.stop()
    }

    func testTorBoxLinkThatDiesBeforeTheFirstFrameKeepsTheFullReResolve() async throws {
        try XCTSkipUnless(Settings.shared.debrid.providerID.lowercased() == "torbox",
                          "renewal targets TorBox sessions only")
        let start = URL(string: "https://nexus-1.apac.tb-cdn.pw/dl/abc?token=old")!
        let daemon = FakeDaemon(), torbox = FakeTorBox(answers: [], fallback: start), resolves = Counter()
        let (events, continuation) = AsyncStream.makeStream(of: NvpDaemonEvent.self)
        let session = makeSession(url: start, events: events, daemon: daemon, torbox: torbox, resolves: resolves,
                              states: { _ in })
        session.start()
        XCTAssertNotNil(session.linkRenewerForTests)
        continuation.yield(NvpDaemonEvent(kind: .linkExpiring, name: "link_expiring", key: "hash/1/100", at: nil, reason: "status"))
        for _ in 0..<200 where resolves.value == 0 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(resolves.value, 1, "the renewer only acts on a playing session; startup is not left on a dead link")
        continuation.finish()
        session.stop()
    }

    func testNonTorBoxLinkExpiryKeepsTheFullReResolve() async throws {
        let start = URL(string: "https://addon.example/resolve/abc")!
        let daemon = FakeDaemon(), torbox = FakeTorBox(answers: [], fallback: start), resolves = Counter()
        let (events, continuation) = AsyncStream.makeStream(of: NvpDaemonEvent.self)
        let session = makeSession(url: start, events: events, daemon: daemon, torbox: torbox, resolves: resolves,
                              states: { _ in })
        session.start()
        XCTAssertNil(session.linkRenewerForTests, "addon redirects are never renewed by minting")
        continuation.yield(NvpDaemonEvent(kind: .linkExpiring, name: "link_expiring", key: "hash/1/100", at: nil, reason: "age"))
        for _ in 0..<200 where resolves.value == 0 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(resolves.value, 1)
        let calls = await torbox.calls
        XCTAssertTrue(calls.isEmpty)
        continuation.finish()
        session.stop()
    }
}
