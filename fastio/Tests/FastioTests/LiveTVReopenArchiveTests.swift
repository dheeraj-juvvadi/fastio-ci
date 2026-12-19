import Foundation
import Testing
@testable import Fastio

@MainActor struct LiveTVReopenArchiveTests {
    @Test func successiveDeparturesPreserveUpdatesAndCannotReuseAnOlderLineup() async throws {
        let owner = UUID()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = IPTVStore(profile: owner, file: file, currentProfile: { owner },
                              read: { _ in Issue.record("Unexpected provider lookup"); return nil })
        let id = UUID()
        let source = IPTVSource(id: id, name: "News", kind: .playlist)
        let page = IPTVSourceList(sources: [source], selected: id)
        let address = try #require(URL(string: "https://guide.invalid/catalog"))
        func replace(_ name: String) {
            let channels = (0..<5_000).map { index in
                IPTVChannel(id: "station-\(index)", name: "\(name) \(index)", group: "Group",
                            guideID: "\(index)", url: address, compactAddress: true)
            }
            let schedule = IPTVGuide.Schedule([.init(title: name, start: .distantPast, stop: .distantFuture)])
            store.installPreview(sources: page, index: IPTVChannelIndex(channels: channels),
                                 guide: .init(schedules: ["station-0": schedule]), fetchedAt: .now)
        }
        var releases = 0
        func reopen(_ name: String) async throws {
            let oldID = store.channelIndex.id
            let work = try #require(store.retireLargeLineup(after: .zero) { releases += 1 })
            await work.value
            #expect(store.channels.isEmpty)
            await store.load()
            #expect(store.channelIndex.id != oldID)
            #expect(store.channels.first?.name == "\(name) 0")
            #expect(store.guide.schedules["station-0"]?.current(at: .now)?.title == name)
        }
        replace("Early")
        try await reopen("Early")
        try await reopen("Early")
        replace("Late")
        try await reopen("Late")
        #expect(releases == 3)
        let before = store.channelIndex
        let work = try #require(store.retireLargeLineup(after: .seconds(30)) { releases += 1 })
        await Task.yield()
        await store.load()
        await work.value
        #expect(store.channelIndex === before)
        #expect(releases == 3)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}
