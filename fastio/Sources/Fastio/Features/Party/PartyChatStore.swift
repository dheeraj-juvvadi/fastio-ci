import Foundation
import Combine

struct PartyChatPayload: Codable, Equatable {
    var id: Int64
    var member_id: String
    var name: String?
    var body: String
    var client_id: String?
    var sent_at: Int64?
    var mine: Bool?
}

struct PartyChatRow: Identifiable, Equatable {
    enum Delivery: Equatable { case sending, sent, failed }
    let id: String
    var serverID: Int64?
    var clientID: String?
    var memberID: String
    var name: String
    var body: String
    var timestamp: Int64
    var mine: Bool
    var delivery: Delivery
}

@MainActor final class PartyChatStore: ObservableObject {
    private struct Response: Decodable {
        var messages: [PartyChatPayload]?
        var message: PartyChatPayload?
        var error: String?
    }
    @Published private(set) var rows: [PartyChatRow] = []
    @Published private(set) var unread = 0
    @Published private(set) var open = false
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    @Published var draft = ""
    private var rpc: PartyStore.RPC?
    private var roomID = ""
    private var memberID = ""
    private var deviceID = ""
    private var name = ""
    private var epoch = 0
    private var liveHints = Set<Int64>()
    private var loaded = false
    private var syncAgain = false
    // Only history advances this cursor. A send response can arrive before the
    // previous member's message and must not skip it during reconnect.
    private var cursor: Int64?
    private var catchUp: Task<Void, Never>?
    private var roomEnded: ((PartyFailure) -> Void)?

    func attach(room: String, member: String, device: String, name: String, rpc: @escaping PartyStore.RPC,
                roomEnded: @escaping (PartyFailure) -> Void) {
        if roomID != room || memberID != member || deviceID != device { reset() }
        roomID = room; memberID = member; deviceID = device; self.name = name
        self.rpc = rpc; self.roomEnded = roomEnded
    }

    func reset() {
        epoch += 1
        catchUp?.cancel(); catchUp = nil
        roomID = ""; memberID = ""; deviceID = ""; rpc = nil; roomEnded = nil
        rows = []; unread = 0; open = false; draft = ""; error = nil
        cursor = nil; liveHints = []; loaded = false; loading = false; syncAgain = false
    }

    func setOpen(_ value: Bool) {
        open = value
        if value { unread = 0; requestHistory() }
    }

    func receiveHint(_ data: Data) {
        struct Hint: Decodable { let id: Int64 }
        if let hint = try? JSONDecoder().decode(Hint.self, from: data),
           hint.id > 0, liveHints.count < 200 { liveHints.insert(hint.id) }
        requestHistory()
    }

    func requestHistory() {
        guard rpc != nil else { return }
        if catchUp != nil { syncAgain = true; return }
        let generation = epoch
        catchUp = Task { [weak self] in
            guard let self, generation == epoch else { return }
            repeat {
                syncAgain = false
                await refresh()
            } while syncAgain && generation == epoch && !Task.isCancelled
            if generation == epoch { catchUp = nil }
        }
    }

    func refreshIfUsed() { if loaded || open { requestHistory() } }

    func refresh() async {
        guard let rpc, !loading else { return }
        let generation = epoch
        loading = true
        defer { if generation == epoch { loading = false } }
        var params = baseParams
        if let cursor { params["p_after"] = cursor }
        do {
            let data = try await rpc("watch_party_list_messages", params)
            guard generation == epoch, !Task.isCancelled else { return }
            let response = try JSONDecoder().decode(Response.self, from: data)
            if let code = response.error { throw PartyFailure(code: code) }
            guard let messages = response.messages else { throw PartyFailure(code: "response") }
            var updated = rows
            var newUnread = 0
            for message in messages.sorted(by: { $0.id < $1.id }) {
                let added = merge(message, into: &updated)
                let arrivedLive = liveHints.remove(message.id) != nil
                if (loaded || arrivedLive) && !open && added && message.member_id != memberID && message.mine != true {
                    newUnread += 1
                }
            }
            if updated != rows { rows = updated }
            if newUnread > 0 { unread += newUnread }
            if let latest = messages.map(\.id).max() { cursor = max(cursor ?? 0, latest) }
            loaded = true
            error = nil
        } catch {
            guard generation == epoch, !Task.isCancelled else { return }
            report(error)
        }
    }

