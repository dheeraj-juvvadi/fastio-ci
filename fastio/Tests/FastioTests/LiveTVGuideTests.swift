import Foundation
import Testing
@testable import Fastio

struct LiveTVGuideWindowTests {
    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    @Test(arguments: [
        ("UTC", "2026-12-11T21:12:00Z", "2026-12-11T20:30:00Z"),
        ("Asia/Kolkata", "2026-12-11T15:42:00Z", "2026-12-11T15:00:00Z"),   // 21:12 IST → 20:30 IST
        ("Asia/Kathmandu", "2026-12-11T15:27:00Z", "2026-12-11T14:45:00Z"), // 21:12 NPT → 20:30 NPT
        ("America/New_York", "2026-12-11T21:00:00Z", "2026-12-11T20:30:00Z"),
    ])
    func `window starts half an hour before the local half hour`(zone: String, now: String, start: String) {
        let window = LiveTVGuideWindow(now: date(now), timeZone: TimeZone(identifier: zone)!)
        #expect(window.start == date(start))
        #expect(window.end.timeIntervalSince(window.start) == 3 * 3600)
        #expect(window.ticks.count == 6)
        #expect(window.contains(date(now)))
    }

    @Test func `shift moves the window by whole hours`() {
        let now = date("2026-12-11T21:12:00Z")
        let utc = TimeZone(identifier: "UTC")!
        #expect(LiveTVGuideWindow(now: now, shift: 2, timeZone: utc).start == date("2026-12-11T22:30:00Z"))
        #expect(LiveTVGuideWindow(now: now, shift: -1, timeZone: utc).start == date("2026-12-11T19:30:00Z"))
    }

    @Test func `cells and the now line share one mapping`() {
        let window = LiveTVGuideWindow(start: date("2026-12-11T20:30:00Z"))
        let now = date("2026-12-11T21:12:00Z")
        let programme = IPTVProgramme(title: "Starts now", start: now, stop: now.addingTimeInterval(1800))
        let cells = window.cells([programme], width: 900)
        #expect(cells.count == 1)
        #expect(cells[0].x == window.x(now, width: 900))
        #expect(abs(window.x(now, width: 900) - 210) < 0.001)   // 42 of 180 minutes
        #expect(abs(cells[0].width - 150) < 0.001)
        #expect(cells[0].isCurrent(at: now))
    }

    @Test func `cells are clipped to the window and overlaps are trimmed`() {
        let start = date("2026-12-11T20:30:00Z")
        let window = LiveTVGuideWindow(start: start)
        func show(_ from: Double, _ to: Double) -> IPTVProgramme {
            IPTVProgramme(title: "\(from)", start: start.addingTimeInterval(from * 60), stop: start.addingTimeInterval(to * 60))
        }
        let cells = window.cells([show(-30, 30), show(20, 60), show(60, 60.05), show(150, 240), show(200, 260)], width: 180)
        #expect(cells.map(\.x) == [0, 30, 150])
        #expect(cells.map(\.width) == [30, 30, 30])
    }

    @Test func `window query matches a linear scan with overlaps and gaps`() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let rows = [(0, 120), (30, 60), (35, 130), (140, 160), (200, 220), (400, 900)].map { from, to in
            IPTVProgramme(title: "Show \(from)", start: start.addingTimeInterval(Double(from)),
                          stop: start.addingTimeInterval(Double(to)))
        }
        let schedule = IPTVGuide.Schedule(rows.reversed())
        for from in stride(from: -20, through: 950, by: 7) {
            for span in [1, 15, 90, 400] {
                let lower = start.addingTimeInterval(Double(from)), upper = lower.addingTimeInterval(Double(span))
                let expected = rows.filter { $0.stop > lower && $0.start < upper }.sorted { $0.start < $1.start }
                #expect(schedule.programmes(from: lower, to: upper) == expected)
            }
        }
    }

    @Test func `progress and duration`() {
        let start = Date(timeIntervalSince1970: 0)
        let show = IPTVProgramme(title: "Dune", start: start, stop: start.addingTimeInterval(160 * 60))
        #expect(liveTVProgress(show, at: start.addingTimeInterval(80 * 60)) == 0.5)
        #expect(liveTVProgress(show, at: start.addingTimeInterval(-60)) == 0)
        #expect(liveTVProgress(show, at: start.addingTimeInterval(10_000 * 60)) == 1)
        #expect(liveTVDuration(160 * 60) == "2h 40m")
        #expect(liveTVDuration(120 * 60) == "2h")
        #expect(liveTVDuration(45 * 60) == "45m")
    }
}

