import Foundation
import Testing
@testable import Fastio

struct LiveTVArchivePackingTests {
    @Test func prevalidatedAndOriginalURLsProduceIdenticalStreamAddresses() throws {
        let inputs = [
            "https://fixture.invalid/live/%7e/%2f/%2F/%2520?flag&a=one+two&a=%26%2B#part%20one",
            "http://[2001:db8::1]:8080/a//b/c.m3u8?z=1&z=&z=3",
            "https://fixture.invalid/%E6%9D%B1%E4%BA%AC/cafe%CC%81.m3u8?empty=#",
            "https://fixture.invalid/stream?return=https%3A%2F%2Fother.invalid%2F%3Fx%3Dy"
        ]
        var channels: [IPTVChannel] = []
        for (number, input) in inputs.enumerated() {
            let url = try #require(URL(string: input, encodingInvalidCharacters: false))
            for compact in [true, false] {
                let item = IPTVChannel(id: "\(number)-\(compact)", name: "Film", group: "Local",
                                       guideID: "", url: url, compactAddress: compact)
                #expect((item.validatedArchiveSpelling != nil) == compact)
                channels.append(item)
            }
        }
        let archive = try LiveTVArchive.pack(index: IPTVChannelIndex(channels: channels), guide: IPTVGuide())
        let decoded = try archive.unpack()
        #expect(decoded.index.channels.count == channels.count)
        for (original, restored) in zip(channels, decoded.index.channels) {
            #expect(restored.id == original.id)
            #expect(restored.url.absoluteString.utf8.elementsEqual(original.url.absoluteString.utf8))
            #expect(restored.url.relativeString.utf8.elementsEqual(original.url.relativeString.utf8))
            #expect(restored.url.baseURL == original.url.baseURL)
        }
    }

    @Test func reusedBlocksPreserveShortTailsEmptyFieldsAndAliasBytes() throws {
        let url = try #require(URL(string: "https://fixture.invalid/live/one"))
        let base = try #require(URL(string: "https://fixture.invalid/lists/"))
        let relative = try #require(URL(string: "../live/two?a=%2f&a=%2B", relativeTo: base))
        let file = try #require(URL(string: "file:///fixture.invalid/test%20only.m3u8"))
        let maximum = 128 * 1024 - 4
        let channels = [
            IPTVChannel(id: "e\u{301}", name: "", group: "", guideID: String(repeating: "x", count: maximum),
                        url: url, compactAddress: true),
            IPTVChannel(id: "two", name: "東京\u{0}", group: "番組",
                        guideID: String(repeating: "Δ", count: maximum / 2), url: relative, compactAddress: true),
            IPTVChannel(id: "three", name: "Me\u{301}te\u{301}o", group: "Other",
                        guideID: String(repeating: "a", count: maximum - 1), url: file, compactAddress: true)
        ]
        #expect(channels[1].validatedArchiveSpelling == nil)
        #expect(channels[2].validatedArchiveSpelling == nil)
        // A different UTF-8 spelling of the same Swift dictionary key must
        // stay literal instead of being replaced with its lineup position.
        let alias = "é"
        let start = Date(timeIntervalSinceReferenceDate: 12.375)
        let show = IPTVProgramme(title: "", start: start, stop: start.addingTimeInterval(0.125))
        let guide = IPTVGuide(schedules: [alias: IPTVGuide.Schedule([show])])
        let archive = try LiveTVArchive.pack(index: IPTVChannelIndex(channels: channels), guide: guide)
        let decoded = try archive.unpack()
        #expect(decoded.index.channels == channels)
        #expect(decoded.guide.matches(guide))
        let key = try #require(decoded.guide.schedules.keys.first)
        #expect(key.utf8.elementsEqual(alias.utf8))
        for (original, restored) in zip(channels, decoded.index.channels) {
            #expect(original.guideID.utf8.elementsEqual(restored.guideID.utf8))
            #expect(original.url.baseURL == restored.url.baseURL)
            #expect(original.url.relativeString.utf8.elementsEqual(restored.url.relativeString.utf8))
        }
        let oversized = IPTVChannel(id: "limit", name: "", group: "", guideID: String(repeating: "x", count: maximum + 1),
                                    url: url, compactAddress: true)
        #expect(throws: IPTVError.self) {
            try LiveTVArchive.pack(index: IPTVChannelIndex(channels: [oversized]), guide: IPTVGuide())
        }
    }
}
