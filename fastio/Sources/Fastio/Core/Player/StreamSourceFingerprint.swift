import Foundation
import CryptoKit

/// Release identity deliberately excludes the playable link, which can expire.
struct StreamSourceFingerprint: Codable, Equatable, Sendable {
    let resolution: String?
    let sizeBytes: Int64?
    let nameHash: String?
    let audioSignature: String

    init(stream: Stream) {
        resolution = stream.quality
        sizeBytes = stream.sizeBytes
        let name = [stream.behaviorHints?.filename, stream.title, stream.description, stream.name]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        nameHash = name.map {
            let normalized = $0.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let hints = stream.hintText.lowercased()
        let tags = ["atmos", "truehd", "dts-hd", "dts", "eac3", "ddp", "ac3", "aac", "flac", "opus", "7.1", "5.1", "2.0"]
        audioSignature = tags.filter { hints.contains($0) }.joined(separator: "/")
    }

    func matches(_ other: Self) -> Bool {
        nameHash != nil && nameHash == other.nameHash && resolution == other.resolution
            && sizeBytes == other.sizeBytes
    }
}

extension RememberedStreamSource {
    var releaseFingerprint: StreamSourceFingerprint { fingerprint ?? StreamSourceFingerprint(stream: stream) }

    func preferenceScore(_ candidate: Stream, sameEpisode: Bool) -> Int? {
        if sameEpisode { return matches(candidate) ? 3 : nil }
        if let group = stream.behaviorHints?.bingeGroup, !group.isEmpty {
            return candidate.behaviorHints?.bingeGroup == group ? 2 : nil
        }
        let other = StreamSourceFingerprint(stream: candidate)
        let saved = releaseFingerprint
        guard saved.resolution != nil, saved.resolution == other.resolution,
              !saved.audioSignature.isEmpty, saved.audioSignature == other.audioSignature else { return nil }
        return 1
    }

    func preferred(in candidates: [ScoredStream], season: Int?, episode: Int?) -> ScoredStream? {
        let sameEpisode = self.season == season && self.episode == episode
        var best: ScoredStream?
        var bestScore = 0
        for candidate in candidates {
            let sameProvider: Bool
            if let addonID, let otherID = candidate.addonID { sameProvider = addonID == otherID }
            else { sameProvider = candidate.addonBase.map { Self.providerBase($0) == Self.providerBase(addonManifest) } ?? false }
            guard sameProvider, let score = preferenceScore(candidate.stream, sameEpisode: sameEpisode),
                  score > bestScore else { continue }
            best = candidate
            bestScore = score
        }
        return best
    }

    private static func providerBase(_ value: String) -> String {
        var base = value.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if base.hasSuffix("/manifest.json") { base.removeLast("/manifest.json".count) }
        return base
    }
}
