import Foundation

enum StreamPicturePreference: String, Codable, CaseIterable {
    case balanced = "Balanced", fidelity = "Highest fidelity", compact = "Smaller releases"

    // Rows: 2160p / 1080p / 720p. Columns: remux, Blu-ray encode, WEB-DL, WEBRip.
    private var matrix: [[Int]] {
        switch self {
        case .balanced: [[350, 900, 800, 700], [775, 600, 500, 400], [300, 200, 150, 100]]
        case .fidelity: [[900, 800, 700, 600], [675, 500, 400, 300], [200, 150, 100, 50]]
        case .compact: [[0, 50, 100, 150], [200, 700, 800, 900], [300, 600, 500, 400]]
        }
    }

    func points(quality: String?, release: Int) -> Int {
        switch quality {
        case "2160p": matrix[0][release]
        case "1080p": matrix[1][release]
        case "720p": matrix[2][release]
        default: 0
        }
    }
}

enum StreamRangePreference: String, Codable, CaseIterable {
    case balanced = "Balanced HDR", preferHDR = "Prefer HDR", preferSDR = "Prefer SDR"
}

enum StreamCachePreference: String, Codable, CaseIterable {
    case none = "No preference", normal = "Prefer cached", strong = "Strongly prefer cached"
    var points: Int { switch self { case .none: 0; case .normal: 50; case .strong: 100 } }
}

struct StreamScoreContribution: Equatable {
    let label: String
    let points: Int
}

struct StreamScoreProfile: Codable, Hashable, Sendable {
    var picture = StreamPicturePreference.balanced
    var dynamicRange = StreamRangePreference.balanced
    var theaterAudio = false
    var cache = StreamCachePreference.normal
    var minimum: Int?
    var overrides: [String: Int]?

    static let tunableTraits = ["2160p", "1080p", "720p"].flatMap { resolution in
        ["Remux", "Blu-ray", "WEB-DL", "WEBRip"].map { resolution + " " + $0 }
    } + ["Camera / theatrical capture", "Dolby Vision", "HDR10+", "HDR", "SDR", "Atmos",
         "TrueHD", "DTS:X", "DTS-HD MA", "DTS", "Dolby Digital Plus", "HEVC", "Confirmed cached"]

    func weight(_ label: String, default defaultValue: Int) -> Int {
        min(10_000, max(-10_000, overrides?[label] ?? defaultValue))
    }

    func contributions(for stream: Stream) -> [StreamScoreContribution] {
        let tokens = stream.hintTokens
        let lower = stream.hintText.lowercased()
        var parts: [StreamScoreContribution] = []
        func add(_ name: String, _ points: Int) {
            let effective = weight(name, default: points)
            if effective != 0 { parts.append(.init(label: name, points: effective)) }
        }
        // A release contributes only one source/resolution combination.
        let kind: (column: Int, name: String)?
        if tokens.contains("remux") { kind = (0, "Remux") }
        else if tokens.contains("bluray") || tokens.contains("bdrip") || lower.contains("blu-ray") { kind = (1, "Blu-ray") }
        else if tokens.contains("webdl") || lower.contains("web-dl") || lower.contains("web.dl") || lower.contains("web dl") { kind = (2, "WEB-DL") }
        else if tokens.contains("webrip") || lower.contains("web-rip") || lower.contains("web.rip") { kind = (3, "WEBRip") }
        else { kind = nil }
        if let kind, let quality = stream.quality {
            add("\(quality) \(kind.name)", picture.points(quality: quality, release: kind.column))
        }
        if !tokens.isDisjoint(with: ["cam", "hdcam", "camrip", "hdts", "telesync", "telecine"]) {
            add("Camera / theatrical capture", -3000)
        }
        let hdrDefault = dynamicRange == .preferSDR ? 0 : (dynamicRange == .preferHDR ? 100 : 25)
        var formats: [String] = []
        if tokens.contains("dv") || tokens.contains("dovi") || lower.contains("dolby vision") || lower.contains("dolby.vision") {
            formats.append("Dolby Vision")
        }
        if lower.contains("hdr10+") || tokens.contains("hdr10plus") { formats.append("HDR10+") }
        if tokens.contains("hdr10") || tokens.contains("hdr") { formats.append("HDR") }
        if let format = formats.sorted(by: { weight($0, default: hdrDefault) > weight($1, default: hdrDefault) }).first {
            add(format, hdrDefault)
        } else if tokens.contains("sdr") { add("SDR", dynamicRange == .preferSDR ? 100 : 0) }

        if tokens.contains("atmos") { add("Atmos", theaterAudio ? 40 : 12) }
        if tokens.contains("truehd") || lower.contains("true-hd") { add("TrueHD", theaterAudio ? 25 : 8) }
        if lower.contains("dts:x") || lower.contains("dts-x") || lower.contains("dts.x") { add("DTS:X", theaterAudio ? 30 : 10) }
        else if lower.contains("dts-hd ma") || lower.contains("dts.hd.ma") || lower.contains("dts-hd.ma") { add("DTS-HD MA", theaterAudio ? 20 : 6) }
        else if tokens.contains("dts") { add("DTS", theaterAudio ? 5 : 2) }
        if tokens.contains("eac3") || lower.contains("dd+") || tokens.contains(where: { $0 == "ddp" || $0 == "ddp5" || $0 == "ddp7" }) { add("Dolby Digital Plus", theaterAudio ? 10 : 3) }
        if !tokens.isDisjoint(with: ["hevc", "h265", "x265"]) { add("HEVC", picture == .compact ? 30 : 10) }
        if stream.isCached { add("Confirmed cached", cache.points) }
        return parts
    }

    func total(for stream: Stream) -> Int {
        contributions(for: stream).reduce(0) { $0 + $1.points }
    }

    func ranked(_ rows: [ScoredStream]) -> [ScoredStream] {
        rows.map { (row: $0, score: $0.canRankForPlayback ? total(for: $0.stream) : nil) }
            .sorted { lhs, rhs in
                switch (lhs.score, rhs.score) {
                case (.some(let a), .some(let b)) where a != b: return a > b
                case (.some, nil): return true
                case (nil, .some): return false
                default: return lhs.row.sourceOrder < rhs.row.sourceOrder
                }
            }.map(\.row)
    }
}

extension ScoredStream {
    /// External actions and provider notices stay visible for manual selection.
    var canRecommendForPlayback: Bool { canRankForPlayback && stream.availability.canStartAutomatically }

    var canRankForPlayback: Bool {
        if stream.siloSelection != nil { return true }
        if let hash = stream.infoHash, !hash.isEmpty { return true }
        guard let raw = stream.url, let url = URL(string: raw) else { return false }
        return ["http", "https", "file", "magnet"].contains(url.scheme?.lowercased() ?? "")
    }
}
