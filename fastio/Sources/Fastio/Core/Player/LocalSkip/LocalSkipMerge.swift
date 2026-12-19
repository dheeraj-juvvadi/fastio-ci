import Foundation

extension SkipSegment {
    static let localProvider = "local"

    /// Segments from on-device detection. Credits run to the end of the file.
    static func local(intro: (start: Double, end: Double)?, creditsStart: Double?,
                      duration: Double) -> [SkipSegment] {
        var out: [SkipSegment] = []
        if let intro {
            out.append(SkipSegment(start: intro.start, end: intro.end, kind: "intro", provider: localProvider))
        }
        if let creditsStart, duration.isFinite, creditsStart < duration {
            out.append(SkipSegment(start: creditsStart, end: duration, kind: "outro", provider: localProvider))
        }
        return out.filter(\.isValid)
    }

    /// Online providers are authoritative per kind: a local result only fills a
    /// kind they did not supply, and never overlaps a segment already present.
    static func merging(online: [SkipSegment], local: [SkipSegment]) -> [SkipSegment] {
        let supplied = Set(online.map(\.kind))
        var out = online
        for segment in local where segment.isValid && !supplied.contains(segment.kind)
            && !out.contains(where: { $0.start < segment.end && segment.start < $0.end }) {
            out.append(segment)
        }
        return out.sorted { $0.start < $1.start }
    }
}
