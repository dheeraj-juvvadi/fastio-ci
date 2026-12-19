import Foundation
import CryptoKit

struct IntroDBSubmission {
    enum Kind: String, CaseIterable, Codable { case intro, recap, outro }
    enum Failure: LocalizedError {
        case invalidEpisode, invalidTimes, noAccount, unauthorized, rejected, uncertain, limited
        var errorDescription: String? {
            switch self {
            case .invalidEpisode: "This episode needs an IMDb series ID, season and episode number."
            case .invalidTimes: "Choose a start before the end, within this episode’s runtime."
            case .noAccount: "Enable submissions and save an API key for this server in Playback settings."
            case .unauthorized: "The server didn’t accept this API key."
            case .rejected: "The server didn’t accept this submission."
            case .limited: "The server is limiting requests. Wait before trying again."
            case .uncertain: "Delivery could not be confirmed. Check the server before submitting again."
            }
        }
    }

    struct Episode: Equatable, Sendable {
        let imdb: String, season: Int, episode: Int
        init?(identity: PlaybackIdentity) {
            guard identity.mediaType == .series || identity.mediaType == .tv,
                  let s = identity.season, let e = identity.episode, s >= 0, e > 0 else { return nil }
            func valid(_ raw: String?) -> String? {
                guard let raw, raw.hasPrefix("tt") else { return nil }
                let digits = raw.dropFirst(2).utf8
                return (1...15).contains(digits.count) && digits.allSatisfy { (48...57).contains($0) } ? raw : nil
            }
            let titleID = valid(IDParser.imdb(from: identity.itemID))
            var videoID: String?
            if let original = identity.addonEventID ?? identity.captionRequest?.videoID {
                let parts = original.split(separator: ":", omittingEmptySubsequences: false)
                if parts.count == 3, let imdb = valid(String(parts[0])) {
                    guard Int(parts[1]) == s, Int(parts[2]) == e else { return nil }
                    videoID = imdb
                }
            }
            if let titleID, let videoID, titleID != videoID { return nil }
            guard let raw = videoID ?? titleID else { return nil }
            imdb = raw; season = s; episode = e
        }
    }

    struct Destination: Equatable, Sendable {
        let profile: UUID, account: String?, base: URL
        var credentialID: String {
            let input = profile.uuidString + "|" + (account ?? "") + "|" + base.absoluteString
            return "introdb." + SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        @MainActor static var current: Destination? {
            guard let profile = Settings.shared.activeProfileID, SkipSourceStore.shared.profileID == profile, let base = PrivateWriteRequest.base(SkipSourceStore.shared.settings.introDBAddress) else { return nil }
            return .init(profile: profile, account: AuthStore.shared.state.userId, base: base)
        }
    }

    private struct Payload: Encodable {
        let imdb_id: String, season: Int, episode: Int
        let start_sec: Double, end_sec: Double
        let start_ms: Int64, end_ms: Int64
        let segment_type: Kind
    }

    var send: PrivateWriteRequest.Send = PrivateWriteRequest.send

    private func post(base: URL, key: String, data: Data) async throws -> Int {
        guard let address = PrivateWriteRequest.base(base.absoluteString),
              !key.isEmpty, !key.contains("\r"), !key.contains("\n") else { throw Failure.noAccount }
        var request = URLRequest(url: address.appendingPathComponent("submit"))
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        do {
            let (_, status) = try await send(request)
            if status == 401 || status == 403 { throw Failure.unauthorized }
            if status == 429 { throw Failure.limited }
            if status >= 500 { throw Failure.uncertain }
            return status
        } catch let error as Failure { throw error }
        catch { throw Failure.uncertain }
    }

    func verify(base: URL, key: String) async throws {
        let status = try await post(base: base, key: key, data: Data("{}".utf8))
        guard [200, 201, 400].contains(status) else { throw Failure.rejected }
    }

    func submit(_ episode: Episode, kind: Kind, start: Double, end: Double, duration: Double, base: URL, key: String) async throws {
        guard duration.isFinite, start.isFinite, end.isFinite, duration > 0, start >= 0,
              end <= duration, end > start, end < 86400 else { throw Failure.invalidTimes }
        let startMS = Int64(start * 1000), endMS = Int64(end * 1000)
        guard endMS > startMS else { throw Failure.invalidTimes }
        let payload = Payload(imdb_id: episode.imdb, season: episode.season, episode: episode.episode,
                              start_sec: start, end_sec: end, start_ms: startMS, end_ms: endMS, segment_type: kind)
        let status = try await post(base: base, key: key, data: JSONEncoder().encode(payload))
        guard status == 200 || status == 201 else { throw Failure.rejected }
    }

    static func time(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var result = 0.0
        for (index, part) in parts.enumerated() {
            let pattern = index == parts.count - 1 ? #"^[0-9]+(?:\.[0-9]{1,3})?$"# : #"^[0-9]+$"#
            guard part.range(of: pattern, options: .regularExpression) != nil,
                  let n = Double(part), n.isFinite, index == 0 || n < 60 else { return nil }
            result = result * 60 + n
        }
        return result.isFinite && result < 86400 ? result : nil
    }
}
