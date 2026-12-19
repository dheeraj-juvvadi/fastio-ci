import FastioRecs
import FastioRecsBridge
import Foundation
import Testing
@testable import Fastio

@MainActor
struct HomeWideShelfTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func film(_ number: Int, logo: Bool = true) -> RecsPage.Card {
        let base = "https://art.example.invalid/\(number)"
        return RecsPage.Card(id: TitleID(.movie, number), name: "Film \(number)", poster: base + "/poster",
                             backdrop: base + "/still", template: "film-title-art", logo: logo ? base + "/logo" : nil)
    }

    @Test func opaquePlaceholdersAndFlatShadingFailTheArtworkCheck() {
        let width = 128, height = 84, stride = width * 4 + 16
        let box = CGRect(x: 32, y: 10, width: 80, height: 50)
        for alphaFirst in [false, true] {
            var pixels = [UInt8](repeating: 17, count: stride * height)
            func visible(_ region: CGRect) -> Bool {
                pixels.withUnsafeBufferPointer {
                    SnapshotHarness.Coverage.hasArtworkTexture(bytes: $0.baseAddress!, width: width,
                        height: height, bytesPerRow: stride, alphaFirst: alphaFirst, box: region)
                }
            }
            for y in 0..<height {
                for x in 0..<width {
                    let i = y * stride + x * 4
                    pixels[i + (alphaFirst ? 0 : 3)] = 255
                    pixels[i + 1] = UInt8(x / 5)
                }
            }
            #expect(!visible(box))
            for y in 12..<54 {
                for x in 53..<80 { pixels[y * stride + x * 4 + (alphaFirst ? 3 : 0)] = 51 }
            }
            #expect(visible(box))
            #expect(!visible(box.offsetBy(dx: 50, dy: 0)))
        }
    }

    @Test func severalFullCardsAndANextCardAtRealMacWindowSizes() {
        for (window, count) in [(1024, 3), (1440, 4), (1920, 6)] {
            let width = CGFloat(window) - 76
            let layout = HomeSpotlightLayout(width: width, padding: 24, count: 10)
            let gap = HomeSpotlightLayout.gap
            let peek = width - 24 - CGFloat(count) * (layout.size.width + gap)
            #expect(peek > 70 && peek < layout.size.width * 0.55)
            #expect(abs(layout.size.width * 9 / 16 - layout.size.height) <= 0.5)
            #expect(!layout.panorama)
        }
    }

    @Test func shortShelvesReachTheTrailingInsetWithoutOverflow() {
        for count in 1...4 {
            let layout = HomeSpotlightLayout(width: 1364, padding: 24, count: count)
            let total = CGFloat(count) * layout.size.width + CGFloat(count - 1) * HomeSpotlightLayout.gap
            #expect(total <= 1316)
            #expect(1316 - total < CGFloat(count))
            #expect(layout.panorama == (count == 1))
            #expect(layout.size.height <= 252)
        }
        for proposal in [CGFloat.zero, -1, .infinity, .nan] {
            let layout = HomeSpotlightLayout(width: proposal, padding: 24, count: 7)
            #expect(layout.size.width.isFinite && layout.size.width > 0)
        }
    }

    @Test func missingArtworkAndStaleEpisodesDoNotLeaveHoles() {
        func episode(_ age: Double) -> RecsPage.Card {
            RecsPage.Card(id: TitleID(.tv, 4), name: "Series", poster: "https://art.example.invalid/poster",
                          backdrop: "https://art.example.invalid/still", template: "new-episode",
                          season: 1, episode: 3, episodeRelease: now.addingTimeInterval(-age))
        }
        let items = [episode(10), film(3, logo: false), film(4), film(5)]
        let valid = HomeSpotlightPick.eligible(items, known: [:], history: [], identities: .init(), now: now)
        #expect(valid.map(\.card.id) == [TitleID(.tv, 4), TitleID(.movie, 4), TitleID(.movie, 5)])
        #expect(Set(valid.map(\.focusID)).count == 3)
        #expect(valid.allSatisfy { $0.focusID.hasPrefix("for-you/spotlight/") })
        let expired = HomeSpotlightPick.eligible([episode(15 * 86_400), film(5)], known: [:],
                                               history: [], identities: .init(), now: now)
        #expect(expired.map(\.card.id) == [TitleID(.movie, 5)])
    }

    @Test func returningToTheSameShelfRestoresOnlyItsVisibleOrder() throws {
        let memory = HomeForYouMemory()
        let row = HomeSpotlightLayout.rowID
        let page = RecsPage(hero: nil, rows: [], spotlights: [film(4), film(5), film(6)])
        let first = try #require(memory.positions(for: page)[row])
        first.recordPage(2)
        #expect(memory.positions(for: page)[row]?.restorePage(count: 3) == 2)
        let filtered = try #require(memory.positions(for: page, visibleSpotlights: [film(4).id, film(6).id])[row])
        #expect(filtered !== first)
        #expect(filtered.restorePage(count: 2) == 0)
        #expect(memory.positions(for: page, visibleSpotlights: [])[row] == nil)
    }

    @Test func populatedCaptureHasDistinctMoviesAndShows() {
        let movies = SnapshotSpotlightFixture.catalog(series: false)
        let series = SnapshotSpotlightFixture.catalog(series: true)
        #expect(movies.count == 18 && series.count == 11)
        #expect(movies.allSatisfy { $0.type == .movie })
        #expect(series.allSatisfy { $0.type == .series })
        let items = movies + series
        #expect(Set(items.map(\.id)).count == items.count)
        #expect(Set(items.map(\.name)).count == items.count)
        #expect(Set(items.compactMap(\.poster)).count == items.count)
    }

    @Test func pageAndKeyboardActionsUseTheActuallyVisibleCardsAfterPanning() {
        let ids = (0..<18).map { "shelf/\($0)" }
        let cursor = HomeRowCursor()
        #expect(cursor.page(in: [], from: 0, direction: 1) == nil)
        cursor.received([ids[7], ids[6], ids[8], ids[9]])
        #expect(cursor.page(in: ids, from: 0, direction: 1) == 9)
        #expect(cursor.page(in: ids, from: 15, direction: -1) == 3)
        #expect(cursor.neighbor(in: ids, from: 0, direction: 1) == 6)
        #expect(cursor.neighbor(in: ids, from: 16, direction: -1) == 9)
        #expect(cursor.neighbor(in: ids, from: 7, direction: 1) == 8)
        #expect(cursor.neighbor(in: ids, from: 6, direction: -1) == 5)
        cursor.received([ids[0], ids[1]])
        #expect(cursor.page(in: ids, from: 16, direction: -1) == 0)
        #expect(cursor.neighbor(in: ids, from: 0, direction: -1) == nil)
    }

    @Test func sharedNumericIDsHaveSeparateFocusAndScrollTargets() {
        let movie = MediaItem(id: "tmdb:7", type: .movie, name: "Film")
        let show = MediaItem(id: "tmdb:7", type: .series, name: "Series")
        #expect(movie.homeShelfID != show.homeShelfID)
        #expect(movie.homeShelfID == MediaItem(id: movie.id, type: .movie, name: "Renamed").homeShelfID)
    }

    @Test func nonKeyWindowsRetainVisibleShelvesButHiddenTabsDoNotRender() {
        #expect(HomeForYouMemory.showsContent(mounted: true, tabVisible: true, active: false, focused: false))
        #expect(!HomeForYouMemory.showsContent(mounted: true, tabVisible: false, active: false, focused: true))
        #expect(!HomeForYouMemory.showsContent(mounted: false, tabVisible: true, active: false, focused: true))
        #expect(HomeForYouMemory.showsContent(mounted: true, tabVisible: nil, active: true, focused: false))
    }

    @Test func aFutureReleaseRespectsTheProfilesHomeFilter() {
        let future = RecsPage.Card(id: TitleID(.movie, 23), name: "Upcoming", poster: "poster",
                                   backdrop: "backdrop", template: "coming-soon", logo: "logo")
        let list = [film(10), future, film(24)]
        let filtered = HomeSpotlightPick.eligible(list, known: [:], history: [], identities: .init(),
                                                 now: now, hideUnreleased: true)
        let all = HomeSpotlightPick.eligible(list, known: [:], history: [], identities: .init(), now: now)
        #expect(filtered.map(\.card.id) == [film(10).id, film(24).id])
        #expect(all.map(\.card.id) == list.map(\.id))
    }

    @Test func localVideoMetadataCannotRedirectAnEpisodeToAnotherSeriesOrEpisode() {
        let target = HomeSpotlightFacts.Episode(season: 2, episode: 5)
        func card(_ episodeID: String?) -> RecsPage.Card {
            .init(id: TitleID(.tv, 48), name: "Series", poster: nil, backdrop: nil,
                  template: "new-episode", season: 2, episode: 5, episodeID: episodeID, episodeRelease: now)
        }
        var item = card(nil).mediaItem
        item.videos = [Video(id: "tmdb:99:2:5"), Video(id: "tmdb:48:1:4", season: 2, episode: 5)]
        #expect(card(nil).sourceVideo(for: target, in: item).id == "tmdb:48:2:5")
        item.videos?.append(Video(id: "provider-video", season: 2, episode: 5))
        #expect(card(nil).sourceVideo(for: target, in: item).id == "provider-video")
        item.videos?.append(Video(id: "tmdb:48:2:5", title: "Episode 5"))
        let exact = card("tmdb:48:2:5").sourceVideo(for: target, in: item)
        #expect(exact.id == "tmdb:48:2:5")
        #expect(exact.title == "Episode 5")
        item.id = "tmdb:99"
        #expect(card(nil).sourceVideo(for: target, in: item).id == "tmdb:48:2:5")
    }
}
