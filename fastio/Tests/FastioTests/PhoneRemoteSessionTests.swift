import Foundation
import Testing
@testable import Fastio

/// All traffic and player commands stay inside the fakes. Nothing binds a port.
@MainActor struct PhoneRemoteSessionTests {
    @MainActor final class Player: PlaybackControlling {
        var playbackControlSample: PlaybackControlSample? = .init(
            sessionID: UUID(), mediaKey: "not-for-the-phone", position: 20, duration: 93,
            paused: false, buffering: false, rate: 1, ready: true)
        var commands: [(PlaybackControlCommand, UUID)] = []
        func applyPlaybackControl(_ command: PlaybackControlCommand, sessionID: UUID) -> Bool {
            commands.append((command, sessionID))
            return true
        }
    }

    @MainActor final class Transport: PhoneRemoteTransport {
        var report: (@MainActor (PhoneRemoteEvent) -> Void)?
        var starts = 0
        var stops = 0
        var selected: UUID?
        var rejected: [UUID] = []
        var sent: [PhoneRemoteUpdate] = []
        func start(_ report: @escaping @MainActor (PhoneRemoteEvent) -> Void) {
            starts += 1
            self.report = report
        }
        func keepOnly(_ peer: UUID) { selected = peer }
        func reject(_ peer: UUID) { rejected.append(peer) }
        func send(_ update: PhoneRemoteUpdate, to peer: UUID) {
            #expect(peer == selected)
            sent.append(update)
        }
        func stop() { stops += 1 }
    }

    @MainActor final class Inputs {
        var profile: UUID? = UUID()
        var permitted = true
        var instant = ContinuousClock.now
    }

    @MainActor final class Fixture {
        let inputs = Inputs()
        let player = Player()
        let service = Transport()
        let ticket = String(repeating: "a", count: 43)
        let phone = UUID()
        lazy var model = PhoneRemoteController(player: player,
            profile: { [inputs] in inputs.profile }, allowed: { [inputs] in inputs.permitted },
            makeTransport: { [service] in service }, now: { [inputs] in inputs.instant },
            makeToken: { [ticket] in ticket })

        func scan() {
            model.start()
            service.report?(.listening("http://192.168.9.5:50123"))
        }
        func pair() {
            scan()
            send(ticket)
            model.approve()
        }
        func send(_ text: String) { service.report?(.message(phone, text)) }
        func advance(_ seconds: Int) { inputs.instant = inputs.instant.advanced(by: .seconds(seconds)) }
    }

    @Test func noListenerOnOpenOrWithoutEligiblePlayback() {
        let f = Fixture()
        #expect(f.model.phase == .off)
        #expect(f.service.starts == 0)
        f.inputs.permitted = false
        f.model.start()
        f.inputs.permitted = true
        f.player.playbackControlSample?.ready = false
        f.model.start()
        f.player.playbackControlSample = nil
        f.model.start()
        #expect(f.service.starts == 0)
    }

    @Test func oneScanAndMacApprovalAreBothRequired() throws {
        let f = Fixture()
        defer { f.model.stop() }
        f.scan()
        #expect(f.model.phase == .scanning)
        #expect(f.model.qrCode != nil)
        #expect(f.model.secondsLeft == 90)
        f.model.start()
        #expect(f.service.starts == 1)
        let other = UUID()
        f.service.report?(.message(other, String(repeating: "b", count: 43)))
        #expect(f.service.rejected == [other])
        #expect(f.service.sent.isEmpty)
        f.send(f.ticket)
        let code = try #require(f.service.sent.first?.code)
        #expect(code.count == 4)
        #expect(f.model.phase == .verifying(code))
        #expect(f.model.qrCode == nil)
        #expect(f.service.selected == f.phone)
        f.send("pause")
        #expect(f.player.commands.isEmpty)
        f.model.approve()
        #expect(f.model.phase == .connected)
        f.service.report?(.message(other, f.ticket))
        f.service.report?(.message(other, "pause"))
        #expect(f.player.commands.isEmpty)
        f.send("pause")
        #expect(f.player.commands.map { $0.0 } == [.init(paused: true)])
        #expect(f.player.commands.first?.1 == f.player.playbackControlSample?.sessionID)
        let json = String(decoding: try JSONEncoder().encode(f.service.sent), as: UTF8.self)
        #expect(!json.contains(f.ticket))
        #expect(!json.contains("not-for-the-phone"))
        #expect(!json.contains("sessionID"))
        #expect(!json.contains("://"))
    }

