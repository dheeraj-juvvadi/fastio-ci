import Foundation

// Wire names intentionally match pinned NuvioDesktop PartyModels.kt.
/// A release match contains only public torrent identity and byte counts. Raw
/// provider links, filenames, playlist URLs, request headers and tokens do not
/// enter this wire type.
struct PartyReleaseHint: Codable, Equatable, Sendable {
    let info_hash: String?
    let file_idx: Int?
    let video_size: Int64?

    init?(hash: String?, file: Int?, bytes: Int64?) {
        let clean = hash?.lowercased()
        info_hash = clean.flatMap { value in
            value.utf8.count == 40 && value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) ? value : nil
        }
        file_idx = info_hash == nil ? nil : file.flatMap { $0 >= 0 ? $0 : nil }
        video_size = bytes.flatMap { $0 > 0 ? $0 : nil }
        if info_hash == nil && video_size == nil { return nil }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let clean = Self(hash: try? c.decode(String.self, forKey: .info_hash),
                         file: try? c.decode(Int.self, forKey: .file_idx),
                         bytes: try? c.decode(Int64.self, forKey: .video_size))
        info_hash = clean?.info_hash; file_idx = clean?.file_idx; video_size = clean?.video_size
    }

    func match(in streams: [ScoredStream]) -> ScoredStream? {
        if let info_hash {
            return streams.first { row in
                row.stream.infoHash?.lowercased() == info_hash
                    && (file_idx == nil || row.stream.fileIdx == file_idx)
            }
        }
        guard let video_size, video_size > 0 else { return nil }
        let sameSize = streams.filter { $0.stream.exactSizeBytes == video_size }
        return sameSize.count == 1 ? sameSize.first : nil
    }
}

struct PartyMedia: Codable, Equatable {
    var type: String
    var meta_id: String
    var meta_type: String
    var video_id: String? = nil
    var season: Int? = nil
    var episode: Int? = nil
    var title: String = ""
    var source: PartyReleaseHint? = nil
    var key: String { [meta_type.lowercased(), meta_id, season.map(String.init) ?? "", episode.map(String.init) ?? ""].joined(separator: "|") }
}
struct PartyPlayback: Codable, Equatable {
    var seq: Int64
    var member_id: String?
    var paused: Bool
    var position_ms: Int64
    var rate: Double = 1
    var at: Int64
    var media_key: String?
    var waiting: Bool = false

    var isValid: Bool {
        seq >= 0 && seq < Int64.max && position_ms >= 0 && position_ms < Int64.max / 2 &&
        at >= 0 && at < Int64.max / 2 && rate.isFinite && rate >= 0.25 && rate <= 4
    }
    func position(at now: Int64) -> Int64 {
        let elapsed = paused ? 0 : max(0, Double(now) - Double(at)) * rate
        return Int64(min(Double(Int64.max / 2), max(0, Double(position_ms) + elapsed)))
    }
    func isNewer(than old: Self?) -> Bool {
        guard let old else { return true }
        return seq != old.seq ? seq > old.seq : (member_id ?? "") > (old.member_id ?? "")
    }
}
struct PartyMember: Codable, Identifiable, Equatable {
    var id: String
    var display_name: String
}
struct PartyRoom: Decodable, Equatable {
    var id: String
    var code: String
    var host_member_id: String?
    var host_only: Bool?
    var media: PartyMedia
    var playback: PartyPlayback?
    var max_members: Int?
}
struct PartySnapshot: Decodable {
    var party: PartyRoom?
    var members: [PartyMember]?
    var member_id: String?
    var server_time_ms: Int64?
    var error: String?
    var ok: Bool?
}
struct PartyPreview: Decodable {
    var media: PartyMedia?
    var host: PartyMember?
    var members: Int?
    var max_members: Int?
    var error: String?
}
struct PartyFailure: LocalizedError {
    let code: String
    var terminal: Bool { ["removed", "not_member", "party_ended", "party_not_found", "unavailable", "auth", "scope"].contains(code) }
    var errorDescription: String? {
        switch code {
        case "party_not_found": return "This room could not be found. Check the code."
        case "party_full": return "This room is full."
        case "removed", "not_member": return "You are no longer a member of this room."
        case "party_ended": return "This watch party has ended."
        case "rate_limited": return "Too many requests. Wait a moment before retrying."
        case "unavailable": return "Watch Party is not available on this server."
        case "auth": return "Sign in with a Nuvio account to use Watch Party."
        case "scope": return "Your profile, account or server changed. Join again to continue."
        case "code": return "Enter the six-character room code."
        case "forbidden": return "Only the host can change this setting."
        case "response": return "The server returned an incomplete room response. Try again."
        default: return "Could not reach the watch party. Check your connection and retry."
        }
    }
}
enum PartyCode {
    /// Accept the same links that desktop users share, without claiming the
    /// nuvio.tv universal-link domain. The pasted URL is never fetched.
    static func pastedInvitation(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil else { return nil }
        let path = parts.percentEncodedPath.split(separator: "/")
        let value: String
        if scheme == "https", parts.host?.lowercased() == "nuvio.tv",
           path.count == 2, path[0] == "party", parts.query == nil {
            value = String(path[1])
        } else if ["fastio", "nuvio"].contains(scheme), parts.host?.lowercased() == "party" {
            if path.count == 1 && parts.query == nil { value = String(path[0]) }
            else if path.isEmpty, let items = parts.queryItems, items.count == 1,
                    items[0].name == "code", let code = items[0].value { value = code }
            else { return nil }
        } else { return nil }
        return value.utf8.count == 6 && valid(value) ? normalize(value) : nil
    }

    static func normalize(_ value: String) -> String {
        value.uppercased().filter { "ABCDEFGHJKLMNPQRSTUVWXYZ23456789".contains($0) }
    }
    static func valid(_ value: String) -> Bool {
        let compact = value.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        return compact.count == 6 && normalize(value) == compact
    }
}