struct LiveTVRowWindowTests {
    @Test func `builds the viewport plus overscan`() {
        let top = LiveTVRowWindow(offset: 0, viewport: 440, rowHeight: 44, total: 30_000)
        #expect(top.range == 0..<14)
        let middle = LiveTVRowWindow(offset: 44 * 1_000 + 10, viewport: 440, rowHeight: 44, total: 30_000)
        #expect(middle.range == 996..<1_014)
        let bottom = LiveTVRowWindow(offset: 44 * 29_995, viewport: 440, rowHeight: 44, total: 30_000)
        #expect(bottom.range == 29_991..<30_000)
    }

    @Test func `handles small, empty and unmeasured lists`() {
        #expect(LiveTVRowWindow(offset: 0, viewport: 440, rowHeight: 44, total: 3).range == 0..<3)
        #expect(LiveTVRowWindow(offset: 0, viewport: 440, rowHeight: 44, total: 0).range.isEmpty)
        #expect(LiveTVRowWindow(offset: 0, viewport: 0, rowHeight: 44, total: 100).range == 0..<4)
        #expect(LiveTVRowWindow(offset: 44 * 500, viewport: 440, rowHeight: 44, total: 100).range == 99..<100)
    }
}

struct LiveTVChannelIndexTests {
    private func channel(_ number: Int, _ name: String, _ group: String) -> IPTVChannel {
        IPTVChannel(id: "c\(number)", name: name, group: group, guideID: "", url: URL(string: "https://fixture.invalid/\(number).m3u8")!)
    }

    private var lineup: [IPTVChannel] {
        [channel(0, "BBC One HD", "News"), channel(1, "Zee Café", "Movies"), channel(2, "bbc two", "News"),
         channel(3, "Star Sports 1", "Sports"), channel(4, "ETV Telugu", "Telugu"), channel(5, "NHK World", "News"),
         channel(6, "Ñu TV", "Movies"), channel(7, "Sky Sports F1", "Sports")]
    }

    @Test func `groups are sorted with counts and keep lineup positions`() {
        let index = IPTVChannelIndex(channels: lineup)
        #expect(index.groups == ["Movies", "News", "Sports", "Telugu"])
        #expect(index.groupCounts == [2, 3, 2, 1])
        let news = index.channels(in: "News")
        #expect(news.map(\.name) == ["BBC One HD", "bbc two", "NHK World"])
        #expect((0..<news.count).map(news.position(at:)) == [0, 2, 5])
        #expect(index.channels(in: "").count == 8)
        #expect(index.channels(in: "Missing").isEmpty)
        #expect(index.position(of: "c3") == 3)
        #expect(index.contains(id: "c7") && !index.contains(id: "c8"))
        #expect(index.favoriteCount(["c1", "c4", "gone"]) == 2)
    }

    @Test(arguments: ["bbc", "BBC", "sports", "S", "one hd", "caf", "café", "tv", "zz", "Ñu", " "])
    func `search agrees with the locale-aware reference`(query: String) async throws {
        let index = IPTVChannelIndex(channels: lineup)
        let expected = lineup.filter { $0.name.range(of: query, options: .caseInsensitive, locale: .current) != nil }
        let found = try await index.matches(group: "", query: query, favorites: nil)
        #expect(found.map(\.id) == expected.map(\.id))
        let sports = try await index.matches(group: "Sports", query: query, favorites: nil)
        #expect(sports.map(\.id) == expected.filter { $0.group == "Sports" }.map(\.id))
    }