    @Test func expiryCheckedAtUseEvenWithoutATimerTick() {
        let f = Fixture()
        f.scan()
        f.advance(90)
        f.send(f.ticket)
        #expect(f.service.stops == 1)
        #expect(f.model.qrCode == nil)
        f.scan()
        f.send(f.ticket)
        f.advance(90)
        f.model.approve()
        #expect(f.service.stops == 2)
        f.pair()
        f.advance(4 * 3600)
        f.send("play")
        #expect(f.service.stops == 3)
        #expect(f.player.commands.isEmpty)
    }

    @Test func onlyNarrowBoundedPlaybackCommandsAreDispatched() {
        let f = Fixture()
        f.pair()
        f.player.playbackControlSample?.position = 2
        f.send("back")
        f.send("forward")
        #expect(f.player.commands.count == 1)
        f.advance(1)
        f.player.playbackControlSample?.position = 90
        f.send("forward")
        f.advance(1)
        f.send("play")
        f.advance(1)
        f.player.playbackControlSample?.duration = .nan
        f.send("forward")
        f.advance(1)
        f.player.playbackControlSample?.ready = false
        f.send("pause")
        #expect(f.player.commands.map { $0.0 } == [.init(position: 0), .init(position: 93), .init(paused: false)])
        f.send("stop")
        #expect(f.service.stops == 1)
        #expect(f.player.commands.count == 3)
    }

    @Test(arguments: ["profile", "session", "media", "party", "idle"])
    func remoteCannotFollowReplacementPlayback(_ change: String) {
        let f = Fixture()
        f.pair()
        switch change {
        case "profile": f.inputs.profile = UUID()
        case "session": f.player.playbackControlSample?.sessionID = UUID()
        case "media": f.player.playbackControlSample?.mediaKey = "next"
        case "party": f.inputs.permitted = false
        default: f.player.playbackControlSample = nil
        }
        f.send("play")
        #expect(f.service.stops == 1)
        #expect(f.player.commands.isEmpty)
    }

    @Test func closingAndReopeningInvalidatesCallbacksAndNeverStopsPlayback() {
        let f = Fixture()
        f.pair()
        let stale = f.service.report
        f.model.stop()
        #expect(f.model.phase == .off)
        #expect(f.service.stops == 1)
        f.pair()
        stale?(.message(f.phone, "pause"))
        stale?(.unavailable)
        #expect(f.model.phase == .connected)
        f.send("disconnect")
        #expect(f.service.stops == 2)
        #expect(f.player.commands.isEmpty)
    }

    @Test func connectionLossAndStartupFailureTearDownImmediately() {
        let f = Fixture()
        f.model.start()
        f.service.report?(.unavailable)
        #expect(f.service.stops == 1)
        f.pair()
        f.service.report?(.closed(f.phone))
        #expect(f.service.stops == 2)
        f.send("play")
        #expect(f.player.commands.isEmpty)
    }

    @Test func connectionTimeoutAndRepeatedStatusChecks() {
        let f = Fixture()
        defer { f.model.stop() }
        f.model.start()
        f.advance(20)
        f.model.refresh()
        #expect(f.service.stops == 1)
        f.pair()
        let sent = f.service.sent.count
        f.model.refresh()
        #expect(f.service.sent.count == sent)
        f.player.playbackControlSample?.position = 21
        f.model.refresh()
        #expect(f.service.sent.count == sent + 1)
        #expect(f.service.sent.last?.elapsed == 21)
    }

    @Test func excessiveMessagesCloseTheRemoteWithoutRepeatingCommands() {
        let f = Fixture()
        f.pair()
        for _ in 0..<17 { f.send("pause") }
        #expect(f.player.commands.count == 1)
        #expect(f.service.stops == 1)
    }
}
