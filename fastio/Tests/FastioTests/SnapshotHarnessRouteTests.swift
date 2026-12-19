import Foundation
import Testing
@testable import Fastio

/// Offline checks for the snapshot routes and capture guards. No window,
/// capture, network or profile data is involved.
struct SnapshotHarnessRouteTests {
    @Test func galleryCanBeComparedWithClassicInTheSameRun() throws {
        let names = ["home", "home-gallery", "home-scrolled", "home-gallery-scrolled", "settings-home-gallery"]
        let parsed = try configuration(names.joined(separator: ","))
        #expect(parsed.names == names)
        for name in names {
            #expect(SnapshotHarness.Configuration.captureSize(for: name, requested: parsed.size) == parsed.size)
        }
    }

    @Test func offlineSetupPickerAndConnectionStatesAreReachable() throws {
        let names = ["onboard-1", "onboard-2", "onboard-3", "onboard-4", "profiles-pin",
                     "profiles-compact", "profiles-short", "profiles-six", "settings-connection",
                     "settings-connection-empty", "settings-connection-measuring", "settings-connection-offline",
                     "settings-integrations-letterboxd", "settings-integrations-moctale",
                     "stats-taste", "stats-wrapped", "stats-taste-empty",
                     "cloud", "cloud-active", "cloud-doctor", "cloud-tidy", "cloud-send", "cloud-empty"]
        let parsed = try configuration(names.joined(separator: ","))
        #expect(parsed.names == names)
        let narrow = SnapshotHarness.Configuration.captureSize(for: "profiles-compact", requested: parsed.size)
        #expect(narrow == CGSize(width: 390, height: 844))
        #expect(Set(SnapshotHarness.Configuration.allowed).count == SnapshotHarness.Configuration.allowed.count)
    }

    private func configuration(_ only: String) throws -> SnapshotHarness.Configuration {
        try SnapshotHarness.Configuration(arguments: [
            "fastio", "--fastio-snapshots", "/nonexistent/fastio-snapshot-test", "--fastio-snapshot-only", only
        ])
    }

    @Test func `every Live TV fixture state is a snapshot route`() {
        for state in LiveTVPreviewFixture.State.allCases {
            #expect(SnapshotHarness.Configuration.allowed.contains(state.rawValue))
        }
        #expect(SnapshotHarness.Configuration.allowed.contains("live-tv-error"))
        #expect(SnapshotHarness.Configuration.allowed.contains("live-tv-guide-error"))
        #expect(SnapshotHarness.Configuration.allowed.contains("settings-overview"))
    }

    @Test func `Live TV routes are accepted by --fastio-snapshot-only`() throws {
        let parsed = try configuration("live-tv,live-tv-narrow,live-tv-error,live-tv-guide-error,settings-overview")
        #expect(parsed.names == ["live-tv", "live-tv-narrow", "live-tv-error", "live-tv-guide-error", "settings-overview"])
        #expect(throws: SnapshotHarness.Failure.self) { try configuration("live-tv-unknown") }
    }

    @Test func confirmationSheetsAreCapturableOffline() throws {
        let routes = try configuration("cloud-pixeldrain,music-export")
        #expect(routes.names == ["cloud-pixeldrain", "music-export"])
    }

    @Test func `only the narrow route changes the window size`() {
        let requested = CGSize(width: 1440, height: 900)
        #expect(SnapshotHarness.Configuration.captureSize(for: "live-tv-narrow", requested: requested)
                == CGSize(width: 760, height: 900))
        for name in ["live-tv", "home", "details-movie", "settings-overview"] {
            #expect(SnapshotHarness.Configuration.captureSize(for: name, requested: requested) == requested)
        }
    }

    @Test func `transparent pixels are counted from the alpha byte`() {
        // 4 x 2 RGBA: the right half is fully transparent, one left pixel is nearly so.
        var pixels = [UInt8](repeating: 255, count: 4 * 2 * 4)
        for y in 0..<2 { for x in 2..<4 { pixels[(y * 4 + x) * 4 + 3] = 0 } }
        pixels[3] = 7
        let fraction = pixels.withUnsafeBufferPointer {
            SnapshotHarness.Coverage.transparentFraction(bytes: $0.baseAddress!, width: 4, height: 2,
                                                         bytesPerRow: 16, alphaOffset: 3, stride: 1)
        }
        #expect(fraction == 5.0 / 8.0)
        #expect(fraction > SnapshotHarness.Coverage.tolerance)
    }

    @MainActor @Test func `guide-error playlist parses to the fixture lineup`() throws {
        let lineup = try IPTVProvider.parseM3U(Data(SnapshotLiveTVFailure.playlist().utf8),
                                               base: URL(string: "https://livetv.preview.invalid/lineup.m3u")!,
                                               guideOverride: nil)
        let fixture = LiveTVPreviewFixture.channels
        #expect(lineup.skipped == 0)
        #expect(lineup.channels.map(\.name) == fixture.map(\.name))
        #expect(lineup.channels.map(\.group) == fixture.map(\.group))
        #expect(lineup.channels.map(\.url) == fixture.map(\.url))
        #expect(lineup.guideURL == nil)
    }
}