    @Test func `favorites filter alone and with a query`() async throws {
        let index = IPTVChannelIndex(channels: lineup)
        #expect(try await index.matches(group: "", query: "", favorites: ["c0", "c3"]).map(\.id) == ["c0", "c3"])
        #expect(try await index.matches(group: "", query: "sports", favorites: ["c0", "c3"]).map(\.id) == ["c3"])
        #expect(try await index.matches(group: "", query: "", favorites: []).isEmpty)
    }

    @MainActor @Test func `dropping a large index on the main actor frees it off the main thread`() async throws {
        let before = IPTVRetirement.releases.withLock { $0 }
        var index: IPTVChannelIndex? = await Task.detached {
            IPTVChannelIndex(channels: (0..<30_000).map {
                IPTVChannel(id: "ch\($0)", name: "Fixture Channel \($0)", group: "Group \($0 % 300)", guideID: "ch\($0)",
                            url: URL(string: "https://fixture.invalid/stream/\($0).m3u8")!)
            })
        }.value
        #expect(index?.channels.count == 30_000)
        index = nil
        await IPTVRetirement.drain()
        let after = IPTVRetirement.releases.withLock { $0 }
        #expect(after.background > before.background)
        #expect(after.main == before.main)
    }
}

@MainActor struct LiveTVPreviewFixtureTests {
    @Test func `fixture lineup and guide are deterministic`() throws {
        let channels = LiveTVPreviewFixture.channels
        #expect(channels.count == 11)
        #expect(channels == LiveTVPreviewFixture.channels)
        let guide = LiveTVPreviewFixture.guide(for: channels)
        let now = LiveTVPreviewFixture.now
        let starMovies = try #require(channels.first { $0.name == "Star Movies" })
        #expect(guide.listings(for: starMovies, at: now).now?.title == "Dune")
        #expect(guide.listings(for: starMovies, at: now).next?.title == "Spider-Man: Across the Spider-Verse")
        #expect(guide.schedule(for: try #require(channels.last)) == nil)
        let window = LiveTVGuideWindow(now: now)
        #expect(Calendar.current.dateComponents([.hour, .minute], from: window.start) == DateComponents(hour: 20, minute: 30))
        for channel in channels.dropLast() {
            #expect(guide.listings(for: channel, at: now).now != nil, "\(channel.name) has a current programme")
        }
    }

    @Test(arguments: LiveTVPreviewFixture.State.allCases)
    func `fixture stores never touch network or disk`(state: LiveTVPreviewFixture.State) {
        let store = LiveTVPreviewFixture.store(state)
        switch state {
        case .empty:
            #expect(store.selected == nil)
        case .loading:
            #expect(store.loading && store.channels.isEmpty)
        case .noGuide:
            #expect(store.channels.count == 11 && store.guide.schedules.isEmpty)
        case .guide, .narrow, .group:
            #expect(store.channels.count == 11 && store.guide.schedules.count == 10)
            #expect(store.favoriteIDs.count == 5)
            #expect(store.groups == ["English", "Hindi", "Movies", "News", "Sports", "Telugu"])
        }
        #expect(store.error == nil)
    }
}

@MainActor struct LiveChannelPlayerPreviousTests {
    @Test func `previous is the last different channel`() {
        let player = LiveChannelPlayer()
        defer { player.stop() }
        let url = URL(fileURLWithPath: "/dev/null")
        let first = IPTVChannel(id: "a", name: "First", group: "", guideID: "", url: url)
        let second = IPTVChannel(id: "b", name: "Second", group: "", guideID: "", url: url)
        player.tune(first)
        #expect(player.previous == nil)
        player.tune(second)
        #expect(player.previous == first)
        player.tune(second)
        #expect(player.previous == first)
        player.tune(first)
        #expect(player.previous == second)
    }
}
