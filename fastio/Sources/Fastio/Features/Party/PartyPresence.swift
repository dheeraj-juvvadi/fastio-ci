import Foundation
import Combine

enum PartyReadiness: String, Codable {
    case browsing, loading, buffering, ready, behind

    var label: String {
        switch self {
        case .browsing: "Browsing"
        case .loading: "Loading"
        case .buffering: "Buffering"
        case .ready: "Ready"
        case .behind: "Catching up"
        }
    }
}

struct PartyMemberPresence: Codable, Equatable {
    let member_id: String
    let status: PartyReadiness
    let media_key: String?
    let behind_ms: Int64?
}

@MainActor final class PartyPresenceBook: ObservableObject {
    @Published private(set) var entries: [String: PartyMemberPresence] = [:]
    private var refs: [String: Set<String>] = [:]
    private var updated: [String: Int64] = [:]
    private var departed = Set<String>()
    private(set) var hasSnapshot = false

    func reset() {
        entries = [:]; refs = [:]; updated = [:]; departed = []; hasSnapshot = false
    }

    func set(_ presence: PartyMemberPresence, now: Int64) {
        guard !departed.contains(presence.member_id) else { return }
        updated[presence.member_id] = now
        if entries[presence.member_id] != presence { entries[presence.member_id] = presence }
    }

    func prune(members: Set<String>, now: Int64) {
        for id in Array(entries.keys) where !members.contains(id)
            || (refs[id] == nil && now - (updated[id] ?? 0) > 30_000) {
            entries[id] = nil; refs[id] = nil; updated[id] = nil
        }
    }

    func receive(_ data: Data, snapshot: Bool, members: Set<String>, own: String, now: Int64) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if snapshot {
            hasSnapshot = true
            for id in Array(refs.keys) where id != own && object[id] == nil {
                departed.insert(id)
                refs[id] = nil; updated[id] = nil; entries[id] = nil
            }
            refs = [:]
        }
        let joined = snapshot ? object : object["joins"] as? [String: Any] ?? [:]
        for (id, value) in joined where id != own && members.contains(id) {
            guard let value = value as? [String: Any], let metas = value["metas"] as? [[String: Any]] else { continue }
            for meta in metas {
                guard let ref = meta["phx_ref"] as? String else { continue }
                departed.remove(id)
                refs[id, default: []].insert(ref)
                if let raw = try? JSONSerialization.data(withJSONObject: meta),
                   let status = try? JSONDecoder().decode(PartyMemberPresence.self, from: raw), status.member_id == id {
                    set(status, now: now)
                } else if entries[id] == nil {
                    set(.init(member_id: id, status: .browsing, media_key: nil, behind_ms: nil), now: now)
                }
            }
        }
        if !snapshot, let leaves = object["leaves"] as? [String: Any] {
            for (id, value) in leaves where id != own {
                guard let metas = (value as? [String: Any])?["metas"] as? [[String: Any]] else { continue }
                for ref in metas.compactMap({ $0["phx_ref"] as? String }) { refs[id]?.remove(ref) }
                if refs[id]?.isEmpty != false { departed.insert(id); refs[id] = nil; updated[id] = nil; entries[id] = nil }
            }
        }
    }

    func waiting(for media: String, excluding own: String) -> Set<String> {
        Set(entries.values.filter { $0.member_id != own && $0.media_key == media
            && ($0.status == .loading || $0.status == .buffering) }.map(\.member_id))
    }
}

struct PartyBufferWait {
    enum Action { case pause, resume }
    private var started: Int64?
    private var graceUntil: Int64 = 0
    private var ignored = Set<String>()

    mutating func resumed(now: Int64) { graceUntil = now + 3_000 }

    mutating func override(_ waiting: Set<String>, now: Int64) {
        started = nil; ignored.formUnion(waiting); graceUntil = now + 3_000
    }

    mutating func decide(paused: Bool, waitingState: Bool, waiters: Set<String>, now: Int64) -> Action? {
        ignored.formIntersection(waiters)
        let blocked = waiters.subtracting(ignored)
        if waitingState {
            let began = started ?? now
            started = began
            guard blocked.isEmpty || now - began >= 15_000 else { return nil }
            override(waiters, now: now)
            return .resume
        }
        started = nil
        guard !paused, now >= graceUntil, !blocked.isEmpty else { return nil }
        started = now
        return .pause
    }
}
