import Foundation

struct StreamProviderGroup: Identifiable, Sendable {
    let id: String
    let name: String
    let streams: [ScoredStream]
}

enum StreamSelectionProjection {
    static func groups(_ streams: [ScoredStream], selection: StreamSelectionSettings,
                       selectedProviderID: String? = nil, showAll: Bool = false) -> [StreamProviderGroup] {
        var providerIDs: [String] = []
        var grouped: [String: [ScoredStream]] = [:]
        for stream in streams.sorted(by: { $0.sourceOrder < $1.sourceOrder }) {
            if grouped[stream.providerID] == nil { providerIDs.append(stream.providerID) }
            grouped[stream.providerID, default: []].append(stream)
        }
        return providerIDs.compactMap { providerID in
            if !showAll, let selectedProviderID, selectedProviderID != providerID { return nil }
            let eligible = (grouped[providerID] ?? []).filter { showAll || selection.includes($0) }
            let sorted = showAll ? selection.sorted(eligible)
                : Array(selection.sorted(eligible).prefix(max(1, min(selection.resultLimit, 500))))
            guard let first = sorted.first else { return nil }
            return StreamProviderGroup(id: providerID, name: first.addonName, streams: sorted)
        }
    }

    static func autoplayCandidate(_ streams: [ScoredStream], selection: StreamSelectionSettings) -> ScoredStream? {
        autoplayCandidates(streams, selection: selection).first
    }

    static func autoplayCandidates(_ rows: [ScoredStream], selection: StreamSelectionSettings) -> [ScoredStream] {
        guard selection.autoplayMode != .manual else { return [] }
        var streams = rows.filter { $0.canRecommendForPlayback && selection.includesForAutoplay($0) }
        if selection.autoplayMode == .bestScore {
            streams = selection.scoreProfile.ranked(streams)
        } else if selection.autoplayMode == .regexMatch {
            guard selection.regexIsValid, let regex = try? NSRegularExpression(pattern: selection.autoplayRegex, options: .caseInsensitive) else { return [] }
            streams = streams.filter {
                let label = "\($0.addonName) \($0.stream.name ?? "") \($0.stream.title ?? "")"
                return regex.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)) != nil
            }
        }
        var seen = Set<String>()
        return streams.filter { seen.insert($0.stream.id).inserted }
    }
}
