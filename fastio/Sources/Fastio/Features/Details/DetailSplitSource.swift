import Foundation

enum DetailFormatMark: Hashable, Sendable {
    case resolution(String)
    case remux
    case dolbyVision
    case imax
    case imaxEnhanced

    var label: String {
        switch self {
        case .resolution(let value): value
        case .remux: "REMUX"
        case .dolbyVision: "Dolby Vision"
        case .imax: "IMAX"
        case .imaxEnhanced: "IMAX Enhanced"
        }
    }

    static func marks(for stream: Stream) -> [Self] {
        // Only the filename or the release title identifies the selected file.
        let file = stream.behaviorHints?.filename?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = stream.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isNewline).first.map(String.init)
        guard let release = file.flatMap({ $0.isEmpty ? nil : $0 }) ?? title else { return [] }
        let text = release.lowercased()
        let tokens = StreamTitleParser.tokens(in: text)

        var marks: [Self] = []
        if let quality = StreamTitleParser.quality(tokens: tokens), quality != "CAM" {
            marks.append(.resolution(quality == "2160p" ? "4K" : quality))
        }
        if DetailSourceFacts.isRemux(tokens) { marks.append(.remux) }
        if DetailSourceFacts.isDolbyVision(tokens, in: text) { marks.append(.dolbyVision) }
        if let imax = imaxMark(in: text) { marks.append(imax) }
        return marks
    }

    private static func imaxMark(in release: String) -> Self? {
        let words = release.split { !$0.isLetter && !$0.isNumber }
        // Release tags follow the year or the first technical tag. IMAX can
        // also occur in the title itself, as in IMAX Space Station.
        let boundary = words.firstIndex { word in
            if ["2160p", "1080p", "1440p", "720p", "480p", "4k", "uhd", "remux", "bluray", "webdl"].contains(word) {
                return true
            }
            if word.wholeMatch(of: #/s[0-9]+e[0-9]+/#) != nil { return true }
            guard word.count == 4, let value = Int(word) else { return false }
            return (1900...2099).contains(value)
        }
        guard let boundary else { return nil }
        for index in words.indices.dropFirst(boundary + 1) {
            let word = words[index]
            guard word == "imax" || word == "imaxenhanced" else { continue }
            let previous = words[index - 1]
            guard previous != "non", previous != "not", previous != "no", previous != "in" else { continue }
            if word == "imaxenhanced" || words.dropFirst(index + 1).first == "enhanced" {
                return .imaxEnhanced
            }
            return .imax
        }
        return nil
    }
}

struct DetailSplitSource: Equatable, Sendable {
    let hasPlayableSource: Bool
    let isChecking: Bool
    let marks: [DetailFormatMark]

    func canPlay(hasTarget: Bool, isStarting: Bool) -> Bool {
        hasTarget && hasPlayableSource && !isStarting
    }
}
