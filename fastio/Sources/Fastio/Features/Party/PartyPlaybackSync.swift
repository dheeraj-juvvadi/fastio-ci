import Foundation
import Combine

/// The host samples its player; guests follow the room. Guest changes come
/// from explicit room controls, never from observing corrective player seeks.
@MainActor
final class PartyPlaybackSync: ObservableObject {
    @Published private(set) var status = "Join a room to synchronize playback."
    private let store: PartyStore
    private let player: any PlaybackControlling
    private var binding: String?
    private var previous: PlaybackControlSample?
    private var previousAt: Int64 = 0
    private var lastPublished: Int64 = 0
    private var revision = -1
    private var nudging = false
    private var baseRate = 1.0
    private var lastCommandAt: Int64 = 0
    private var lastSession: UUID?
    private var appliedGuest: PartyPlayback?
    private var guestSettleUntil: Int64 = 0
    private var viewerTask: Task<Void, Never>?
    private var viewerRevision = 0
    private var waitPolicy = PartyBufferWait()
    private var heldSession: UUID?
    private var wasCoordinator = false

    init(store: PartyStore, player: any PlaybackControlling) {
        self.store = store; self.player = player
    }

    func viewerInput(_ payload: String, sample: PlaybackControlSample) {
        guard !store.isCompanion, store.canControl, store.liveConnected, sample.ready,
              let room = store.room, room.media.key == sample.mediaKey,
              let member = store.memberID else { return }
        let fields = payload.split(separator: "|")
        guard fields.count == 4, Int(fields[0]) != nil, let position = Double(fields[1]),
              position.isFinite, position >= 0, position < Double(Int64.max / 2) / 1000,
              fields[2] == "0" || fields[2] == "1", let rate = Double(fields[3]),
              rate.isFinite, (0.25...4.2).contains(rate) else { return }
        if store.isHost {
            if room.playback?.waiting == true {
                waitPolicy.override(store.presence.waiting(for: room.media.key, excluding: member), now: store.now)
                heldSession = nil
                Task { [weak self] in
                    guard let self, store.isHost, store.room?.id == room.id,
                          player.playbackControlSample?.sessionID == sample.sessionID else { return }
                    await store.publishLive(paused: fields[2] == "1", position: Int64(position * 1_000),
                                            rate: min(4, rate), persist: true)
                }
            }
            return
        }
        // Drift correction may temporarily nudge this guest's actual mpv speed. Use
        // the room rate when broadcasting its play/pause/seek input.
        bind(room: room, sample: sample)
        let rateToPublish = room.playback?.rate ?? min(4, rate)
        viewerRevision += 1
        let revision = viewerRevision
        let previous = viewerTask
        viewerTask = Task { [weak self] in
            // A mutation already handed to the server may commit even if the
            // client cancels. Serialize it, then submit only the newest intent.
            await previous?.value
            guard let self, revision == self.viewerRevision else { return }
            defer { if revision == viewerRevision { viewerTask = nil } }
            while store.busy {
                do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
            }
            guard !Task.isCancelled, revision == viewerRevision, store.room?.id == room.id, store.memberID == member,
                  store.canControl, store.liveConnected, !store.isHost,
                  player.playbackControlSample?.sessionID == sample.sessionID else { return }
            await store.publish(paused: fields[2] == "1", position: Int64(position * 1000), rate: rateToPublish)
        }
    }

    /// `@Published` announces every assignment, even an identical one, and the
    /// room screen re-renders for each announcement. Only publish real changes.
    private func show(_ text: String) {
        if status != text { status = text }
    }

    func reset() {
        viewerRevision += 1
        viewerTask?.cancel(); viewerTask = nil
        if let heldSession, player.playbackControlSample?.sessionID == heldSession,
           player.playbackControlSample?.paused == true {
            player.applyPlaybackControl(.init(paused: false), sessionID: heldSession)
        }
        heldSession = nil; waitPolicy = PartyBufferWait(); wasCoordinator = false
        if nudging, let session = lastSession {
            player.applyPlaybackControl(PlaybackControlCommand(rate: baseRate), sessionID: session)
        }
        binding = nil; previous = nil; nudging = false; lastSession = nil
        revision = -1; lastPublished = 0; lastCommandAt = 0
        appliedGuest = nil; guestSettleUntil = 0
    }

