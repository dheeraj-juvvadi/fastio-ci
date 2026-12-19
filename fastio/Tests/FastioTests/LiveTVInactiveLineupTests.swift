import Foundation
import Testing
@testable import Fastio

@MainActor
struct LiveTVInactiveLineupTests {
    private final class Owner {
        var id = UUID()
    }

    private func fixture(_ owner: Owner, count: Int = 5_000) throws -> IPTVStore {
        let store = IPTVStore(profile: owner.id,
                              file: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                              currentProfile: { owner.id },
                              read: { _ in Issue.record("Unexpected credential read"); return nil })
        let source = IPTVSource(id: UUID(), name: "Fixture", kind: .playlist)
        let address = try #require(URL(string: "https://provider.invalid/live"))
        let channels = (0..<count).map { n in
            IPTVChannel(id: "id-\(n)", name: "Channel \(n)", group: "Main", guideID: "guide-\(n)", url: address)
        }
        let schedule = IPTVGuide.Schedule([.init(title: "News", start: .distantPast, stop: .distantFuture)])
        let data = IPTVSourceList(sources: [source], selected: source.id, favorites: [source.id: ["id-0"]])
        store.installPreview(sources: data, index: IPTVChannelIndex(channels: channels),
                             guide: .init(schedules: ["id-0": schedule]), fetchedAt: .now)
        store.cancelLoads()
        return store
    }

    @Test func idleLineupReopensWithTheSameDataAndNoProviderRequest() async throws {
        let owner = Owner()
        let store = try fixture(owner)
        let fetched = store.guideFetchedAt
        let original = store.channelIndex.id
        let filters = LiveTVFilters()
        filters.group = "Main"
        filters.query = "Channel 48"
        let request = LiveTVFilters.Request(lineup: original, group: filters.group, query: filters.query, favorites: nil)
        await filters.filter(request, in: store.channelIndex)
        #expect(filters.result != nil)
        let retirement = try #require(store.retireLargeLineup(after: .zero) { filters.invalidate() })
        await retirement.value
        #expect(filters.result == nil)
        #expect(store.channels.isEmpty && store.guide.schedules.isEmpty)
        #expect(store.awaitingLineup)
        #expect(store.guideFetchedAt == fetched)
        #expect(store.favoriteIDs == ["id-0"])
        await store.load()
        #expect(store.channelIndex.id != original)
        #expect(store.channels.count == 5_000)
        #expect(store.channels.last?.id == "id-4999")
        #expect(store.guide.schedules["id-0"]?.current(at: .now)?.title == "News")
        #expect(filters.query == "Channel 48" && filters.group == "Main")
        #expect(!store.loading && !store.awaitingLineup && store.error == nil && !store.guideLoading)
    }

    @Test func quickReturnPreservesTheExistingIndex() async throws {
        let store = try fixture(Owner())
        let initial = store.channelIndex
        let retirement = try #require(store.retireLargeLineup(after: .seconds(60)) { Issue.record("Active rows released") })
        await store.load()
        await retirement.value
        #expect(store.channelIndex === initial)
    }

    @Test func aChangedOwnerOrNewSourceCannotRestoreTheOldGuide() async throws {
        let owner = Owner()
        let store = try fixture(owner)
        let retirement = try #require(store.retireLargeLineup(after: .zero) {})
        await retirement.value
        owner.id = UUID()
        await store.load()
        #expect(store.channels.isEmpty)
        owner.id = store.profile
        let next = IPTVSource(id: UUID(), name: "New", kind: .playlist)
        store.installPreview(sources: .init(sources: [next], selected: next.id), index: .empty,
                             guide: .init(), fetchedAt: nil)
        await store.load()
        #expect(store.channels.isEmpty && store.guide.schedules.isEmpty)
    }

    @Test func smallLineupsDoNotPayForCompression() throws {
        let store = try fixture(Owner(), count: 4)
        #expect(store.retireLargeLineup(after: .zero) {} == nil)
        #expect(store.channels.count == 4)
    }

    @Test func largeLineupsRetainOnlyAShortReturnWindow() {
        #expect(IPTVStore.indexGracePeriod(channelCount: 5_000) == .seconds(4))
        #expect(IPTVStore.indexGracePeriod(channelCount: 10_000) == .seconds(2))
        #expect(IPTVStore.indexGracePeriod(channelCount: 30_000) == .milliseconds(750))
    }
}
