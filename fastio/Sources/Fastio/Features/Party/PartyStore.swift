import Foundation
import Combine

/// One outstanding mutation at a time. Count the time spent waiting for
/// its reply toward the next coalescing window.
struct PartySaveWindow {
    private static let interval: Duration = .milliseconds(1_500)
    private(set) var deadline: ContinuousClock.Instant?
    private var inFlightSince: ContinuousClock.Instant?

    mutating func request(at now: ContinuousClock.Instant) {
        guard deadline == nil else { return }
        deadline = (inFlightSince ?? now).advanced(by: Self.interval)
    }

    mutating func sending(at now: ContinuousClock.Instant) {
        deadline = nil
        inFlightSince = now
    }

    mutating func finished() {
        inFlightSince = nil
    }
}

@MainActor
final class PartyStore: ObservableObject {
    let chat = PartyChatStore()
    let presence = PartyPresenceBook()
    private var sentPresence: PartyMemberPresence?
    private var sentPresenceAt: Int64 = 0
    typealias RPC = (String, [String: Any]) async throws -> Data
    @Published private(set) var room: PartyRoom?
    @Published private(set) var members: [PartyMember] = []
    @Published private(set) var memberID: String?
    @Published private(set) var preview: PartyPreview?
    @Published private(set) var busy = false
    @Published private(set) var isCompanion = false
    @Published private(set) var connected = false
    @Published private(set) var message: String?
    @Published private(set) var liveConnected = false
    @Published private(set) var liveMessage: String?
    typealias RealtimeFactory = (String, String) -> any PartyRealtimeConnecting
    private var realtimeFactory: RealtimeFactory?
    private var realtime: (any PartyRealtimeConnecting)?
    private var channelVersion = 0
    private var nextReconnect: Int64 = 0
    private var lastHeartbeat: Int64 = 0
    private var guestValidation: Task<Void, Never>?
    private var persistTask: Task<Void, Never>?
    private var saveWindow = PartySaveWindow()
    private let localClock: () -> Int64
    private(set) var connectionRevision = 0
    private var generation = 0
    private var previewVersion = 0
    private var rpc: RPC?
    private var identity: [String: Any] = [:]
    private var deviceID = UUID().uuidString
    private var clockOffset: Int64 = 0
    var isHost: Bool { !isCompanion && memberID != nil && memberID == room?.host_member_id }
    var canControl: Bool { !isCompanion && connected && (room?.host_only == false || isHost) }
    var now: Int64 { localClock() + clockOffset }

    init(clock: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        localClock = clock
    }

    func configure(name: String, profileIndex: Int?, realtime: RealtimeFactory? = nil, rpc: @escaping RPC) {
        reset()
        self.rpc = rpc
        realtimeFactory = realtime
        identity = ["p_device_id": deviceID, "p_display_name": name,
                    "p_avatar_url": NSNull(), "p_avatar_color": NSNull()]
        if let profileIndex { identity["p_profile_index"] = profileIndex }
    }
    func reset() {
        chat.reset()
        isCompanion = false
        generation += 1
        stopRealtime()
        realtimeFactory = nil; liveMessage = nil; nextReconnect = 0; lastHeartbeat = 0
        rpc = nil
        room = nil; members = []; memberID = nil; preview = nil
        busy = false; connected = false; message = nil; clockOffset = 0
        // A new profile/session must never inherit a former member's device identity.
        deviceID = UUID().uuidString
    }
    var canLinkCompanion: Bool { identity["p_profile_index"] as? Int != nil }
    func linkCompanion() async {
        guard !busy, room == nil, let index = identity["p_profile_index"] as? Int else { return }
        isCompanion = true
        await perform("watch_party_link_profile", params: ["p_device_id": deviceID, "p_profile_index": index], startsRoom: true)
        if room == nil { isCompanion = false }
    }