    private func bind(room: PartyRoom, sample: PlaybackControlSample) {
        let key = room.id + "|" + sample.sessionID.uuidString + "|" + room.media.key + "|" + (room.host_member_id ?? "")
        if binding != key { reset(); binding = key; lastSession = sample.sessionID }
    }

    private func coordinate(room: PartyRoom, sample: PlaybackControlSample) async -> Bool {
        guard store.coordinatesBuffering, let own = store.memberID else {
            if wasCoordinator { waitPolicy = PartyBufferWait(); heldSession = nil; wasCoordinator = false }
            return false
        }
        wasCoordinator = true
        guard let playback = room.playback, playback.media_key == room.media.key else { return false }
        let waiting = store.presence.waiting(for: room.media.key, excluding: own)
        if heldSession != nil && !playback.waiting {
            // An explicit room command superseded the automatic waiting pause.
            waitPolicy.override(waiting, now: store.now)
            heldSession = nil
        } else if previous?.paused == true && !sample.paused && !playback.waiting {
            waitPolicy.resumed(now: store.now)
        }
        let decision = waitPolicy.decide(paused: playback.paused || sample.paused,
                                         waitingState: playback.waiting, waiters: waiting, now: store.now)
        if let decision {
            let pause = decision == .pause
            let position = pause ? playback.position(at: store.now) : playback.position_ms
            guard player.applyPlaybackControl(.init(paused: pause), sessionID: sample.sessionID) else { return false }
            heldSession = pause ? sample.sessionID : nil
            if store.isHost {
                await store.publishLive(paused: pause, position: position, rate: playback.rate,
                                        persist: true, waiting: pause)
            } else {
                await store.publish(paused: pause, position: position, rate: playback.rate, waiting: pause)
            }
            previous = nil
            if pause { show("Waiting for a room member to finish buffering…") }
            return true
        }
        if playback.waiting {
            if !sample.paused, player.applyPlaybackControl(.init(paused: true), sessionID: sample.sessionID) {
                heldSession = sample.sessionID
            }
            show("Waiting for a room member to finish buffering…")
            return true
        }
        return false
    }

