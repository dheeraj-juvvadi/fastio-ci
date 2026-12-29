import SwiftUI

enum DetailPalette {
    static var canvas: Color { Theme.isNuvio ? Theme.canvas : Color(hex: "0A0A0A") }
    static var raised: Color { Theme.isNuvio ? Theme.surface : Color(hex: "171717") }
    static var ink: Color { Theme.isNuvio ? Theme.ink : Color(hex: "EDEDED") }
    static var secondary: Color { Theme.isNuvio ? Theme.ink2 : Color(hex: "A1A1A1") }
    static var muted: Color { Theme.isNuvio ? Theme.ink3 : Color(hex: "8A8A8A") }
    static var line: Color { Theme.isNuvio ? Theme.line : Color.white.opacity(0.08) }
    static var progress: Color { Theme.isNuvio ? Theme.accent : Color(hex: "F04A2F") }
}

struct DetailSourceFacts: Sendable {
    let quality: String?
    let release: String?
    let range: String?
    let audio: String?
    let codec: String?
    let bytes: Int64?
    let filename: String?
    let shortFilename: String?
    let availability: StreamAvailability
    private let audioFormat: String?

    private static let channels = #/(?i)(?:true[ ._-]?hd|ddp|e[ ._-]?ac[ ._-]?3|dd\+|ac[ ._-]?3|aac|dts(?:[ ._-]?hd)?|atmos|ma)[ ._-]*([257][ .][01])/#
    private static let releasePrefix = #/(?i)(?:^|[ ._-])((?:(?:multi|hybrid|complete|uhd)[. _-]+)*(?:2160p|1440p|1080p|720p|480p|4k)(?:[. _-]|$))/#

    static func isRemux(_ tokens: Set<String>) -> Bool {
        !tokens.isDisjoint(with: ["remux", "bdremux", "uhdremux"])
    }

    private static let dolbyVision = #/(?:^|[^a-z0-9])dolby[ ._-]+vision(?:$|[^a-z0-9])/#

    static func isDolbyVision(_ tokens: Set<String>, in text: String) -> Bool {
        !tokens.isDisjoint(with: ["dv", "dovi", "dolbyvision"])
            || text.firstMatch(of: dolbyVision) != nil
    }

    init(_ stream: Stream) {
        let tokens = stream.hintTokens
        let hints = stream.hintText
        let lower = hints.lowercased()
        quality = stream.quality == "2160p" ? "4K" : stream.quality
        if Self.isRemux(tokens) { release = "Remux" }
        else if tokens.contains("webdl") || lower.contains("web-dl") || lower.contains("web.dl") { release = "WEB-DL" }
        else if tokens.contains("webrip") || lower.contains("web-rip") || lower.contains("web.rip") { release = "WEBRip" }
        else if tokens.contains("bluray") || tokens.contains("bdrip") || lower.contains("blu-ray") { release = "Blu-ray" }
        else if tokens.contains("hdtv") { release = "HDTV" }
        else { release = nil }

        let vision = Self.isDolbyVision(tokens, in: lower)
        let hdr = lower.contains("hdr10+") || tokens.contains("hdr10plus") ? "HDR10+" :
            tokens.contains("hdr10") ? "HDR10" : tokens.contains("hdr") ? "HDR" : tokens.contains("hlg") ? "HLG" : nil
        let rangeFacts = [vision ? "DV" : nil, hdr].compactMap { $0 }
        range = rangeFacts.isEmpty ? (tokens.contains("sdr") ? "SDR" : nil) : rangeFacts.joined(separator: " ")

        let atmos = tokens.contains("atmos")
        let audioBase: String?
        if tokens.contains("truehd") || lower.contains("true-hd") { audioBase = "TrueHD" }
        else if !tokens.isDisjoint(with: ["ddp", "ddp2", "ddp5", "ddp7", "eac3", "eac35", "eac37"]) || lower.contains("dd+") { audioBase = "DDP" }
        else if lower.contains("dts-hd") || lower.contains("dts.hd") || tokens.contains("dtshd") || tokens.contains("dtshdma") {
            audioBase = tokens.contains("ma") || tokens.contains("dtshdma") ? "DTS-HD MA" : "DTS-HD"
        } else if tokens.contains("dts") { audioBase = "DTS" }
        else if !tokens.isDisjoint(with: ["aac", "aac2", "aac5", "aac7"]) { audioBase = "AAC" }
        else if tokens.contains("ac3") || tokens.contains("dd5") { audioBase = "Dolby Digital" }
        else if tokens.contains("flac") { audioBase = "FLAC" }
        else { audioBase = nil }
        let audioParts = [audioBase, atmos ? "Atmos" : nil].compactMap { $0 }
        audioFormat = audioParts.isEmpty ? nil : audioParts.joined(separator: " ")
        let channelCount = hints.firstMatch(of: Self.channels).map { $0.1.replacingOccurrences(of: " ", with: ".") }
        let audioDetail = [audioFormat, channelCount].compactMap { $0 }
        audio = audioDetail.isEmpty ? nil : audioDetail.joined(separator: " ")

        if !tokens.isDisjoint(with: ["hevc", "h265", "x265"]) || lower.contains("h.265") { codec = "HEVC" }
        else if !tokens.isDisjoint(with: ["avc", "h264", "x264"]) || lower.contains("h.264") { codec = "AVC" }
        else if tokens.contains("av1") { codec = "AV1" }
        else { codec = nil }

        bytes = stream.sizeBytes.flatMap { $0 > 0 ? $0 : nil }
        availability = stream.availability
        let file = (stream.behaviorHints?.filename ?? stream.title ?? stream.name)?
            .split(whereSeparator: \.isNewline).first.map(String.init)
        filename = file
        shortFilename = file.map { name in
            guard let match = name.firstMatch(of: Self.releasePrefix) else { return name }
            return String(name[match.1.startIndex...])
        }
    }

    var title: String {
        let parts = [quality, release].compactMap { $0 }
        return parts.isEmpty ? "Source" : parts.joined(separator: " ")
    }

    var summary: String {
        [title, range?.hasPrefix("DV") == true ? "Dolby Vision" : range, codec].compactMap { $0 }.joined(separator: " · ")
    }

    var subtitle: String {
        [audioFormat, size(), availability == .cached ? "Instant" : nil].compactMap { $0 }.joined(separator: " · ")
    }

    func size(precision: Int = 1) -> String? {
        guard let bytes else { return nil }
        let divisor = bytes >= 1_000_000_000 ? 1_000_000_000.0 : 1_000_000.0
        return String(format: "%.*f %@", precision, Double(bytes) / divisor, divisor > 1_000_000 ? "GB" : "MB")
    }

    func averageBitrate(seconds: Double?) -> String? {
        guard let bytes, let seconds, seconds.isFinite, seconds > 0 else { return nil }
        return String(format: "%.1f Mb/s", Double(bytes) * 8 / seconds / 1_000_000)
    }
}
