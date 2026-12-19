import Foundation
import Testing
@testable import Fastio

/// These integration checks need the per-profile storage and search hooks.
/// Everything stays in memory, including malformed and legacy documents.
struct TheaterSettingsTests {
    @Test func defaultAndMalformedSettingsStayOff() throws {
        #expect(!PlaybackSettings().theaterMode)
        for json in ["{}", #"{"theaterMode":null}"#, #"{"theaterMode":"true"}"#,
                     #"{"theaterMode":1}"#, #"{"theaterMode":[]}"#] {
            let decoded = try JSONDecoder().decode(PlaybackSettings.self, from: Data(json.utf8))
            #expect(!decoded.theaterMode)
        }
    }

    @Test func persistsOnlyForTheProfileThatOptedIn() throws {
        var enabled = ProfileData()
        enabled.playback.theaterMode = true
        let data = try JSONEncoder().encode(["first": enabled, "second": ProfileData()])
        let restored = try JSONDecoder().decode([String: ProfileData].self, from: data)
        #expect(restored["first"]?.playback.theaterMode == true)
        #expect(restored["second"]?.playback.theaterMode == false)
    }

    @Test func searchTargetsOnePlaybackRow() throws {
        let rows = SettingsSearchIndex.entries.filter { $0.id == TheaterSetting.searchEntry.id }
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        #expect(row.route == .playback)
        #expect(row.targetTitle == TheaterSetting.title)
        #expect(row.subtitle == TheaterSetting.detail)
    }
}