    func tick() async {
        guard let room = store.room else {
            reset(); show("Join a room to synchronize playback."); return
        }
        guard !store.isCompanion else {
            reset(); show("Companion · Playback stays on your other device."); return
        }
        guard store.connected, store.liveConnected else {
            reset(); show("Live playback is not connected. Saved room state does not control this Mac."); return
        }
        guard let sample = player.playbackControlSample, sample.mediaKey == room.media.key else {
            await store.updatePresence(status: .browsing, media: nil)
            if store.isHost, let previous {
                let position = Int64(min(Double(Int64.max / 2 - 1), max(0, previous.position * 1000)))
                await store.publishLive(paused: true, position: position, rate: min(4, previous.rate), persist: true)
            }
            reset(); show("Choose a source for the room’s title to synchronize this Mac."); return
        }
        let gap = (room.playback.map { Double($0.position(at: store.now)) / 1_000 } ?? sample.position) - sample.position
        let behind = !store.isHost && gap.isFinite && gap > 2
        let readiness: PartyReadiness = !sample.ready ? .loading : sample.buffering ? .buffering : behind ? .behind : .ready
        let behindMS = readiness == .behind ? Int64(min(86_400, max(5, (gap / 5).rounded() * 5))) * 1_000 : nil
        await store.updatePresence(status: readiness, media: sample.mediaKey, behind: behindMS)
        guard store.liveConnected, store.room?.id == room.id, store.room?.media.key == room.media.key,
              store.room?.host_member_id == room.host_member_id,
              player.playbackControlSample?.sessionID == sample.sessionID else { return }
        guard sample.ready, sample.position.isFinite, sample.position >= 0,
              sample.rate.isFinite, sample.rate >= 0.25, sample.rate <= 4.2 else {
            reset(); show("Waiting for this player to finish loading…"); return
        }
        bind(room: room, sample: sample)
        let now = store.now
        if await coordinate(room: room, sample: sample) { return }
        if store.isHost {
            if room.host_only == false, let command = room.playback, command.isValid,
               let sender = command.member_id, sender != room.host_member_id,
               store.members.contains(where: { $0.id == sender }),
               command.media_key == room.media.key, command.isNewer(than: appliedGuest) {
                let target = min(max(0, Double(command.position(at: now)) / 1000),
                                 sample.duration > 0 ? sample.duration : .greatestFiniteMagnitude)
                if player.applyPlaybackControl(.init(position: target, paused: command.paused, rate: command.rate),
                                               sessionID: sample.sessionID) {
                    appliedGuest = command; guestSettleUntil = now + 850
                    previous = nil
                }
                return
            }
            if now < guestSettleUntil { return }
            let changed: Bool
            if let previous {
                let elapsed = max(0, Double(now - previousAt)) / 1000
                let expected = previous.position + (previous.paused || previous.buffering ? 0 : elapsed * previous.rate)
                changed = previous.paused != sample.paused || previous.buffering != sample.buffering ||
                          abs(previous.rate - sample.rate) > 0.001 || abs(expected - sample.position) > 0.8
            } else { changed = true }
            previous = sample; previousAt = now
            if changed || revision != store.connectionRevision || now - lastPublished >= 5_000 {
                let persist = changed || revision != store.connectionRevision
                revision = store.connectionRevision; lastPublished = now
                let position = Int64(min(Double(Int64.max / 2 - 1), sample.position * 1000))
                await store.publishLive(paused: sample.paused || sample.buffering, position: position,
                                        rate: min(4, sample.rate), persist: persist)
            }
            show(sample.buffering ? "Host is buffering. Guests wait at the shared position." : "Live · Your player controls the room.")
            return
        }
        if viewerTask != nil { return }
        guard let playback = room.playback, playback.isValid,
              let sender = playback.member_id, playback.media_key == room.media.key,
              sender == room.host_member_id || (room.host_only == false && store.members.contains(where: { $0.id == sender })) else {
            show("Live connected · Waiting for the host’s player…"); return
        }
        guard !sample.buffering else { show("Buffering · Will catch up to the host when ready."); return }
        baseRate = playback.rate
        var target = Double(playback.position(at: now)) / 1000
        if sample.duration.isFinite, sample.duration > 0 { target = min(target, sample.duration) }
        let drift = sample.position - target
        var command = PlaybackControlCommand()
        if sample.paused != playback.paused { command.paused = playback.paused }
        if abs(drift) > (playback.paused ? 0.5 : 1.5) {
            command.position = target; nudging = false
        } else if !playback.paused, abs(drift) > (nudging ? 0.08 : 0.25) {
            nudging = true
        } else { nudging = false }
        let rate = nudging ? max(0.25, min(4.2, baseRate * (drift > 0 ? 0.95 : 1.05))) : baseRate
        if abs(sample.rate - rate) > 0.001 { command.rate = rate }
        // Give asynchronous mpv seek/property observations time to settle. New
        // pause/play commands can bypass the seek cooldown.
        if command.position != nil, now - lastCommandAt < 1_000 { command.position = nil }
        if command != PlaybackControlCommand(), player.applyPlaybackControl(command, sessionID: sample.sessionID) {
            if command.position != nil { lastCommandAt = now }
        }
        show(playback.waiting ? "Waiting for the room to be ready…"
            : (room.host_only == false ? "Live · Everyone can control playback." : "Live · Following the host’s play, pause and seek."))
    }
}