    func clearPreview() { previewVersion += 1; preview = nil }
    func create(media: PartyMedia) async {
        guard room == nil else { return }
        var params = identity
        params["p_media"] = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(media))
        params["p_playback"] = NSNull()
        await perform("watch_party_create", params: params, startsRoom: true)
    }
    func join(code: String) async {
        guard room == nil else { return }
        guard PartyCode.valid(code) else { message = PartyFailure(code: "code").localizedDescription; return }
        var params = identity
        params["p_code"] = PartyCode.normalize(code)
        await perform("watch_party_join", params: params, startsRoom: true)
    }
    func inspect(code: String) async {
        guard !busy, let rpc else { return }
        clearPreview()
        let version = previewVersion
        guard PartyCode.valid(code) else { message = PartyFailure(code: "code").localizedDescription; return }
        busy = true; message = nil
        let epoch = generation
        defer { if epoch == generation { busy = false } }
        do {
            let data = try await rpc("watch_party_preview", ["p_code": PartyCode.normalize(code)])
            guard epoch == generation else { return }
            guard version == previewVersion else { return }
            let result = try JSONDecoder().decode(PartyPreview.self, from: data)
            if let error = result.error { throw PartyFailure(code: error) }
            preview = result
        } catch { if epoch == generation, !Task.isCancelled { fail(error) } }
    }
    func refresh() async {
        if isCompanion, let index = identity["p_profile_index"] as? Int, let memberID {
            await perform("watch_party_link_profile", params: ["p_device_id": deviceID, "p_profile_index": index, "p_member_id": memberID])
        } else { await perform("watch_party_heartbeat", params: roomParams) }
        if connected { lastHeartbeat = localClock(); chat.refreshIfUsed() }
    }

    /// Called by the app-scoped session, even when the room screen is hidden.
    func maintainConnection() async {
        guard room != nil, !busy else { return }
        if localClock() - lastHeartbeat >= 120_000 {
            lastHeartbeat = localClock()
            await refresh()
        }
        guard room != nil, realtime == nil, realtimeFactory != nil, localClock() >= nextReconnect else { return }
        if !connected { await refresh() }
        if connected { openRealtime() }
    }

    func reconnect() async {
        stopRealtime(); nextReconnect = 0
        await refresh()
        if connected { openRealtime() }
    }

    private func openRealtime() {
        guard realtime == nil, let room, let memberID, let realtimeFactory else { return }
        channelVersion += 1
        let version = channelVersion, epoch = generation
        let channel = realtimeFactory(room.id, memberID)
        realtime = channel
        liveMessage = "Connecting live playback…"
        channel.start(onEvent: { [weak self] event, payload in
            guard let self, self.generation == epoch, self.channelVersion == version else { return }
            self.receive(event: event, payload: payload, roomID: room.id)
        }, onConnection: { [weak self] joined in
            guard let self, self.generation == epoch, self.channelVersion == version else { return }
            if !joined {
                self.stopRealtime()
                self.nextReconnect = self.localClock() + 10_000
                self.liveMessage = "Live connection unavailable. Playback is not synchronized. Retrying…"
                return
            }
            Task { [weak self] in
                guard let self else { return }
                // Revalidate membership before accepting traffic after any join/rejoin.
                while self.busy, self.generation == epoch, self.channelVersion == version {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                }
                guard self.generation == epoch, self.channelVersion == version else { return }
                await self.refresh()
                guard self.generation == epoch, self.channelVersion == version, self.connected else { return }
                self.liveConnected = true; self.liveMessage = nil; self.connectionRevision += 1
                guard !self.isCompanion else { return }
                let data = try? JSONSerialization.data(withJSONObject: ["member_id": memberID])
                if let data { try? await channel.send(event: "state_request", payload: data) }
            }
        })
    }

    var coordinatesBuffering: Bool {
        guard !isCompanion, connected, liveConnected, let memberID, let room else { return false }
        if isHost { return true }
        guard room.host_only == false, presence.hasSnapshot,
              room.host_member_id.flatMap({ presence.entries[$0] }) == nil else { return false }
        return members.first(where: { $0.id == memberID || presence.entries[$0.id] != nil })?.id == memberID
    }

    func updatePresence(status: PartyReadiness, media: String?, behind: Int64? = nil) async {
        guard !isCompanion, connected, liveConnected, let memberID, let realtime else { return }
        let timestamp = localClock()
        presence.prune(members: Set(members.map(\.id)), now: timestamp)
        let value = PartyMemberPresence(member_id: memberID, status: status, media_key: media, behind_ms: behind)
        presence.set(value, now: timestamp)
        guard sentPresence != value || timestamp - sentPresenceAt >= 10_000,
              let payload = try? JSONEncoder().encode(value) else { return }
        sentPresence = value; sentPresenceAt = timestamp
        let version = channelVersion
        do {
            try await realtime.track(payload)
            guard version == channelVersion else { return }
            try await realtime.send(event: "status", payload: payload)
        } catch {
            guard version == channelVersion else { return }
            stopRealtime(); nextReconnect = localClock() + 10_000
        }
    }

    private func stopRealtime() {
        presence.reset(); sentPresence = nil; sentPresenceAt = 0
        guestValidation?.cancel(); guestValidation = nil
        channelVersion += 1
        persistTask?.cancel(); persistTask = nil; saveWindow = PartySaveWindow()
        realtime?.close(); realtime = nil; liveConnected = false
    }

    private func receive(event: String, payload: Data, roomID: String) {
        guard let room, room.id == roomID else { return }
        if event == "_presence_state" || event == "_presence_diff" {
            if let memberID, !isCompanion {
                presence.receive(payload, snapshot: event == "_presence_state", members: Set(members.map(\.id)),
                                 own: memberID, now: localClock())
            }
            return
        }
        guard liveConnected else { return }
        if event == "status", !isCompanion {
            if let status = try? JSONDecoder().decode(PartyMemberPresence.self, from: payload),
               status.member_id != memberID, members.contains(where: { $0.id == status.member_id }) {
                presence.set(status, now: localClock())
            }
            return
        }
        if event == "state_request" { sentPresence = nil }
        if event == "chat" {
            // The private channel is a notification; authenticated room history
            // supplies canonical sender identity and message IDs.
            chat.receiveHint(payload)
        } else if event == "state", let candidate = try? JSONDecoder().decode(PartyPlayback.self, from: payload) {
            guard !isCompanion, let sender = candidate.member_id, sender != memberID,
                  sender == room.host_member_id || (room.host_only == false && members.contains(where: { $0.id == sender })),
                  candidate.media_key == room.media.key,
                  candidate.isValid, candidate.at <= now + 10_000,
                  candidate.isNewer(than: room.playback) else { return }
            if sender != room.host_member_id {
                // Guest controls are committed by RPC first. Re-read the server
                // state; a peer-supplied sender ID must not authorize a command.
                let epoch = generation, version = channelVersion
                guestValidation?.cancel()
                guestValidation = Task { [weak self] in
                    guard let self else { return }
                    // Nuvio broadcasts first and debounces persistence. Fastio
                    // guests persist first, so their first read normally suffices.
                    for attempt in 0..<2 {
                        if attempt == 1 {
                            do { try await Task.sleep(for: .milliseconds(1_800)) } catch { return }
                        }
                        while self.busy {
                            do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
                        }
                        guard !Task.isCancelled, self.generation == epoch, self.channelVersion == version,
                              self.room?.host_only == false, candidate.isNewer(than: self.room?.playback) else { return }
                        await self.refresh()
                    }
                }
            } else { self.room?.playback = candidate }
        } else if event == "state_request", isHost {
            connectionRevision += 1 // publish a fresh player sample, never an old saved position
        } else if ["control", "member_joined", "member_left", "ended", "media"].contains(event) {
            // Membership and media come from authenticated RPC, not untrusted broadcast fields.
            // Suspend live control until that snapshot has been checked.
            stopRealtime(); nextReconnect = 0; lastHeartbeat = 0
        }
    }

    /// Automatic host publication; local state updates before awaiting the wire so
    /// a concurrent player tick cannot reuse a sequence. Saved-state RPC is debounced.
    func publishLive(paused: Bool, position: Int64, rate: Double, persist: Bool, waiting: Bool = false) async {
        guard liveConnected, connected, isHost, let room, let realtime,
              position >= 0, rate.isFinite, rate >= 0.25, rate <= 4,
              (room.playback?.seq ?? 0) < Int64.max - 1 else { return }
        let next = PartyPlayback(seq: (room.playback?.seq ?? 0) + 1, member_id: memberID,
                                 paused: paused, position_ms: position, rate: rate, at: now, media_key: room.media.key, waiting: waiting)
        guard let data = try? JSONEncoder().encode(next) else { return }
        self.room?.playback = next
        let epoch = generation, version = channelVersion
        do { try await realtime.send(event: "state", payload: data) }
        catch {
            guard epoch == generation, version == channelVersion else { return }
            stopRealtime(); nextReconnect = localClock() + 10_000
            liveMessage = "Live connection lost. Playback is not synchronized. Retrying…"
            return
        }
        guard epoch == generation, version == channelVersion, persist else { return }
        saveWindow.request(at: .now)
        guard persistTask == nil else { return }
        // Coalesce rapid changes, but never cancel a mutation already in flight:
        // URLSession cancellation is not evidence that the server did not save it.
        persistTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == epoch, self.channelVersion == version { self.persistTask = nil }
            }
            while let deadline = self.saveWindow.deadline {
                if deadline > .now {
                    do { try await Task.sleep(until: deadline, tolerance: .milliseconds(15), clock: .continuous) }
                    catch { return }
                }
                while self.busy, !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                }
                guard !Task.isCancelled, self.generation == epoch, self.channelVersion == version,
                      self.isHost, let playback = self.room?.playback, playback.member_id == self.memberID,
                      let value = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(playback)) else { return }
                self.saveWindow.sending(at: .now)
                await self.perform("watch_party_update", params: self.roomParams.merging(["p_playback": value]) { _, b in b })
                guard !Task.isCancelled, self.generation == epoch, self.channelVersion == version else { return }
                self.saveWindow.finished()
            }
        }
    }

    func shareRelease(_ hint: PartyReleaseHint?) async {
        guard isHost, connected, var media = room?.media else { return }
        media.source = hint
        guard let payload = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(media)) else { return }
        await perform("watch_party_update", params: roomParams.merging(["p_media": payload]) { _, new in new })
    }

    func setHostOnly(_ value: Bool) async {
        guard isHost, connected else { return }
        await perform("watch_party_set_host_only", params: roomParams.merging(["p_host_only": value]) { _, b in b })
    }
    func publish(paused: Bool, position: Int64, rate: Double, waiting: Bool = false) async {
        guard canControl, let room, position >= 0, position < Int64.max / 2, rate.isFinite, rate >= 0.25, rate <= 4,
              (room.playback?.seq ?? 0) < Int64.max - 1 else { return }
        let playback = PartyPlayback(seq: (room.playback?.seq ?? 0) + 1, member_id: memberID,
                                     paused: paused, position_ms: position, rate: rate, at: now, media_key: room.media.key, waiting: waiting)
        guard let value = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(playback)) else { return }
        let epoch = generation, version = channelVersion
        await perform("watch_party_update", params: roomParams.merging(["p_playback": value]) { _, b in b })
        guard generation == epoch, channelVersion == version, liveConnected,
              self.room?.playback == playback, let realtime,
              let data = try? JSONEncoder().encode(playback) else { return }
        try? await realtime.send(event: "state", payload: data)
    }
    func removeMember(_ id: String) async {
        guard connected, isHost, id != memberID, members.contains(where: { $0.id == id }) else { return }
        await perform("watch_party_remove_member", params: roomParams.merging(["p_member_id": id]) { _, new in new })
    }

    func endRoom() async {
        guard connected, isHost else { return }
        await exitRoom(using: "watch_party_end")
    }

    func leave() async {
        if isCompanion { clearRoom(); message = nil; return }
        await exitRoom(using: "watch_party_leave")
    }

    private func exitRoom(using operation: String) async {
        guard !busy, let rpc, room != nil else { return }
        let params = roomParams
        let epoch = generation
        busy = true
        defer { if epoch == generation { busy = false } }
        do {
            let data = try await rpc(operation, params)
            guard epoch == generation, !Task.isCancelled else { return }
            let snapshot = try JSONDecoder().decode(PartySnapshot.self, from: data)
            if let error = snapshot.error { throw PartyFailure(code: error) }
            guard snapshot.ok == true || snapshot.party != nil else { throw PartyFailure(code: "response") }
            clearRoom(); message = nil
        } catch { if epoch == generation, !Task.isCancelled { fail(error) } }
    }
    private var roomParams: [String: Any] {
        ["p_party_id": room?.id ?? "", "p_device_id": deviceID]
    }
    private func clearRoom() {
        generation += 1
        previewVersion += 1
        busy = false
        isCompanion = false
        chat.reset()
        stopRealtime()
        room = nil; members = []; memberID = nil; connected = false; preview = nil
    }
    private func perform(_ name: String, params: [String: Any], startsRoom: Bool = false) async {
        guard !busy else { return }
        guard let rpc else { message = PartyFailure(code: "auth").localizedDescription; return }
        guard startsRoom || room != nil else { return }
        busy = true; message = nil
        let epoch = generation
        let sentAt = localClock()
        defer { if epoch == generation { busy = false } }
        do {
            if startsRoom {
                let enabled = try await rpc("watch_party_enabled", [:])
                guard epoch == generation else { return }
                guard try JSONDecoder().decode(Bool.self, from: enabled) else { throw PartyFailure(code: "unavailable") }
            }
            let data: Data
            do { data = try await rpc(name, params) }
            catch let failure as PartyFailure where startsRoom && name != "watch_party_link_profile" && failure.code == "PGRST202" && params["p_profile_index"] != nil {
                guard epoch == generation else { return }
                var legacy = params; legacy.removeValue(forKey: "p_profile_index")
                data = try await rpc(name, legacy)
            }
            guard epoch == generation, !Task.isCancelled else { return }
            let snapshot = try JSONDecoder().decode(PartySnapshot.self, from: data)
            if let error = snapshot.error { throw PartyFailure(code: error) }
            guard var next = snapshot.party, let ownID = snapshot.member_id ?? memberID,
                  let nextMembers = snapshot.members, nextMembers.contains(where: { $0.id == ownID }),
                  startsRoom || next.id == room?.id else { throw PartyFailure(code: "response") }
            if next.media.source?.info_hash == nil && next.media.source?.video_size == nil { next.media.source = nil }
            if let playback = next.playback {
                guard playback.isValid else { throw PartyFailure(code: "response") }
                if let key = playback.media_key, key != next.media.key { next.playback = nil }
                else if next.media.key == room?.media.key, !playback.isNewer(than: room?.playback) { next.playback = room?.playback }
            }
            if next.playback == nil, next.media.key == room?.media.key { next.playback = room?.playback }
            if let server = snapshot.server_time_ms {
                let received = localClock()
                let midpoint = sentAt / 2 + received / 2
                guard abs(Double(server) - Double(midpoint)) < 86_400_000 else { throw PartyFailure(code: "response") }
                clockOffset = server - midpoint
            }
            room = next; memberID = ownID; members = nextMembers; connected = true; preview = nil
            chat.attach(room: next.id, member: ownID, device: deviceID,
                        name: nextMembers.first(where: { $0.id == ownID })?.display_name ?? "", rpc: rpc) { [weak self] failure in
                self?.fail(failure)
            }
            if startsRoom { lastHeartbeat = localClock(); openRealtime() }
        } catch { if epoch == generation, !Task.isCancelled { fail(error) } }
    }
    private func fail(_ error: Error) {
        let failure = error as? PartyFailure ?? PartyFailure(code: "network")
        if failure.terminal { clearRoom() }
        connected = false
        stopRealtime()
        nextReconnect = localClock() + 10_000
        message = failure.code == "PGRST202" ? PartyFailure(code: "unavailable").localizedDescription : failure.localizedDescription
    }
}