    static func body(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.utf16.count > 500 ? nil : trimmed
    }

    func sendDraft() async {
        guard rpc != nil, let body = Self.body(draft) else { return }
        guard rows.filter({ $0.serverID == nil }).count < 50 else {
            error = "Retry or dismiss undelivered messages before sending more."
            return
        }
        let key = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20))
        draft = ""
        rows.append(PartyChatRow(id: key, clientID: key, memberID: memberID, name: name, body: body,
                                 timestamp: Int64(Date().timeIntervalSince1970 * 1_000), mine: true, delivery: .sending))
        await deliver(key, body: body)
    }

    func retry(_ key: String) async {
        guard let i = rows.firstIndex(where: { $0.id == key && $0.delivery == .failed }) else { return }
        rows[i].delivery = .sending
        await deliver(key, body: rows[i].body)
    }
    func discard(_ key: String) { rows.removeAll { $0.id == key && $0.delivery == .failed } }

    private func deliver(_ key: String, body: String) async {
        guard let rpc else { return }
        let generation = epoch
        var params = baseParams
        params["p_client_id"] = key; params["p_body"] = body
        do {
            let data = try await rpc("watch_party_send_message", params)
            guard generation == epoch else { return }
            let response = try JSONDecoder().decode(Response.self, from: data)
            if let code = response.error { throw PartyFailure(code: code) }
            guard var message = response.message, message.id > 0, message.member_id == memberID,
                  message.client_id == nil || message.client_id == key else { throw PartyFailure(code: "response") }
            message.client_id = key
            var updated = rows
            _ = merge(message, into: &updated)
            rows = updated
            error = nil
        } catch {
            guard generation == epoch,
                  let index = rows.firstIndex(where: { $0.id == key && $0.serverID == nil }) else { return }
            rows[index].delivery = .failed
            report(error)
        }
    }

    private var baseParams: [String: Any] { ["p_party_id": roomID, "p_device_id": deviceID] }
    private func report(_ failure: Error) {
        let code = (failure as? PartyFailure)?.code ?? "network"
        if ["removed", "not_member", "party_ended", "party_not_found", "scope", "auth"].contains(code) {
            roomEnded?(PartyFailure(code: code))
        } else if code == "PGRST202" || code == "unavailable" { error = "Room chat is unavailable on this server." }
        else { error = PartyFailure(code: code).localizedDescription }
    }

    @discardableResult private func merge(_ incoming: PartyChatPayload, into rows: inout [PartyChatRow]) -> Bool {
        guard incoming.id > 0, !incoming.member_id.isEmpty else { return false }
        let mine = incoming.member_id == memberID || incoming.mine == true
        let pending = mine ? rows.first(where: { $0.serverID == nil && $0.clientID != nil && $0.clientID == incoming.client_id }) : nil
        let confirmed = rows.first(where: { $0.serverID == incoming.id })
        let key = pending?.id ?? confirmed?.id ?? "message-\(incoming.id)"
        rows.removeAll { $0.serverID == incoming.id || $0.id == key }
        let row = PartyChatRow(id: key, serverID: incoming.id, clientID: incoming.client_id,
            memberID: incoming.member_id, name: incoming.name ?? "", body: incoming.body,
            timestamp: incoming.sent_at ?? 0, mine: mine, delivery: .sent)
        let insertion = rows.firstIndex { ($0.serverID ?? .max) > incoming.id } ?? rows.endIndex
        rows.insert(row, at: insertion)
        if rows.count > 200 { rows.removeFirst(rows.count - 200) }
        return confirmed == nil && pending == nil
    }
}
