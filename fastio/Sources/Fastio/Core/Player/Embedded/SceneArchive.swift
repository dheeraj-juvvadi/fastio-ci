import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

/// Store only verified video intervals, grouped for lookup. A bucket is
/// never a match by itself. The current profile and file must match too.
struct SceneArchive: Sendable {
    struct Record: Codable {
        let lower: Double
        let upper: Double
        let jpeg: Data
    }

    private let scope: String
    private let duration: Double
    private let cache: ResponseCache

    init?(profile: UUID?, item: String, key: String?, size: Int64?, duration: Double,
          cache: ResponseCache = .shared) {
        guard let profile, !item.isEmpty, let key, let size, size > 0, duration.isFinite,
              duration > 1, duration <= 604800, key.hasSuffix("/\(size)"),
              let digest = key.split(separator: "/").first, digest.count >= 32,
              digest.allSatisfy(\.isHexDigit) else { return nil }
        let parts = [profile.uuidString, item, key, String(Int((duration * 1000).rounded()))]
        let hash = SHA256.hash(data: Data(parts.joined(separator: "\u{0}").utf8))
        scope = hash.map { String(format: "%02x", $0) }.joined()
        self.duration = duration
        self.cache = cache
    }

    // Signed paths and addon tokens may rotate between opens. Match a
    // complete cached file prefix and the actual range length instead.
    static let prefixSize = 64 * 1024

    static func fromPrefix(_ bytes: Data, contentRange: String, profile: UUID, item: String,
                           duration: Double, advertised: Int64?, cache: ResponseCache = .shared) -> SceneArchive? {
        let fields = contentRange.split(separator: "/")
        guard fields.count == 2, fields[0] == "bytes 0-65535", bytes.count == prefixSize,
              bytes.starts(with: [0x1a, 0x45, 0xdf, 0xa3]), let size = Int64(fields[1]), size >= prefixSize,
              advertised == nil || size == advertised else { return nil }
        let fingerprint = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return SceneArchive(profile: profile, item: item, key: "\(fingerprint)/prefix/\(size)",
                            size: size, duration: duration, cache: cache)
    }

    func lookupKey(_ time: Double) -> String {
        "scene-v1/\(scope)/\(Int(time / 4))"
    }

    // Several keyframes often occupy one four-second legacy bucket.
    // Store prepared images separately by exact interval so none can
    // displace a different frame during an all-movie preparation pass.
    private func plannedKey(_ cue: Range<Double>, small: Bool) -> String {
        "timeline-v1/\(scope)/\(small)/\(cue.lowerBound.bitPattern)-\(cue.upperBound.bitPattern)"
    }

    func read(at time: Double, planned: Range<Double>? = nil, small: Bool = false) async -> (CGImage, Range<Double>)? {
        guard !Task.isCancelled, time >= 0, time < duration,
              planned?.contains(time) != false else { return nil }
        let key = planned.map { plannedKey($0, small: small) } ?? lookupKey(time)
        guard let entry = await cache.lookup(key), !Task.isCancelled,
              entry.isFresh(ttl: 86_400), entry.data.count <= 128 * 1024,
              let record = try? PropertyListDecoder().decode(Record.self, from: entry.data),
              let span = SceneTimeline.interval(from: record.lower, to: record.upper, containing: time),
              planned.map({ $0 == span }) ?? true,
              let source = CGImageSourceCreateWithData(record.jpeg as CFData, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let w = info[kCGImagePropertyPixelWidth as String] as? Int, (1...320).contains(w),
              let h = info[kCGImagePropertyPixelHeight as String] as? Int, (1...180).contains(h),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil), !Task.isCancelled else { return nil }
        return (image, span)
    }

    @discardableResult
    func save(_ image: CGImage, at time: Double, cue: Range<Double>, planned: Bool = false, small: Bool = false) async -> Int {
        guard !Task.isCancelled, time < duration,
              SceneTimeline.interval(from: cue.lowerBound, to: cue.upperBound, containing: time) != nil else { return 0 }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return 0 }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
        guard CGImageDestinationFinalize(dest), data.length <= 96 * 1024,
              let record = try? PropertyListEncoder().encode(Record(lower: cue.lowerBound, upper: cue.upperBound,
                                                                 jpeg: data as Data)) else { return 0 }
        guard !Task.isCancelled else { return 0 }
        await cache.store(planned ? plannedKey(cue, small: small) : lookupKey(time), data: record)
        return Task.isCancelled ? 0 : record.count
    }
}
