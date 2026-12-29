// Status wire values and order match LibraryStatusTabs.kt and TrackingWrites.kt.
// The native library also recognises existing playback records for unsorted saves.
import Foundation

enum LibraryWatchStatus: String, CaseIterable, Codable, Sendable, Identifiable {
    case watching, planToWatch = "plantowatch", onHold = "hold", completed, dropped

    var id: String { "local:status:" + rawValue }
    var title: String {
        switch self {
        case .watching: "Watching"
        case .planToWatch: "Plan to Watch"
        case .onHold: "On Hold"
        case .completed: "Completed"
        case .dropped: "Dropped"
        }
    }

    func supports(_ type: String) -> Bool {
        switch self {
        case .watching, .onHold: ["series", "tv", "tvshow", "show", "anime"].contains(type.lowercased())
        default: true
        }
    }

    static func resolved(_ item: LibraryItem, playback: LibraryPlaybackIndex) -> Self {
        if let status = item.status, status.supports(item.type) { return status }
        if playback.isWatched(item) { return .completed }
        let key = LibraryPlaybackIndex.key(item.id, item.type)
        if watching.supports(item.type), playback.resumable[key] != nil { return .watching }
        return .planToWatch
    }

    static func sections(_ items: [LibraryItem], playback: LibraryPlaybackIndex) -> [LibrarySection] {
        let groups = Dictionary(grouping: items) { resolved($0, playback: playback) }
        return allCases.compactMap { state in
            guard let members = groups[state], !members.isEmpty else { return nil }
            return LibrarySection(type: state.id, displayTitle: state.title, items: members)
        }
    }
}
