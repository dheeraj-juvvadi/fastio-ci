import AppKit
import Combine
import Testing
@testable import Fastio

/// Real window coordinates and registrations, with a virtual event clock.
/// The window is never presented. No event monitor, settings or network.
@MainActor
struct PreheatDwellTests {
    @MainActor private final class Shelf: PreheatTargetSource {
        let host: NSWindow
        var window: NSWindow? { host }
        let viewport = PreheatViewport(size: CGSize(width: 1280, height: 900), scale: 2)
        let center = CGPoint(x: 396, y: 576)
        var cards: [PreheatTarget] = (0..<20).map { i in
            let rect = CGRect(x: (i % 5) * 160, y: (i / 5) * 232, width: 152, height: 224)
            return PreheatTarget(id: "card-\(i)", rect: rect)
        }
        var visible = true
        var destination: PreheatDestination?
        var isStreamButton: Bool { destination?.streamIntent != nil }
        var point: CGPoint?
        var time: TimeInterval = 100
        var reads: [String] = []
        var local: [Bool] = []
        var plays = 0
        var deadlines: [TimeInterval] = []
        private var timers: [(TimeInterval, AsyncStream<Void>.Continuation)] = []
        lazy var model = PreheatCoordinator(read: { [weak self] destination, _ in
            guard case let .poster(item, diskOnly) = destination else {
                Issue.record("A stationary pointer admitted a non-poster")
                return
            }
            self?.reads.append(item.id)
            self?.local.append(diskOnly)
        }, playback: { [weak self] _ in self?.plays += 1 }, now: { [weak self] in self?.time ?? 0 },
            sleepUntil: { [weak self] in try await self?.sleep(until: $0) },
            pointer: { [weak self] _ in self?.point })

