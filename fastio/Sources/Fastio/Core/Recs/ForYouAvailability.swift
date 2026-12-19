import FastioRecsBridge
import Foundation

/// Lives on the journal queue. Only the title-level verdict survives a batch.
struct ForYouAvailability {
    private struct Observation {
        let cached: Bool
        let premium: Bool
        let date: Date
    }

    private var recent: [String: Observation] = [:]
    static let streamLimit = 256

    /// Use the provider's checkCached response directly. The presentation
    /// model also carries addon guesses for hashes the provider never checked.
    mutating func observe(for target: DetailSourceTarget, streams: [ScoredStream],
                          verified: [String: Bool], complete: Bool, at date: Date) -> RecsRecord? {
        guard let profile = target.profile?.uuidString.lowercased(), target.type == .movie,
              target.videoID == nil, target.title.utf8.count <= 64,
              let media = RecsMedia(id: target.title, type: .movie),
              !verified.isEmpty, verified.count <= 100, date.timeIntervalSince1970.isFinite else { return nil }

        var covered = complete && streams.count <= Self.streamLimit
        var checked = false
        var cached = false
        var premium = false
        for row in streams.prefix(Self.streamLimit) {
            let stream = row.stream
            guard let hash = stream.infoHash, Self.validHash(hash) else { continue }
            guard let present = verified[hash.lowercased()] else {
                covered = false
                continue
            }
            // A URL or native selection takes another playback route. Its
            // contents cannot be inferred from a torrent hash alongside it.
            guard stream.url?.isEmpty != false, stream.externalUrl == nil, stream.ytId == nil,
                  stream.siloSelection == nil, (stream.name?.utf8.count ?? 0) <= 512,
                  row.canRecommendForPlayback, (stream.behaviorHints?.videoSize ?? 1) > 0 else { continue }
            checked = true
            guard present else { continue }
            cached = true
            if Self.isPremiumCopy(stream) {
                premium = true
                break
            }
        }
        // Partial provider coverage can prove presence, never a disappearance.
        guard checked, premium || covered else { return nil }
        let key = profile + ":" + media.key
        if let last = recent[key] {
            guard date >= last.date else { return nil }
            if last.cached == cached, last.premium == premium,
               date.timeIntervalSince(last.date) < CacheKind.checkCached.ttl { return nil }
        }
        if recent.count >= 128, recent[key] == nil,
           let oldest = recent.min(by: { $0.value.date < $1.value.date })?.key {
            recent.removeValue(forKey: oldest)
        }
        recent[key] = Observation(cached: cached, premium: premium, date: date)
        return .availability(media: media, profile: profile, cached: cached, premium: premium, at: date)
    }

    private static func validHash(_ value: String) -> Bool {
        guard value.utf8.count == 40 || value.utf8.count == 32 else { return false }
        let bytes = value.lowercased().utf8
        if bytes.count == 40 { return bytes.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
        return bytes.allSatisfy { (97...122).contains($0) || (50...55).contains($0) }
    }

    private static func isPremiumCopy(_ stream: Stream) -> Bool {
        // Scope release marks to the actual file. A parent folder, provider
        // label, description or another file's format is never evidence.
        guard let raw = stream.behaviorHints?.filename ?? stream.title, raw.utf8.count <= 1_024,
              let first = raw.split(whereSeparator: \.isNewline).first else { return false }
        let path = first.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        guard let leaf = path.split(separator: "/").last, DebridFilePicker.isVideo(path),
              !DebridFilePicker.isSample(path, size: nil, largest: 0),
              DebridFilePicker.episodeTag(in: path) == nil else { return false }
        let name = String(leaf)
        let marks = DetailFormatMark.marks(for: Stream(title: name))
        if marks.contains(.imax) || marks.contains(.imaxEnhanced) { return true }
        guard marks.contains(.remux) else { return false }
        let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }
        return words.indices.dropFirst().contains { index in
            ["remux", "bdremux", "uhdremux"].contains(words[index]) &&
                !["no", "not", "non"].contains(words[index - 1])
        }
    }
}
