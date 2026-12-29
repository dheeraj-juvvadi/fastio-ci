import Combine
import SwiftUI

struct LibraryRelease: Identifiable {
    struct ID: Hashable {
        let seriesID: String
        let videoID: String
    }
    let item: MediaItem
    let video: Video
    let date: Date
    var id: ID { ID(seriesID: item.id, videoID: video.id) }
}

enum LibraryReleaseDates {
    // A release date without a time is a local calendar day. Treating it as UTC
    // assigns every midnight-only episode to yesterday in western time zones.
    static func parse(_ raw: String?, calendar: Calendar) -> Date? {
        guard let raw else { return nil }
        if raw.count == 10 {
            let parts = raw.split(separator: "-")
            guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
                  let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]) else { return nil }
            var gregorian = Calendar(identifier: .gregorian)
            gregorian.timeZone = calendar.timeZone
            let components = DateComponents(year: year, month: month, day: day)
            guard let date = gregorian.date(from: components),
                  gregorian.component(.month, from: date) == month,
                  gregorian.component(.day, from: date) == day else { return nil }
            return date
        }
        if let date = try? Date(raw, strategy: .iso8601) { return date }
        return try? Date(raw, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    static func schedule(_ items: [MediaItem], calendar: Calendar) -> [Date: [LibraryRelease]] {
        var groups: [Date: [LibraryRelease]] = [:]
        var seen = Set<LibraryRelease.ID>()
        for item in items where item.type == .series || item.type == .tv {
            var summary = item
            summary.videos = nil
            for video in item.videos ?? [] {
                guard let date = parse(video.released, calendar: calendar) else { continue }
                let entry = LibraryRelease(item: summary, video: video, date: date)
                guard seen.insert(entry.id).inserted else { continue }
                groups[calendar.startOfDay(for: date), default: []].append(entry)
            }
        }
        return groups.mapValues { rows in
            rows.sorted {
                if $0.date != $1.date { return $0.date < $1.date }
                if $0.item.name != $1.item.name { return $0.item.name.localizedStandardCompare($1.item.name) == .orderedAscending }
                return ($0.video.season ?? 0, $0.video.episode ?? 0, $0.video.id)
                     < ($1.video.season ?? 0, $1.video.episode ?? 0, $1.video.id)
            }
        }
    }

    static func monthCells(containing selected: Date, calendar: Calendar) -> [Date?] {
        guard let interval = calendar.dateInterval(of: .month, for: selected),
              let days = calendar.range(of: .day, in: .month, for: selected) else { return [] }
        let offset = (calendar.component(.weekday, from: interval.start) - calendar.firstWeekday + 7) % 7
        return Array(repeating: nil, count: offset) + days.map { day in
            calendar.date(byAdding: .day, value: day - 1, to: interval.start)
        }
    }
}

@MainActor
final class LibraryReleaseCalendarLoader: ObservableObject {
    typealias Fetch = @MainActor (MediaItem) async -> MediaItem?
    @Published private(set) var days: [Date: [LibraryRelease]] = [:]
    @Published private(set) var missing = 0
    @Published private(set) var loading = false
    private var generation = UUID()

    func load(seeds: [MediaItem], calendar: Calendar, fetch: @escaping Fetch) async {
        let token = UUID()
        generation = token
        loading = true
        missing = 0
        days = [:]
        var collected: [MediaItem] = []
        for start in stride(from: 0, to: seeds.count, by: 4) {
            let batch = seeds[start..<min(start + 4, seeds.count)]
            let results = await withTaskGroup(of: MediaItem?.self) { group in
                for seed in batch { group.addTask { await fetch(seed) } }
                var resolved: [MediaItem] = []
                for await item in group { if let item { resolved.append(item) } }
                return resolved
            }
            guard !Task.isCancelled, token == generation else { return }
            collected += results
            missing += batch.count - results.count
        }
        guard !Task.isCancelled, token == generation else { return }
        days = LibraryReleaseDates.schedule(collected, calendar: calendar)
        loading = false
    }
}

/// The calendar and Continue Watching share the same two profile controls.
/// Unconfirmed watch state stays blurred until the active profile's history
/// lookup finishes.
struct NuvioCalendarArt: Equatable {
    let source: String?
    let blur: Bool

