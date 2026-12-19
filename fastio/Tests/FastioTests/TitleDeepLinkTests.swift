import XCTest
@testable import Fastio

final class TitleDeepLinkTests: XCTestCase {
    func testPasteAcceptsOnlyAFullInvitationOrRoomCode() {
        XCTAssertEqual(PartyCode.pastedInvitation("  https://nuvio.tv/party/abc234\n"), "ABC234")
        XCTAssertTrue(PartyCode.valid("abc-234"))
        XCTAssertNil(PartyCode.pastedInvitation("https://x"))
        XCTAssertFalse(PartyCode.valid("https://x"))
        XCTAssertFalse(PartyCode.valid("ABC/234"))
    }

    func testUtilityLinksOpenOnlyKnownDestinations() throws {
        XCTAssertEqual(UtilityDeepLink(try XCTUnwrap(URL(string: "nuvio://downloads"))), .downloads)
        for url in ["fastio://party/abc234", "nuvio://party?code=ABC234", "https://nuvio.tv/party/ABC234"] {
            XCTAssertEqual(UtilityDeepLink(try XCTUnwrap(URL(string: url))), .party("ABC234"))
        }
        let transport = try XCTUnwrap(URL(string: "https://addon.example/config/manifest.json?lang=en"))
        for scheme in ["fastio", "nuvio", "stremio"] {
            XCTAssertEqual(UtilityDeepLink(try XCTUnwrap(URL(string: "\(scheme)://addon.example/config/manifest.json?lang=en"))), .addon(transport))
        }
        for url in ["stremio://party/ABC234", "nuvio://party/ABC234/extra", "fastio://party?code=ABC234&code=DEF567",
                    "fastio://party/000000", "nuvio://downloads/extra", "https://evil.invalid/party/ABC234", "https://nuvio.tv/party/ABC234/extra", "https://nuvio.tv/party/ABC234?code=DEF567"] {
            XCTAssertNil(UtilityDeepLink(try XCTUnwrap(URL(string: url))))
        }
    }

    func testNuvioMetadataURLsAndNativeAliases() throws {
        let cases: [(String, MediaType, String)] = [
            ("nuvio://meta?type=series&id=tt0944947", .series, "tt0944947"),
            ("nuvio://series/tt0944947", .series, "tt0944947"),
            ("nuvio://imdb/series/tt0944947", .series, "tt0944947"),
            ("nuvio://tmdb/tv/1399", .series, "tmdb:1399"),
            ("fastio://meta?mediaType=film&tmdbId=157336", .movie, "tmdb:157336"),
            ("fastio://meta?media_type=movies&imdb_id=imdb%3Att0816692", .movie, "tt0816692"),
            ("fastio://tmdb/1399?type=tv", .series, "tmdb:1399"),
            ("FASTIO://watch/show/kitsu%3A123", .series, "kitsu:123"),
            ("nuvio://detail/films/imdb%3Att0816692", .movie, "tt0816692")
        ]
        for (address, type, id) in cases {
            let link = try XCTUnwrap(TitleDeepLink(try XCTUnwrap(URL(string: address))), address)
            XCTAssertEqual(link.type, type)
            XCTAssertEqual(link.contentID, id)
        }
    }

    func testRejectsUnrelatedAmbiguousAndMalformedLinks() throws {
        for address in [
            "stremio://detail/series/tt0944947", "https://nuvio.tv/movie/tt0816692",
            "nuvio://auth/trakt?code=fixture", "fastio://meta?id=foo", "fastio://movie/",
            "fastio://meta?type=movie&id=a&id=b", "fastio://meta?type=movie&id=a&tmdb=b",
            "fastio://tmdb/movie/garbage", "fastio://tmdb/movie/0", "fastio://imdb/movie/tt",
            "fastio://user@movie/tt0816692", "fastio://movie/..", "fastio://movie/a%2Fb",
            "fastio://movie/id%0AInjected", "fastio://detail/series/id/extra"
        ] {
            XCTAssertNil(TitleDeepLink(try XCTUnwrap(URL(string: address))), address)
        }
    }

    func testColdLaunchAndForegroundUseSameWindowInbox() throws {
        var inbox = TitleLinkInbox()
        let first = try XCTUnwrap(URL(string: "fastio://movie/tt0816692"))
        let second = try XCTUnwrap(URL(string: "nuvio://series/tt0944947"))
        let profile = UUID()
        inbox.receive(first, profile: nil)
        XCTAssertNil(inbox.presented)
        inbox.profileChanged(to: profile)
        XCTAssertEqual(inbox.presented, TitleDeepLink(first))
        XCTAssertNil(inbox.pending)
        inbox.receive(second, profile: profile)
        XCTAssertEqual(inbox.presented, TitleDeepLink(second))
        inbox.receive(try XCTUnwrap(URL(string: "fastio://unknown")), profile: profile)
        XCTAssertEqual(inbox.presented, TitleDeepLink(second))
        inbox.profileChanged(to: UUID())
        XCTAssertNil(inbox.presented)
    }
}
