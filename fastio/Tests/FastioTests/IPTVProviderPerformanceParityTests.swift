import Foundation
import Testing
@testable import Fastio

struct IPTVProviderPerformanceParityTests {
    private let base = URL(string: "https://fixture.invalid/network/channels.m3u")!

    private func parse(_ text: String, override: URL? = nil) throws -> IPTVLineup {
        try IPTVProvider.parseM3U(Data(text.utf8), base: base, guideOverride: override)
    }

    @Test func mixedNewlinesAndUnterminatedFinalRecord() throws {
        let breaks = ["\n", "\r", "\r\n", "\u{b}", "\u{c}", "\u{85}", "\u{2028}", "\u{2029}"]
        var body = "\u{feff} \t#EXTM3U x-tvg-url=\"../guide.xml,backup.xml\"\n\r\n"
        var names: [String] = []
        for (index, separator) in breaks.enumerated() {
            let name = "Channel \(index) © — Café 東京"
            names.append(name)
            body += separator + "\u{feff}#EXTINF:-1,\t\(name)\u{a0}" + separator
            body += "\tstream/\(index).m3u8"
        }
        let result = try parse(body)
        #expect(result.channels.map(\.name) == names)
        #expect(result.guideURL?.absoluteString == "https://fixture.invalid/guide.xml")
        #expect(result.skipped == 0)
    }

    @Test func quotedEntriesMatchTheGeneralGrammarIncludingRepeatedGuideIDs() throws {
        // An ignored decimal duration exercises the general attribute parser
        // on exactly the same metadata, names and addresses.
        var body = "#EXTM3U\n"
        for index in 0..<512 {
            body += "#EXTINF:-1 tvg-id='old'\tTVG-ID=\"\(index % 8)\" group-title='Local, \"Live\"' "
            body += "tvg-logo='ignored' tvg-name=\"Station's, \(index)\","
            if index.isMultiple(of: 2) { body += "  Feed, \(index)" }
            body += "\n\(index).m3u8?a=%2F&b=2\n"
        }
        let result = try parse(body)
        let standard = try parse(body.replacingOccurrences(of: "#EXTINF:-1 ", with: "#EXTINF:-1.0 "))
        #expect(result.channels == standard.channels)
        #expect(result.channels.count == 512)
        #expect(result.channels.first?.name == "Feed, 0")
        #expect(result.channels.last?.name == "Station's, 511")
        #expect(result.channels.last?.group == "Local, \"Live\"")
        #expect(result.channels.last?.guideID == "7")
        #expect(result.skipped == 0)
    }

    @Test func permissiveMetadataAndIncompleteRecordsKeepTheirOriginalScope() throws {
        let body = """
        #EXTM3U url-tvg='guide.xml'
        #EXTINF:-1 tvg-id = station group-title='Música, 東京' TVG-NAME = Fallback,
        first.m3u8
        #EXTINF:-1 tvg-id="broken,Unclosed
        skip.m3u8
        #EXTINF:0 tvg-name="No comma"
        second.m3u8
        #EXTINF:-1 tvg-name='Stale',
        #EXTGRP:Stale
        #EXTHTTP:unsupported
        #EXTINF:-1 tvg-id='',Third
        third.m3u8
        #EXTINF:0 tvg-name='',
        unnamed.m3u8
        #EXTINF:-1 tvg-id='fourth' group-title='',放送
        #EXTGRP:Group
        fourth.m3u8
        #EXTINF:-1,Hidden
        #EXTVLCOPT:unsupported
        skip.m3u8
        #EXTINF:-1,Final
        last.m3u8
        """
        let result = try parse(body, override: base)
        #expect(result.channels.map(\.name) == ["Fallback", "No comma", "Third", "放送", "Final"])
        #expect(result.channels.map(\.group) == ["Música, 東京", "Other", "Other", "Group", "Other"])
        #expect(result.channels.map(\.guideID) == ["station", "", "", "fourth", ""])
        #expect(result.guideURL == base)
        #expect(result.skipped == 3)
    }

    @Test func combiningMarkAfterCommaPreservesCharacterBoundaries() throws {
        let result = try parse("#EXTM3U\n#EXTINF:0 tvg-name='Fallback',\u{301}Label\nstream.m3u8")
        #expect(result.channels.map(\.name) == ["Fallback"])
    }

    @Test func invalidUTF8MissingHeadersAndMediaSegmentsAreRejected() {
        var invalid = Data("#EXTM3U\n#EXTINF:0,".utf8)
        invalid.append(0xff)
        #expect(throws: IPTVError.self) {
            try IPTVProvider.parseM3U(invalid, base: base, guideOverride: nil)
        }
        #expect(throws: IPTVError.self) { try parse("#EXTINF:-1,News\nnews.m3u8") }
        #expect(throws: IPTVError.self) { try parse("#EXTM3U\r#EXT-X-TARGETDURATION:6") }
    }

    @MainActor @Test func cancelledLoadDoesNotReturnACompletedLineup() async {
        let data = Data("#EXTM3U\n#EXTINF:-1,News\nnews.m3u8".utf8)
        let base = self.base
        // The child cannot start before cancellation because it shares the actor.
        let work = Task { @MainActor in
            try IPTVProvider.parseM3U(data, base: base, guideOverride: nil)
        }
        work.cancel()
        do {
            _ = try await work.value
            Issue.record("A cancelled playlist returned a lineup")
        } catch {
            #expect(error is CancellationError)
        }
    }
}
