import Foundation

enum StreamPicturePreference: String, Codable, CaseIterable {
    case balanced = "Balanced", fidelity = "Highest fidelity", compact = "Smaller releases"

    // Rows: 2160p / 1080p / 720p. Columns: remux, Blu-ray encode, WEB-DL, WEBRip.
    func points(quality: String?, release: Int) -> Int {
        let row: (Int, Int, Int, Int)
        switch (self, quality) {
        case (.balanced, "2160p"): row = (350, 900, 800, 700)
        case (.balanced, "1080p"): row = (775, 600, 500, 400)
        case (.balanced, "720p"):  row = (300, 200, 150, 100)
        case (.fidelity, "2160p"): row = (900, 800, 700, 600)
        case (.fidelity, "1080p"): row = (675, 500, 400, 300)
        case (.fidelity, "720p"):  row = (200, 150, 100, 50)
        case (.compact, "2160p"):  row = (0, 50, 100, 150)
        case (.compact, "1080p"):  row = (200, 700, 800, 900)
        case (.compact, "720p"):   row = (300, 600, 500, 400)
        default: return 0
        }
        switch release {
        case 0: return row.0
        case 1: return row.1
        case 2: return row.2
        case 3: return row.3
        default: preconditionFailure("Invalid release column")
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

    private static let camTokens: Set<String> = ["cam", "hdcam", "camrip", "hdts", "telesync", "telecine"]
    private static let hevcTokens: Set<String> = ["hevc", "h265", "x265"]
    private static let ddpTokens: Set<String> = ["eac3", "ddp", "ddp5", "ddp7"]

    static let tunableTraits = ["2160p", "1080p", "720p"].flatMap { resolution in
        ["Remux", "Blu-ray", "WEB-DL", "WEBRip"].map { resolution + " " + $0 }
    } + ["Camera / theatrical capture", "Dolby Vision", "HDR10+", "HDR", "SDR", "Atmos",
         "TrueHD", "DTS:X", "DTS-HD MA", "DTS", "Dolby Digital Plus", "HEVC", "Confirmed cached"]

    func weight(_ label: String, default defaultValue: Int) -> Int {
        min(10_000, max(-10_000, overrides?[label] ?? defaultValue))
    }

    // Stream.hintText joins an array and StreamHintCache builds a set on a cold lookup.
    // Keep only scoring facts, visiting the same fields and word boundaries in order.
    private struct Hints {
        var quality: String?
        var remux = false, bluRay = false, webDL = false, webRip = false
        var camera = false, vision = false, hdrPlus = false, hdr = false, sdr = false
        var atmos = false, trueHD = false, dtsX = false, dtsMA = false, dts = false
        var ddp = false, hevc = false

        private var previous = ""
        private var separator: Character = " "
        private var afterDTSHD = false

        init(_ stream: Stream) {
            read(stream.name)
            read(stream.title)
            read(stream.description)
            read(stream.behaviorHints?.filename)
        }

        private mutating func read(_ field: String?) {
            guard let field else { return }
            var start = field.startIndex
            for index in field.indices {
                let c = field[index]
                if c.isLetter || c.isNumber { continue }
                readWord(field[start..<index], followedBy: c)
                start = field.index(after: index)
            }
            // A single space separates each non-nil field, including empty fields.
            readWord(field[start...], followedBy: " ")
        }

        private mutating func prefer(_ candidate: String) {
            if StreamOrdering.qualityRank(candidate) > StreamOrdering.qualityRank(quality) { quality = candidate }
        }

        // ASCII tags fit in Swift's inline string storage. Only non-ASCII words
        // need Swift's Unicode case mapping (for example, the Kelvin sign in 4K).
        private static func folded(_ word: Substring) -> String {
            var result = ""
            for byte in word.utf8 {
                guard byte < 128 else { return word.lowercased() }
                let lowercase = (65...90).contains(byte) ? byte + 32 : byte
                result.unicodeScalars.append(Unicode.Scalar(lowercase))
            }
            return result
        }

        private mutating func readWord(_ word: Substring, followedBy next: Character) {
            guard !word.isEmpty else {
                previous = ""
                separator = next
                afterDTSHD = false
                return
            }
            // The longest exact token is "hdr10plus". Even a long filename can
            // contain a compound match such as "Movie.WEB-DL1080p" at a word edge.
            let short = word.utf8.count <= 9
            let token = short ? Self.folded(word) : ""
            let head = short ? token : Self.folded(word.prefix(6))
            let tail = short ? token : Self.folded(word.suffix(5))
            switch token {
            case "2160p", "4k", "uhd": prefer("2160p")
            case "1440p": prefer("1440p")
            case "1080p", "fhd": prefer("1080p")
            case "720p": prefer("720p")
            case "480p", "sd": prefer("480p")
            case "ts": prefer("CAM")
            case "remux": remux = true
            case "bluray", "bdrip": bluRay = true
            case "webdl": webDL = true
            case "webrip": webRip = true
            case "dv", "dovi": vision = true
            case "hdr10plus": hdrPlus = true
            case "hdr10", "hdr": hdr = true
            case "sdr": sdr = true
            case "atmos": atmos = true
            case "truehd": trueHD = true
            case "dts": dts = true
            case "": break
            default:
                if StreamScoreProfile.camTokens.contains(token) {
                    camera = true
                    if token == "cam" { prefer("CAM") }
                } else if StreamScoreProfile.hevcTokens.contains(token) { hevc = true }
                else if StreamScoreProfile.ddpTokens.contains(token) { ddp = true }
            }

            // These were substring matches, so only the adjacent suffix and prefix matter.
            if next == "+" {
                if tail.hasSuffix("hdr10") { hdrPlus = true }
                if tail.hasSuffix("dd") { ddp = true }
            }
            if separator == "-" {
                if previous.hasSuffix("blu") && head.hasPrefix("ray") { bluRay = true }
                if previous.hasSuffix("true") && head.hasPrefix("hd") { trueHD = true }
            }
            if separator == "-" || separator == "." || separator == " " {
                if previous.hasSuffix("web") {
                    if head.hasPrefix("dl") { webDL = true }
                    if separator != " " && head.hasPrefix("rip") { webRip = true }
                }
                if separator != "-" && previous.hasSuffix("dolby") && head.hasPrefix("vision") { vision = true }
            }
            if afterDTSHD && head.hasPrefix("ma") { dtsMA = true }
            afterDTSHD = false
            if previous.hasSuffix("dts") {
                if (separator == ":" || separator == "-" || separator == ".") && head.hasPrefix("x") { dtsX = true }
                afterDTSHD = token == "hd" && ((separator == "-" && (next == " " || next == "."))
                                               || (separator == "." && next == "."))
            }
            previous = tail
            separator = next
        }
    }

    func contributions(for stream: Stream) -> [StreamScoreContribution] {
        var parts: [StreamScoreContribution]? = []
        _ = score(stream, collecting: &parts)
        return parts ?? []
    }

    func total(for stream: Stream) -> Int {
        var parts: [StreamScoreContribution]?
        return score(stream, collecting: &parts)
    }

    private func score(_ stream: Stream, collecting parts: inout [StreamScoreContribution]?) -> Int {
        let hints = Hints(stream)
        var total = 0
        func record(_ name: String, _ points: Int) {
            guard points != 0 else { return }
            total += points
            parts?.append(.init(label: name, points: points))
        }
        func add(_ name: String, _ points: Int) {
            record(name, weight(name, default: points))
        }

        // A release contributes only one source/resolution combination.
        let kind: (column: Int, name: String)?
        if hints.remux { kind = (0, "Remux") }
        else if hints.bluRay { kind = (1, "Blu-ray") }
        else if hints.webDL { kind = (2, "WEB-DL") }
        else if hints.webRip { kind = (3, "WEBRip") }
        else { kind = nil }
        if let kind, let quality = hints.quality {
            let points = picture.points(quality: quality, release: kind.column)
            let label = parts != nil || overrides?.isEmpty == false ? "\(quality) \(kind.name)" : ""
            add(label, points)
        }
        if hints.camera { add("Camera / theatrical capture", -3000) }

        let hdrDefault = dynamicRange == .preferSDR ? 0 : (dynamicRange == .preferHDR ? 100 : 25)
        var bestFormat = ""
        var bestPoints = Int.min
        func consider(_ name: String) {
            let points = weight(name, default: hdrDefault)
            // Strict comparison preserves the previous stable sort's tie order.
            if points > bestPoints { bestFormat = name; bestPoints = points }
        }
        if hints.vision { consider("Dolby Vision") }
        if hints.hdrPlus { consider("HDR10+") }
        if hints.hdr { consider("HDR") }
        if !bestFormat.isEmpty { record(bestFormat, bestPoints) }
        else if hints.sdr { add("SDR", dynamicRange == .preferSDR ? 100 : 0) }

        if hints.atmos { add("Atmos", theaterAudio ? 40 : 12) }
        if hints.trueHD { add("TrueHD", theaterAudio ? 25 : 8) }
        if hints.dtsX { add("DTS:X", theaterAudio ? 30 : 10) }
        else if hints.dtsMA { add("DTS-HD MA", theaterAudio ? 20 : 6) }
        else if hints.dts { add("DTS", theaterAudio ? 5 : 2) }
        if hints.ddp { add("Dolby Digital Plus", theaterAudio ? 10 : 3) }
        if hints.hevc { add("HEVC", picture == .compact ? 30 : 10) }
        let cached = weight("Confirmed cached", default: cache.points)
        if cached != 0 && stream.isCached { record("Confirmed cached", cached) }
        return total
    }

    func ranked(_ rows: [ScoredStream]) -> [ScoredStream] {
        guard rows.count > 1 else { return rows }
        var keyed = rows.map { (row: $0, score: $0.canRankForPlayback ? total(for: $0.stream) : nil) }
        keyed.sort { lhs, rhs in
            switch (lhs.score, rhs.score) {
            case (.some(let a), .some(let b)) where a != b: return a > b
            case (.some, nil): return true
            case (nil, .some): return false
            default: return lhs.row.sourceOrder < rhs.row.sourceOrder
            }
        }
        return keyed.map(\.row)
    }
}

extension ScoredStream {
    /// External actions and provider notices stay visible for manual selection.
    var canRecommendForPlayback: Bool { canRankForPlayback && stream.availability.canStartAutomatically }

    var canRankForPlayback: Bool {
        if stream.siloSelection != nil { return true }
        if let hash = stream.infoHash, !hash.isEmpty { return true }
        // Reject unsupported schemes before asking Foundation to parse the entire link.
        guard let raw = stream.url, let colon = raw.utf8.prefix(7).firstIndex(of: UInt8(ascii: ":")) else { return false }
        switch raw[..<colon].lowercased() {
        case "http", "https", "file", "magnet": return URL(string: raw) != nil
        default: return false
        }
    }
}