        init() {
            _ = NSApplication.shared
            host = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 900),
                            styleMask: .borderless, backing: .buffered, defer: true)
            host.isReleasedWhenClosed = false
            model.preheatTarget(self)
        }

        func close() {
            model.reset(endingSession: true)
            for (_, timer) in timers { timer.finish() }
            host.close()
        }

        func appendPreheatTargets(to targets: inout [PreheatTarget]) {
            if visible { targets.append(contentsOf: cards) }
        }

        func preheatDestination(for id: String) -> PreheatDestination? {
            destination ?? .poster(MediaItem(id: id, type: .movie, name: "Fixture",
                                             background: "https://art.invalid/\(id)"), diskOnly: false)
        }

        private func sleep(until deadline: TimeInterval) async throws {
            try Task.checkCancellation()
            deadlines.append(deadline)
            if time < deadline {
                let timer = AsyncStream<Void>.makeStream()
                timers.append((deadline, timer.continuation))
                for await _ in timer.stream { break }
            }
            try Task.checkCancellation()
        }

        func advance(to next: TimeInterval) async {
            time = next
            let due = timers.filter { $0.0 <= next }
            timers.removeAll { $0.0 <= next }
            for (_, timer) in due { timer.finish() }
            // Drain the timer, the main-actor read and the expiry task.
            for _ in 0..<4 { await Task(priority: .utility) { @MainActor in }.value }
        }

        func move(_ location: CGPoint, at timestamp: TimeInterval) {
            time = timestamp
            point = location
            model.move(to: location, at: time, in: host, viewport: viewport)
        }

        // The shipped 60 Hz reach, stopping at frame 27 before mouse-down.
        func approach(base: TimeInterval = 100) {
            for frame in 0...27 {
                let u = Double(frame) / 36
                let progress = u * u * u * (10 + u * (-15 + 6 * u))
                move(CGPoint(x: center.x + 285 * (1 - progress), y: center.y), at: base + Double(frame) / 60)
            }
        }
    }

    @Test func lastMoveDuringMomentumFindsTheNewlyVisiblePosterBeforeClick() async {
        let s = Shelf()
        defer { s.close() }
        s.visible = false
        s.model.scroll(at: 100)
        s.move(CGPoint(x: 236, y: 576), at: 100.04)
        s.model.scroll(at: 100.10)
        s.move(s.center, at: 100.13)
        await s.advance(to: 100.34)
        #expect(s.reads.isEmpty)
        s.visible = true
        await s.advance(to: 100.49)
        #expect(s.reads.isEmpty)
        await s.advance(to: 100.52)
        #expect(s.reads == ["card-12"])
        #expect(s.local == [true])
        #expect(s.model.stats.hits == 0)
        await s.advance(to: 101.30) // The old 750 ms timeout has passed.
        s.move(CGPoint(x: 397, y: 575), at: 101.35)
        #expect(s.model.activeID == "card-12")
        #expect(s.model.stats.misses == 0)
        s.model.click(at: s.center, time: 101.52, in: s.host)
        #expect(s.model.stats.hits == 1)
        #expect(abs(s.model.stats.averageLeadMs - 1000) < 0.001)
        await s.advance(to: 110)
        #expect(s.reads.count == 1)
        #expect(s.plays == 0)
        #expect(s.model.stats.misses == 0)
    }

    @Test func aTerminalWheelEventCanBeTheLastPointerEvent() async {
        let s = Shelf()
        defer { s.close() }
        s.point = s.center
        s.model.scroll(at: 100, resting: (s.center, s.host, s.viewport))
        await s.advance(to: 100.2)
        // Momentum cancels the tentative end of direct input.
        s.model.scroll(at: 100.21)
        await s.advance(to: 100.7)
        #expect(s.reads.isEmpty)
        s.model.scroll(at: 100.75, resting: (s.center, s.host, s.viewport))
        await s.advance(to: 101.14)
        #expect(s.reads.isEmpty)
        await s.advance(to: 101.17)
        #expect(s.reads == ["card-12"])
        #expect(s.local == [true])
        s.model.click(at: s.center, time: 101.37, in: s.host)
        #expect(s.model.stats.hits == 1)
        #expect(abs(s.model.stats.averageLeadMs - 200) < 0.001)
    }

    @Test func clickAfterQuietButBeforeDwellIsAMissAndCancelsTheTimer() async {
        let s = Shelf()
        defer { s.close() }
        s.model.scroll(at: 100)
        s.move(s.center, at: 100.2)
        s.model.click(at: s.center, time: 100.3, in: s.host)
        await s.advance(to: 101)
        #expect(s.reads.isEmpty)
        #expect(s.model.stats.misses == 1)
        #expect(s.model.stats.hits == 0)
    }

    @Test func fastSweepOnlyWarmsItsRestingPointAndExpiresOnce() async {
        let s = Shelf()
        defer { s.close() }
        for i in 0...11 {
            s.move(CGPoint(x: i * 36, y: 576), at: 100 + Double(i) / 120)
        }
        await s.advance(to: 100.2)
        #expect(s.reads.isEmpty)
        await s.advance(to: 100.25)
        #expect(s.reads == ["card-12"])
        #expect(s.local == [true])
        await s.advance(to: 101.1)
        #expect(s.model.activeID == "card-12")
        await s.advance(to: 103.3)
        #expect(s.model.activeID == nil)
        let waits = s.deadlines
        await s.advance(to: 500)
        #expect(s.deadlines == waits)
        #expect(s.model.stats.misses == 1)
        #expect(s.model.stats.cancelledFalseStarts == 1)
        #expect(s.reads.count == 1)
        #expect(s.plays == 0)
    }

    @Test func staleOrAmbiguousDwellCannotStartWork() async {
        enum Change: CaseIterable {
            case scroll, reset, profile, remove, invalidate, hidden, replaced, pointerMoved, unfocused, overlap
            case navigation, playback, earlyClick
        }
        for change in Change.allCases {
            let s = Shelf()
            defer { s.close() }
            s.move(s.center, at: 100)
            await s.advance(to: 100.05)
            switch change {
            case .scroll: s.model.scroll(at: 100.06)
            case .reset: s.model.reset()
            case .profile: s.model.reset(endingSession: true)
            case .remove: s.model.remove(s)
            case .invalidate: s.model.invalidate(s)
            case .hidden: s.visible = false
            case .replaced: s.cards[12] = PreheatTarget(id: "replacement", rect: s.cards[12].rect)
            case .pointerMoved: s.point = CGPoint(x: 236, y: 576)
            case .unfocused: s.point = nil
            case .overlap: s.cards.append(PreheatTarget(id: "twin", rect: s.cards[12].rect))
            case .navigation: s.destination = .navigation(.search)
            case .playback:
                let item = MediaItem(id: "movie", type: .movie, name: "Fixture")
                let scope = PlaybackSourceAttempt.Scope(profile: UUID(), account: nil, resolverAccount: "offline")
                s.destination = .playback(.init(item: item, action: .play, scope: scope))
            case .earlyClick:
                s.model.click(at: s.center, time: 100.07, in: s.host)
                #expect(s.model.stats.misses == 1)
            }
            await s.advance(to: 100.5)
            #expect(s.model.activeID == nil, "\(change)")
            #expect(s.reads.isEmpty, "\(change)")
            #expect(s.plays == 0, "\(change)")
            #expect(s.model.stats.hits == 0, "\(change)")
        }
    }

    @Test func queuedWorkAndMouseDownAlreadyInTheEventQueueCannotEarnHits() async {
        for runRead in [false, true] {
            let s = Shelf()
            defer { s.close() }
            s.approach()
            #expect(s.model.activeID == "card-12")
            if runRead { await s.advance(to: 100.55) }
            s.model.click(at: s.center, time: 100.50, in: s.host)
            await s.advance(to: 101)
            #expect(s.reads.count == (runRead ? 1 : 0))
            #expect(s.model.stats.hits == 0)
            #expect(s.model.stats.misses == 1)
            #expect(s.model.stats.averageLeadMs == 0)
        }
    }

    @Test func aRealMotionReadSurvivesRestWithoutBeingCountedTwice() async {
        let s = Shelf()
        defer { s.close() }
        s.approach()
        await s.advance(to: 100.46)
        #expect(s.local == [false])
        s.move(s.center, at: 100.80) // A correction after the 180 ms trajectory gap.
        await s.advance(to: 101.25)
        #expect(s.reads == ["card-12"])
        #expect(s.model.stats.misses == 0)
        s.model.click(at: s.center, time: 101.46, in: s.host)
        #expect(s.model.stats.hits == 1)
        #expect(abs(s.model.stats.averageLeadMs - 1000) < 0.001)
        #expect(s.plays == 0)
    }

    @Test func movingOffAnAdmittedPosterAndClickingElsewhereCountsOneMiss() async {
        let s = Shelf()
        defer { s.close() }
        s.move(s.center, at: 100)
        await s.advance(to: 100.17)
        #expect(s.model.activeID == "card-12")
        let other = CGPoint(x: 236, y: 576)
        s.move(other, at: 100.25)
        s.model.click(at: other, time: 100.26, in: s.host)
        #expect(s.model.stats.misses == 1)
        #expect(s.model.stats.hits == 0)
        #expect(s.model.stats.cancelledFalseStarts == 1)
        #expect(s.model.activeID == nil)
    }

    @Test func pointerHitsAndAcceptedStreamWarmupsAreIndependentAndScoped() async {
        let s = Shelf()
        defer { s.close() }
        let hud = PreheatDebugOverlay(frame: CGRect(origin: .zero, size: s.viewport.size))
        s.host.contentView = hud
        s.model.overlay = hud
        let scope = PlaybackSourceAttempt.Scope(profile: UUID(), account: nil, resolverAccount: "offline")
        let other = PlaybackSourceAttempt.Scope(profile: UUID(), account: nil, resolverAccount: "offline")
        let observation = PlaybackWarmSlot.observeAdmissions(currentScope: { scope }) { hud.acceptedWarmups += 1 }
        defer { observation.cancel() }
        let slot = PlaybackWarmSlot(send: { target, _ in target.key != "rejected" }, discard: { _, _ in })
        defer { slot.cancel() }
        func target(_ key: String, _ owner: PlaybackSourceAttempt.Scope) -> PlaybackWarmTarget {
            PlaybackWarmTarget(kind: .details, scope: owner, key: key, url: "https://media.invalid/\(key)")
        }

        #expect(hud.readout == "Pointer hits —  ·  Stream warmups accepted 0")
        s.move(s.center, at: 100)
        s.model.click(at: s.center, time: 100.02, in: s.host)
        slot.start(target("cancelled", scope))
        slot.cancel()
        slot.start(target("rejected", scope))
        await s.advance(to: 100.1)
        slot.start(target("foreign", other))
        await s.advance(to: 100.2)
        #expect(hud.acceptedWarmups == 0)
        slot.start(target("accepted", scope))
        await s.advance(to: 100.3)
        #expect(!slot.start(target("accepted", scope)))
        #expect(hud.readout == "Pointer hits 0/1 (0.0%)  ·  Stream warmups accepted 1")
        s.move(s.center, at: 100.4)
        await s.advance(to: 100.6)
        s.model.click(at: s.center, time: 100.8, in: s.host)
        #expect(hud.readout == "Pointer hits 1/2 (50.0%) · 200 ms lead  ·  Stream warmups accepted 1")
        s.model.reset(endingSession: true)
        observation.cancel()
        slot.start(target("after-disconnect", scope))
        await s.advance(to: 101)
        #expect(hud.readout == "Pointer hits —  ·  Stream warmups accepted 0")
    }

    @Test func manualPickerRunsOnlyAnActualStreamButtonAndNeverRepeatsItsDwell() async {
        let s = Shelf()
        defer { s.close() }
        s.model.streamsOnly = true
        s.approach()
        await s.advance(to: 100.70)
        #expect(s.model.activeID == nil)
        #expect(s.reads.isEmpty)
        s.model.reset()
        let hover = StreamHoverWarmup()
        let scope = PlaybackSourceAttempt.Scope(profile: UUID(), account: nil, resolverAccount: "offline")
        let item = MediaItem(id: "film", type: .movie, name: "Fixture")
        let source = PlayerBridge.PlaybackSource(addonBase: nil, type: "movie", id: item.id,
            season: nil, episode: nil, matchToken: nil, matchName: nil)
        let action = PreheatPlayback.Action.stream(Stream(url: "https://media.invalid/film"),
                                                   source: source, startFromBeginning: true)
        s.destination = .playback(.init(item: item, action: action, scope: scope,
                                        claimStream: { hover.claim("card-12", predicted: true) }))
        #expect(hover.update("card-12", hot: true))
        s.approach(base: 101)
        await s.advance(to: 101.46)
        #expect(s.model.activeID == "card-12")
        #expect(s.plays == 1)
        #expect(s.reads.isEmpty)
        #expect(!hover.claim("card-12", predicted: false))
        s.model.click(at: s.center, time: 101.6, in: s.host)
        #expect(s.model.stats.hits == 1)
    }
}
