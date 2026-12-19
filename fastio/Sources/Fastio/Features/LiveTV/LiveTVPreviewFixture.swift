import Foundation
import SwiftUI

/// Deterministic Live TV data for SnapshotHarness routes and tests. No
/// network, credentials, Keychain, profile files or playback are touched:
/// the store gets an in-memory lineup and the player an empty `AVPlayer`.
///
/// Times are anchored to 21:12 local time on 11 December 2026 (the approved
/// Guide A mockup), so the ruler reads 20:30–23:30 on any machine.
@MainActor enum LiveTVPreviewFixture {
    enum State: String, CaseIterable {
        /// Star Movies playing, All selected, full guide.
        case guide = "live-tv"
        /// Same data; the harness captures it in a narrow window.
        case narrow = "live-tv-narrow"
        /// Group filter applied ("Telugu").
        case group = "live-tv-telugu"
        /// Lineup without any XMLTV guide.
        case noGuide = "live-tv-no-guide"
        /// Source selected, channels still loading.
        case loading = "live-tv-loading"
        /// No source added yet.
        case empty = "live-tv-empty"

        init?(route: String) { self.init(rawValue: route) }
    }

    static let profile = UUID(uuidString: "6A1F0C3E-7D52-4E2B-9C11-0B5D2E7A4C21")!
    static let source = IPTVSource(id: UUID(uuidString: "C0FFEE00-1D2B-4C3D-8E4F-5A6B7C8D9E01")!,
                                   name: "Home lineup", kind: .xtream)

    static var now: Date {
        DateComponents(calendar: .current, timeZone: .current, year: 2026, month: 12, day: 11, hour: 21, minute: 12).date!
    }

    private struct Entry {
        let name: String
        let group: String
        let favorite: Bool
        /// (title, local start "HH:mm" on the anchor evening, minutes)
        let shows: [(String, String, Int)]
    }

    private static let entries: [Entry] = [
        Entry(name: "Star Maa", group: "Telugu", favorite: true, shows: [
            ("Guppedantha Manasu", "20:00", 30), ("Karthika Deepam", "20:30", 60),
            ("Brahmamudi", "21:30", 60), ("Intinti Gruhalakshmi", "22:30", 60)]),
        Entry(name: "ETV Telugu", group: "Telugu", favorite: true, shows: [
            ("Jabardasth", "20:00", 60), ("Sridevi Drama Company", "21:00", 60), ("Pelli Choopulu", "22:00", 90)]),
        Entry(name: "Gemini Movies", group: "Telugu", favorite: true, shows: [
            ("Hi Nanna", "20:00", 150), ("Ala Vaikunthapurramuloo", "22:30", 165)]),
        Entry(name: "Zee Cinemalu", group: "Telugu", favorite: false, shows: [
            ("Lucky Baskhar", "19:30", 150), ("Sita Ramam", "22:00", 165)]),
        Entry(name: "Star Movies", group: "Movies", favorite: true, shows: [
            ("Dune", "20:00", 160), ("Spider-Man: Across the Spider-Verse", "22:40", 140)]),
        Entry(name: "Sony Max", group: "Hindi", favorite: false, shows: [
            ("Sooryavanshi", "19:00", 150), ("3 Idiots", "21:30", 180)]),
        Entry(name: "Sony SAB", group: "Hindi", favorite: false, shows: [
            ("Taarak Mehta Ka Ooltah Chashmah", "20:30", 30), ("Wagle Ki Duniya", "21:00", 30),
            ("Pushpa Impossible", "21:30", 60), ("Maddam Sir", "22:30", 60)]),
        Entry(name: "Colors", group: "Hindi", favorite: false, shows: [
            ("Laughter Chefs", "20:30", 60), ("Bigg Boss", "21:30", 60), ("Naagin", "22:30", 60)]),
        Entry(name: "Star Sports 1", group: "Sports", favorite: true, shows: [
            ("India v Australia · 3rd ODI", "13:30", 555), ("Cricket Live", "22:45", 45)]),
        Entry(name: "NDTV 24x7", group: "News", favorite: false, shows: [
            ("Prime Time", "20:00", 60), ("Left, Right & Centre", "21:00", 60),
            ("The Big Fight", "22:00", 60), ("24 Hours", "23:00", 60)]),
        Entry(name: "Discovery", group: "English", favorite: false, shows: []),
    ]

    static var channels: [IPTVChannel] {
        entries.enumerated().map { offset, entry in
            IPTVChannel(id: "preview-\(offset + 1)", name: entry.name, group: entry.group,
                        guideID: entry.shows.isEmpty ? "" : "preview.\(offset + 1)",
                        url: URL(string: "https://livetv.preview.invalid/stream/\(offset + 1).m3u8")!)
        }
    }

    static func guide(for channels: [IPTVChannel]) -> IPTVGuide {
        let calendar = Calendar.current
        let evening = calendar.startOfDay(for: now)
        var schedules: [String: IPTVGuide.Schedule] = [:]
        for (channel, entry) in zip(channels, entries) where !entry.shows.isEmpty {
            schedules[channel.id] = IPTVGuide.Schedule(entry.shows.map { title, clock, minutes in
                let parts = clock.split(separator: ":").compactMap { Int($0) }
                let start = calendar.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: evening)!
                return IPTVProgramme(title: title, start: start, stop: start.addingTimeInterval(TimeInterval(minutes * 60)))
            })
        }
        return IPTVGuide(schedules: schedules)
    }

    /// A store holding the fixture lineup. Its file path is never written:
    /// SnapshotHarness windows drop input, so nothing can call `persist`.
    static func store(_ state: State) -> IPTVStore {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-livetv-preview-\(UUID().uuidString).json")
        let store = IPTVStore(profile: profile, file: file, currentProfile: { profile },
                              read: { _ in nil }, write: { _, _ in throw IPTVError.storage }, erase: { _ in })
        guard state != .empty else { return store }
        let channels = channels
        let favorites = Set(zip(channels, entries).filter { $0.1.favorite }.map { $0.0.id })
        let sources = IPTVSourceList(sources: [source], selected: source.id, favorites: [source.id: favorites])
        switch state {
        case .loading:
            store.installPreview(sources: sources, index: .empty, guide: IPTVGuide(), fetchedAt: nil, loading: true)
        case .noGuide:
            store.installPreview(sources: sources, index: IPTVChannelIndex(channels: channels), guide: IPTVGuide(),
                                 fetchedAt: nil)
        default:
            store.installPreview(sources: sources, index: IPTVChannelIndex(channels: channels),
                                 guide: guide(for: channels), fetchedAt: now.addingTimeInterval(-7 * 60))
        }
        return store
    }

    /// The Live TV page for a fixture state, with a fixed clock.
    static func screen(_ state: State) -> some View {
        let store = store(state)
        let playback = LiveChannelPlayer()
        let filters = LiveTVFilters()
        let lineup = channels
        if state == .group { filters.group = "Telugu" }
        if [.guide, .narrow, .group, .noGuide].contains(state) {
            // 5 · Star Movies playing, with Star Maa as the previous channel.
            playback.showPreview(lineup[4], previous: lineup[0])
        }
        return ProfileLiveTV(profile: profile, active: true, store: store, playback: playback, filters: filters,
                             clock: LiveTVGuideClock(fixed: now))
    }
}
