import Foundation
import Testing
@testable import Fastio

struct LiveTVArchiveTests {
    private let start = Date(timeIntervalSinceReferenceDate: 752_123_456.9876543)

    private func channel(_ id: String, _ url: URL, compact: Bool = true) -> IPTVChannel {
        IPTVChannel(id: id, name: "番組 · Café e\u{301} \(id)", group: "Local\n\(id.first.map(String.init) ?? "")",
                    guideID: " guide:\t\(id)\u{0}", url: url, compactAddress: compact)
    }

    @Test func opaqueIdentifiersUnicodeAndExactAddressSpellingsSurvive() throws {
        let base = try #require(URL(string: "https://fixture.invalid/playlists/"))
        let urls = [
            try #require(URL(string: "https://fixture.invalid/🎬/New Delhi/é.m3u8?name=हिन्दी")),
            try #require(URL(string: "http://[2001:db8::1]:8080/live/%7e/%2F?a=one+two&a=%26%2B&flag#clip")),
            try #require(URL(string: "../live/%2f.m3u8?x=1&x=2", relativeTo: base)),
            try #require(URL(string: "file:///synthetic/fixture%20only.m3u8"))
        ]
        let channels = [
            channel("東京", urls[0]), channel("e\u{301}", urls[1], compact: false),
            channel("relative", urls[2]), channel("", urls[3]), channel("東京", urls[1])
        ]
        let index = IPTVChannelIndex(channels: channels)
        let archive = try LiveTVArchive.pack(index: index, guide: IPTVGuide())
        let restored = try archive.unpack()
        #expect(restored.index.channels == channels)
        #expect(restored.index.id != index.id)
        #expect(restored.index.groups == index.groups)
        #expect(restored.index.groupCounts == index.groupCounts)
        #expect(restored.index.position(of: "東京") == 0)
        #expect(restored.guide.schedules.isEmpty)
        for (before, after) in zip(channels, restored.index.channels) {
            #expect(after.id.utf8.elementsEqual(before.id.utf8))
            #expect(after.name.utf8.elementsEqual(before.name.utf8))
            #expect(after.guideID.utf8.elementsEqual(before.guideID.utf8))
            #expect(after.url.baseURL == before.url.baseURL)
            #expect(after.url.relativeString.utf8.elementsEqual(before.url.relativeString.utf8))
            #expect(after.url.absoluteString.utf8.elementsEqual(before.url.absoluteString.utf8))
        }
        #expect(!String(reflecting: archive).contains("fixture.invalid"))
        #expect(!String(describing: archive).contains("relative"))
        #expect(Mirror(reflecting: archive).children.compactMap(\.label) == ["byteCount"])
    }

    @Test func sharedSchedulesNestedStopsAndExactDateBitsRoundTrip() throws {
        let url = try #require(URL(string: "https://fixture.invalid/one"))
        let channels = ["a", "b", "c", "not-listed"].map { channel($0, url) }
        let feature = IPTVProgramme(title: "Long feature 🎞", start: start, stop: start.addingTimeInterval(200))
        let brief = IPTVProgramme(title: "短報", start: start.addingTimeInterval(20.75),
                                  stop: start.addingTimeInterval(41.125))
        let shared = IPTVGuide.Schedule([brief, feature, brief])
        let different = IPTVGuide.Schedule([feature])
        let guide = IPTVGuide(schedules: ["a": shared, "b": shared, "c": different, "alias": shared,
                                          "empty-list": IPTVGuide.Schedule([])])
        let archive = try LiveTVArchive.pack(index: IPTVChannelIndex(channels: channels), guide: guide)
        let restored = try archive.unpack()
        let first = try #require(restored.guide.schedules["a"])
        #expect(restored.guide.matches(guide))
        #expect(first !== shared)
        #expect(first === restored.guide.schedules["b"])
        #expect(first === restored.guide.schedules["alias"])
        #expect(first !== restored.guide.schedules["c"])
        #expect(restored.guide.schedules["empty-list"]?.programmes.isEmpty == true)
        #expect(restored.guide.schedules["not-listed"] == nil)
        #expect(first.current(at: start.addingTimeInterval(75)) == feature)
        #expect(first.programmes(from: start, to: start.addingTimeInterval(100)) == [feature, brief, brief])
        for (before, after) in zip(shared.programmes, first.programmes) {
            #expect(after.start.timeIntervalSinceReferenceDate.bitPattern == before.start.timeIntervalSinceReferenceDate.bitPattern)
            #expect(after.stop.timeIntervalSinceReferenceDate.bitPattern == before.stop.timeIntervalSinceReferenceDate.bitPattern)
        }
        let again = try archive.unpack()
        #expect(again.guide.schedules["a"] !== first)
    }

