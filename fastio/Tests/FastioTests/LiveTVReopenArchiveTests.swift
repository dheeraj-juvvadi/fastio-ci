import Foundation
import Testing
@testable import Fastio

@MainActor struct LiveTVReopenArchiveTests {
    @Test func reopenDuringPackingKeepsTheLiveIndexAndRejectsLateCompletion() async throws {
        let owner = UUID()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = IPTVStore(profile: owner, file: file, currentProfile: { owner },
                              read: { _ in Issue.record("Unexpected provider lookup"); return nil })
        let source = IPTVSource(id: UUID(), name: "News", kind: .playlist)
        let url = try #require(URL(string: "https://guide.invalid/live"))
        func installLineup() {
            let index = IPTVChannelIndex(channels: (0..<5_000).map { n in
                IPTVChannel(id: "ch-\(n)", name: "Station \(n)", group: "News", guideID: "\(n)", url: url,
                            compactAddress: true)
            })
            let schedule = IPTVGuide.Schedule([.init(title: "Today", start: .distantPast, stop: .distantFuture)])
            store.installPreview(sources: .init(sources: [source], selected: source.id), index: index,
                                 guide: .init(schedules: ["ch-0": schedule]), fetchedAt: .now)
        }
        installLineup()
        weak var index: IPTVChannelIndex? = store.channelIndex
        weak var schedule: IPTVGuide.Schedule? = store.guide.schedules["ch-0"]
        store.cancelLoads()

        // Hold a successful worker result across cancellation, even if the
        // machine is fast enough to finish the real compression immediately.
        let packed = DeadlineBox<Bool>()
        let resume = DeadlineBox<Void>()
        let cancelled = DeadlineBox<Bool>()
        defer {
            packed.finish(false)
            resume.finish(())
            store.cancelLoads()
        }
        let pack: IPTVStore.ArchivePacker = { index, guide in
            let result = try LiveTVArchive.pack(index: index, guide: guide)
            packed.finish(!Thread.isMainThread)
            _ = await resume.wait()
            cancelled.finish(Task.isCancelled)
            return result
        }
        var releases = 0
        let departure = try #require(store.retireLargeLineup(after: .seconds(30), pack: pack) { releases += 1 })
        let packedOffMain = await bounded { await packed.wait() == true }
        try #require(packedOffMain == true, "Packing must start on a worker during the grace period")
        let reopened = await bounded { await store.load(); return true }
        try #require(reopened == true, "Reopening must not wait for the worker")
        #expect(departure.isCancelled)
        #expect(store.channelIndex === index)
        #expect(store.guide.schedules["ch-0"] != nil)
        #expect(store.guide.schedules["ch-0"] === schedule)
        #expect(!store.loading && !store.awaitingLineup)

        resume.finish(())
        await departure.value
        let workerCancelled = await cancelled.wait()
        #expect(workerCancelled == true)
        #expect(releases == 0)
        #expect(store.channelIndex === index)
        #expect(store.guide.schedules["ch-0"] === schedule)

        let next = try #require(store.retireLargeLineup(after: .zero) { releases += 1 })
        await next.value
        #expect(releases == 1)
        #expect(store.channels.isEmpty && store.guide.schedules.isEmpty)
        #expect(index == nil)
        #expect(schedule == nil)
        await store.load()
        #expect(store.channels.last?.id == "ch-4999")
        #expect(store.guide.schedules["ch-0"]?.current(at: .now)?.title == "Today")
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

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