    init(item: MediaItem, video: Video, home: HomePreferences, watched: Bool, desktop: Bool) {
        let still = (!desktop || home.useEpisodeThumbnails) && video.thumbnail?.isEmpty == false
        source = still ? video.thumbnail : item.background ?? item.poster
        blur = desktop && still && home.blurNextUp && !watched
    }
}

struct LibraryReleaseCalendar: View {
    @ObservedObject private var store = LibraryStore.shared
    @ObservedObject private var settings = Settings.shared
    @StateObject private var loader = LibraryReleaseCalendarLoader()
    @Environment(\.calendar) private var calendar
    @Environment(\.pushTitle) private var pushTitle
    @State private var selected = Date()
    @State private var revision = UUID()
    @State private var source: LibraryRelease?
    @Environment(\.screenIsActive) private var active
    @Environment(\.nuvioDesktopScale) private var desktopScale
    @State private var completed = Set<String>()
    @State private var watchedProfile: UUID?
    @State private var watchRevision = 0

    private struct WatchKey: Equatable {
        let profile: UUID?
        let revision: Int
    }

    private var watchRequest: WatchKey? {
        guard active, desktopScale != nil, settings.home.blurNextUp && settings.home.useEpisodeThumbnails else { return nil }
        return WatchKey(profile: settings.activeProfileID, revision: watchRevision)
    }

    private func art(_ release: LibraryRelease) -> NuvioCalendarArt {
        let id = WatchHistory.key(itemID: release.item.id, season: release.video.season, episode: release.video.episode)
        let watched = watchedProfile == settings.activeProfileID && completed.contains(id)
        return NuvioCalendarArt(item: release.item, video: release.video, home: settings.home,
                                watched: watched, desktop: desktopScale != nil)
    }

    init(initialDate: Date = Date()) {
        _selected = State(initialValue: initialDate)
    }