    @Test func multipleBlocksShrinkARepeatedLineupAndReleaseItsOwners() async throws {
        weak var original: IPTVChannelIndex?
        weak var listings: IPTVGuide.Schedule?
        let count = 4_096
        func pack() throws -> (LiveTVArchive, Int) {
            var channels = [IPTVChannel]()
            var rawBytes = 0
            let shared = IPTVGuide.Schedule([IPTVProgramme(title: "Daily edition", start: start,
                                                           stop: start.addingTimeInterval(1_800))])
            listings = shared
            var schedules = [String: IPTVGuide.Schedule]()
            for n in 0..<count {
                let text = "https://fixture.invalid/live/repeated/provider/channel/\(n).m3u8?quality=high&variant=one"
                let id = "channel-\(n)"
                let title = "Public fixture channel \(n)"
                let group = "Region \(n % 10)"
                let url = try #require(URL(string: text))
                channels.append(IPTVChannel(id: id, name: title, group: group, guideID: id, url: url, compactAddress: true))
                schedules[id] = shared
                rawBytes += text.utf8.count + id.utf8.count * 2 + title.utf8.count + group.utf8.count
            }
            let index = IPTVChannelIndex(channels: channels)
            original = index
            return (try LiveTVArchive.pack(index: index, guide: IPTVGuide(schedules: schedules)), rawBytes)
        }
        let (archive, rawBytes) = try pack()
        // The source guide retires its dictionary on the utility queue.
        await IPTVRetirement.drain()
        #expect(original == nil)
        #expect(listings == nil)
        #expect(archive.byteCount > 0)
        #expect(archive.byteCount < rawBytes / 2)
        let restored = try archive.unpack()
        #expect(restored.index.channels.count == count)
        #expect(restored.index.position(of: "channel-4095") == count - 1)
        #expect(restored.index.channels(in: "Region 0").count == 410)
        #expect(restored.guide.schedules.count == count)
        let first = try #require(restored.guide.schedules["channel-0"])
        #expect(restored.guide.schedules.values.allSatisfy { $0 === first })
    }

    @Test func emptyInputAndFieldsAtTheBlockBoundary() throws {
        let empty = try LiveTVArchive.pack(index: .empty, guide: IPTVGuide()).unpack()
        #expect(empty.index.channels.isEmpty && empty.guide.schedules.isEmpty)
        let title = String(repeating: "Δ", count: 65_534)
        func guide(_ text: String) -> IPTVGuide {
            let programme = IPTVProgramme(title: text, start: start, stop: .distantFuture)
            return IPTVGuide(schedules: ["extra": IPTVGuide.Schedule([programme])])
        }
        let original = guide(title)
        let restored = try LiveTVArchive.pack(index: .empty, guide: original).unpack()
        #expect(restored.guide.matches(original))
        #expect(throws: IPTVError.self) { try LiveTVArchive.pack(index: .empty, guide: guide(title + "x")) }
    }

    @Test func cancellationStopsReadsAndWritesWithoutConsumingTheArchive() async throws {
        let url = try #require(URL(string: "https://fixture.invalid/live"))
        let index = IPTVChannelIndex(channels: [channel("channel", url)])
        let archive = try LiveTVArchive.pack(index: index, guide: IPTVGuide())
        let read = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try archive.unpack()
        }
        let write = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try LiveTVArchive.pack(index: index, guide: IPTVGuide())
        }
        await #expect(throws: CancellationError.self) { try await read.value }
        await #expect(throws: CancellationError.self) { try await write.value }
        let intact = try archive.unpack()
        #expect(intact.index.channels == index.channels)
    }
}
