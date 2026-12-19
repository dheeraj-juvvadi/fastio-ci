import FastioRecs
import Foundation
import Testing
@testable import Fastio

enum MusicExportFixture {
    static let declaration = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
    static let doctype = "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">"

    static func song(_ id: Int, plays: Int = 7, extra: String = "") -> String {
        """
        <key>\(id)</key><dict>
            <key>Track ID</key><integer>\(id)</integer>
            <key>Artist</key><string>Artist \(id)</string>
            <key>Play Count</key><integer>\(plays)</integer>
            \(extra)
        </dict>
        """
    }

    static func library(_ rows: String, header: String = "", extra: String = "") -> Data {
        Data("""
        \(header)
        <plist version="1.0"><dict>
            <key>Tracks</key><dict>\(rows)</dict>
            \(extra)
        </dict></plist>
        """.utf8)
    }

    static func preview(_ id: Int = 1) throws -> MusicExportPreview {
        try MusicExportXML.decode(library(song(id)))
    }
}

struct MusicExportXMLTests {
    private typealias Fixture = MusicExportFixture
    private typealias Problem = MusicExportIssue

    @Test(arguments: ["Apple", "Apple Computer"])
    func standardAppleHeadersAndUnicodeCredits(_ publisher: String) throws {
        let type = Fixture.doctype.replacingOccurrences(of: "-//Apple//", with: "-//\(publisher)//")
        let row = Fixture.song(19, plays: 31, extra: """
            <key>Name</key><string>Private title</string>
            <key>Album Artist</key><string>Various artists</string>
            <key>Composer</key><string>  A &amp; B &#x266A;  </string>
            <key>Album</key><string>மழை (Original Soundtrack)</string>
            <key>Play Date UTC</key><date>2026-03-01T13:00:00Z</date>
            <key>Release Date</key><date>2026-02-28T00:00:00Z</date>
            <key>Location</key><string>file://localhost/Users/Fixture/private.m4a</string>
            <key>Comments</key><string>Never retain this</string>
            <key>Persistent ID</key><string>8F38A912</string>
            """)
        let bytes = Fixture.library(row, header: "\u{FEFF}" + Fixture.declaration + "\r\n" + type, extra: """
            <key>Music Folder</key><string>file:///Users/Fixture/Music</string>
            <key>Playlists</key><array><dict>
                <key>Playlist Items</key><array><dict><key>Track ID</key><integer>19</integer></dict></array>
                <key>Tracks</key><dict>\(Fixture.song(58, plays: 999))</dict>
                <key>Location</key><string>https://example.invalid/playlist</string>
            </dict></array>
            """)
        let preview = try MusicExportXML.decode(bytes)
        let played = try Date.ISO8601FormatStyle().parse("2026-03-01T13:00:00Z")
        let released = try Date.ISO8601FormatStyle().parse("2026-02-28T00:00:00Z")
        #expect(preview.eligible == 1)
        #expect(preview.signals == [MusicSignal(artist: "A & B ♪", album: "மழை (Original Soundtrack)",
                                               plays: 31, lastPlayed: played, albumRelease: released)])
        let serialized = String(decoding: try JSONEncoder().encode(preview.signals), as: UTF8.self)
        for fragment in ["Private title", "Never retain", "8F38A912", "Fixture", "example.invalid", "Artist 58"] {
            #expect(!serialized.contains(fragment))
        }
    }

    @Test func nativePropertyListAndMissingOptionalFields() throws {
        let rows: [String: [String: Any]] = [
            "17": ["Artist": "AC/DC", "Play Count": 9, "Play Date": 3_820_000_000],
            "41": ["Album Artist": "山田", "Album": "Film", "Release Date": Date(timeIntervalSince1970: 1_700_000_000)],
            "48": ["Artist": "No plays", "Play Count": 0],
            "57": ["Play Count": 99],
            "61": ["Artist": "Empty", "Release Date": Date(timeIntervalSince1970: 1_700_000_000)]
        ]
        let bytes = try PropertyListSerialization.data(fromPropertyList: ["Tracks": rows], format: .xml, options: 0)
        let result = try MusicExportXML.decode(bytes)
        #expect(result.signals == [
            MusicSignal(artist: "AC/DC", plays: 9),
            MusicSignal(artist: "山田", album: "Film", plays: 0, albumRelease: Date(timeIntervalSince1970: 1_700_000_000))
        ])
        #expect(result.eligible == 2)
    }

    @Test func respectsTheCapAcrossTheWholeFileAndSortsTies() throws {
        let rows = (1...225).map { Fixture.song($0, plays: $0) }.joined()
        let more = Fixture.song(226, plays: 225, extra: "<key>Play Date UTC</key><date>2026-01-09T00:00:00Z</date>")
            + Fixture.song(227, plays: 225, extra: "<key>Play Date UTC</key><date>2026-01-10T00:00:00Z</date>")
            + Fixture.song(228, plays: 225)
        let result = try MusicExportXML.decode(Fixture.library(rows + more))
        #expect(result.eligible == 228)
        #expect(result.signals.count == 200)
        #expect(result.signals.prefix(4).map(\.artist) == ["Artist 227", "Artist 226", "Artist 225", "Artist 228"])
        #expect(result.signals.last?.plays == 29)
    }

    @Test func nonMusicAndStreamRecordsCannotContribute() throws {
        let rows = ["Movie", "Has Video", "TV Show", "Music Video", "Podcast", "Voice Memo", "Disabled", "Audiobook"]
            .enumerated().map { index, flag in Fixture.song(index + 1, extra: "<key>\(flag)</key><true/>") }.joined()
            + Fixture.song(20, extra: "<key>Track Type</key><string>URL</string>")
        #expect(throws: Problem.empty) { try MusicExportXML.decode(Fixture.library(rows)) }
        let ordinary = Fixture.song(27, extra: "<key>Podcast</key><false/><key>Track Type</key><string>File</string>")
        let preview = try MusicExportXML.decode(Fixture.library(rows + ordinary))
        #expect(preview.signals == [MusicSignal(artist: "Artist 27", plays: 7)])
    }

    @Test(arguments: [
        "<!DOCTYPE plist SYSTEM \"https://example.invalid/not-a-plist.dtd\">",
        "<!DOCTYPE plist [<!ENTITY secret SYSTEM \"file:///never-open.xml\">]>",
        "<!DOCTYPE plist [<!ENTITY local \"not allowed\">]>",
        "<?xml version=\"1.0\" encoding=\"UTF-16\"?>",
        "<?xml-stylesheet href=\"https://example.invalid/sheet\"?>"
    ])
    func rejectsCustomPrologues(_ header: String) {
        let bytes = Fixture.library(Fixture.song(1), header: header)
        #expect(throws: Problem.invalid) { try MusicExportXML.decode(bytes) }
    }

    @Test(arguments: [
        "<key>Play Count</key><integer>18</integer>",
        "<key>Track ID</key><integer>1</integer>",
        "<key>Artist</key><string>Duplicate</string>",
        "<key>Album</key><array/>",
        "<key>Podcast</key><integer>1</integer>",
        "<key>Album</key><string>file:///Users/person/private.m4a</string>",
        "<key>Composer</key><string>/Users/person/private.m4a</string>",
        "<key>Album</key><string>Copy /Volumes/Disk/source.m4a</string>",
        "<key>Composer</key><string>https://example.invalid/music</string>",
        "<key>Release Date</key><date>2026-02-31T00:00:00Z</date>",
        "<key>Play Date UTC</key><string>2026-01-01T00:00:00Z</string>",
        "<key>Album</key><string>Bad&#10;label</string>",
        "<key>Comments</key><string><![CDATA[hidden]]></string>",
        "<key>Comments</key><string>&undefined;</string>",
        "<key>Ignored</key><xi:include xmlns:xi=\"http://www.w3.org/2001/XInclude\" href=\"file:///never.xml\"/>",
        "<key>Name</key>"
    ])
    func rejectsAmbiguousOrInvalidMetadataEvenAfterAGoodSong(_ field: String) {
        let bytes = Fixture.library(Fixture.song(2) + Fixture.song(3, extra: field))
        #expect(throws: Problem.invalid) { try MusicExportXML.decode(bytes) }
    }

    @Test func validatesRootIDsCountsAndEntireDocument() {
        let song = Fixture.song(1)
        let invalid = [
            Data("bplist00".utf8),
            Data("<plist version=\"1.0\"><dict><key>Playlists</key><array/></dict></plist>".utf8),
            Fixture.library(song + song),
            Fixture.library(song, extra: "<key>Tracks</key><dict/>"),
            Fixture.library("<key>title</key><dict/>"),
            Fixture.library("<key>2</key><dict><key>Track ID</key><integer>1</integer></dict>"),
            Fixture.library(Fixture.song(1, plays: -1)),
            Fixture.library(Fixture.song(1, plays: Int.max)),
            Fixture.library(song.replacingOccurrences(of: "<integer>7</integer>", with: "<string>7</string>")),
            Fixture.library(song) + Data("<dict/>".utf8),
            Fixture.library(song).dropLast(3),
            Fixture.library(song) + Data([0])
        ]
        for raw in invalid { #expect(throws: Problem.invalid) { try MusicExportXML.decode(raw) } }
        #expect(throws: Problem.empty) { try MusicExportXML.decode(Fixture.library("")) }
    }

    @Test func boundsStructureAndRetainedText() {
        let deep = "<key>Playlists</key>" + String(repeating: "<array>", count: 15)
            + String(repeating: "</array>", count: 15)
        let huge = Fixture.song(1, extra: "<key>Album</key><string>" + String(repeating: "x", count: 1_025) + "</string>")
        let wide = (1...260).map { "<key>Field \($0)</key><string/>" }.joined()
        for bytes in [Fixture.library("", extra: deep), Fixture.library(huge), Fixture.library(Fixture.song(1, extra: wide))] {
            #expect(throws: Problem.tooLarge) { try MusicExportXML.decode(bytes) }
        }
    }
}