    private var seeds: [MediaItem] {
        store.savedItems.map(\.mediaItem).filter { $0.type == .series || $0.type == .tv }
    }
    private struct LoadKey: Hashable {
        let profile: UUID?
        let ids: [String]
        let calendar: Calendar
        let revision: UUID
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 14) {
                    BackDroplet()
                    ScreenChrome(title: "Release calendar", subtitle: "Episodes from your saved series")
                }
                HStack {
                    Text(selected.formatted(.dateTime.month(.wide).year())).font(FFont.section)
                    Spacer()
                    Button("Today") { selected = Date() }
                    Droplet(icon: "chevron.backward", size: 32, accessibilityTitle: "Previous month") { move(-1) }
                    Droplet(icon: "chevron.forward", size: 32, accessibilityTitle: "Next month") { move(1) }
                }
                if seeds.isEmpty {
                    DiscoverEmptyCard(title: "No saved series", message: "Save a series to see its episode release dates here.")
                } else {
                    calendarGrid
                    if loader.loading { FLoader(label: "Loading episode dates") }
                    else {
                        if loader.missing > 0 {
                            HStack {
                                Text("Schedules unavailable for \(loader.missing) of \(seeds.count) series.")
                                    .font(FFont.caption).foregroundStyle(Theme.ink2)
                                PillButton(title: "Retry", height: 30) { revision = UUID() }
                            }
                        }
                        agenda
                    }
                }
            }
            .frame(maxWidth: 1000, alignment: .leading)
            .nuvioStickScrollTarget()
            .padding(28)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.canvas)
        .nuvioControllerContext(active && desktopScale != nil ? .catalog : [])
        .onReceive(WatchHistory.shared.$entries.dropFirst()) { _ in
            if watchRequest != nil { watchRevision &+= 1 }
        }
        .onReceive(WatchedStore.shared.$items.dropFirst()) { _ in
            if watchRequest != nil { watchRevision &+= 1 }
        }
        .task(id: watchRequest) {
            guard let request = watchRequest else { return }
            let progress = WatchHistory.shared.entries
            let explicit = WatchedStore.shared.items
            let watched = await Task.detached(priority: .utility) {
                var keys = Set<String>()
                for row in progress where row.isEffectivelyCompleted && row.isEpisode {
                    keys.insert(WatchHistory.key(itemID: row.itemID, season: row.season, episode: row.episode))
                }
                for row in explicit where row.isEpisode {
                    keys.insert(WatchHistory.key(itemID: row.itemID, season: row.season, episode: row.episode))
                }
                return keys
            }.value
            guard !Task.isCancelled, request == watchRequest else { return }
            if completed != watched { completed = watched }
            if watchedProfile != request.profile { watchedProfile = request.profile }
        }
        .pushedScreenChrome()
        .sheet(item: $source) { release in
            StreamListView(item: release.item, video: release.video, onClose: { source = nil })
        }
        .task(id: active ? LoadKey(profile: settings.activeProfileID, ids: seeds.map(\.id), calendar: calendar, revision: revision) : nil) {
            guard active else { return }
            let stored = settings.home.seriesMetadata
            await loader.load(seeds: seeds, calendar: calendar) { seed in
                let detail = MetaDetailLoader(item: seed)
                await detail.load(settings: settings)
                if !(detail.item.videos ?? []).isEmpty { return detail.item }
                if let fallback = stored[seed.id], !(fallback.videos ?? []).isEmpty { return fallback }
                return detail.errorMessage == nil ? detail.item : nil
            }
        }
    }

    private func move(_ step: Int) {
        guard let month = calendar.dateInterval(of: .month, for: selected),
              let start = calendar.date(byAdding: .month, value: step, to: month.start) else { return }
        selected = loader.days.keys.filter { calendar.isDate($0, equalTo: start, toGranularity: .month) }.min() ?? start
    }

    private var calendarGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 7), spacing: 4) {
            ForEach(0..<7, id: \.self) { i in
                Text(calendar.shortStandaloneWeekdaySymbols[(i + calendar.firstWeekday - 1) % 7])
                    .font(FFont.caption).foregroundStyle(Theme.ink2).frame(maxWidth: .infinity, alignment: .leading)
            }
            let cells = LibraryReleaseDates.monthCells(containing: selected, calendar: calendar)
            ForEach(cells.indices, id: \.self) { i in
                if let day = cells[i] { cell(day) } else { Color.clear.frame(height: 54) }
            }
        }
    }

    private func cell(_ day: Date) -> some View {
        let active = calendar.isDate(day, inSameDayAs: selected)
        let events = loader.days[day] ?? []
        return Button { selected = day } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(String(calendar.component(.day, from: day))).font(FFont.body.weight(.semibold))
                if let first = events.first {
                    HStack(spacing: 3) {
                        Text(first.item.name).lineLimit(1)
                        if events.count > 1 { Text("+\(events.count - 1)") }
                    }.font(FFont.caption)
                }
            }
            .padding(.horizontal, 8).frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
            .foregroundStyle(active ? Theme.canvas : Theme.ink)
            .background(active ? Theme.ink : Theme.fill.opacity(events.isEmpty ? 0.35 : 1), in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                if calendar.isDateInToday(day) && !active {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.ink2, lineWidth: 1)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(day.formatted(date: .complete, time: .omitted))
        .accessibilityValue("\(events.count) episodes")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var agenda: some View {
        let day = calendar.startOfDay(for: selected)
        let events = loader.days[day] ?? []
        return VStack(alignment: .leading, spacing: 12) {
            Text(selected.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())).font(FFont.section)
            if events.isEmpty {
                Text("No announced releases on this day.").font(FFont.body).foregroundStyle(Theme.ink2)
                if let next = loader.days.keys.filter({ $0 > day }).min() {
                    PillButton(title: "Next release · " + next.formatted(date: .abbreviated, time: .omitted), height: 32) { selected = next }
                }
            }
            ForEach(events) { release in
                HStack {
                    Button { pushTitle?(release.item) } label: {
                        HStack(spacing: 14) {
                            let image = art(release)
                            if let raw = image.source, let url = URL(string: raw) {
                                CachedImage(url: url, contentMode: .fill, targetSize: CGSize(width: 106, height: 60),
                                            placeholder: { Theme.fill }, failure: { Theme.fill })
                                    .frame(width: 106, height: 60)
                                    .blur(radius: image.blur ? 18 : 0)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                Text(release.item.name).font(FFont.body.weight(.semibold))
                                Text([release.video.label, release.video.title].compactMap { $0 }.joined(separator: " · "))
                                    .font(FFont.caption).foregroundStyle(Theme.ink2)
                            }
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Spacer()
                    if release.date <= Date() {
                        PillButton(title: "Sources", icon: "play.fill", height: 32) { source = release }
                    }
                }
                Divider()
            }
        }
    }
}
