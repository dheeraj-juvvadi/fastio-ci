import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import Fastio

@MainActor
final class PlayerControlsTests: XCTestCase {
    private func payload(session: Int, kind: String = "tracks") -> String {
        """
        {"session":\(session),"kind":"\(kind)","origin":[0.7,0.8,0.02,0.03],"right":0.95,"bottom":0.8,
         "subs":[{"id":"no","name":"Off","selected":false},{"id":"1","name":"English","selected":true},
                 {"id":"2","name":"French","selected":false},{"id":"3","name":"Telugu","selected":false},
                 {"id":"4","name":"Hindi","selected":false},{"id":"5","name":"Arabic","selected":false}],
         "audio":[{"id":"6","name":"English","selected":false},{"id":"7","name":"Telugu","selected":false},
                  {"id":"8","name":"Hindi","selected":false},{"id":"9","name":"French","selected":true}],
         "speeds":[{"id":"1","name":"1×","selected":true}],"secondaryID":"no","secondaryDelay":0,
         "secondaryPosition":0,"scale":1,"boxed":false,"delay":1.5,"audioDelay":0.1,"audioChannels":"5.1,stereo,mono"}
        """
    }

    func testMergedTabSurvivesRefreshAndSpeedWithoutChangingTracks() {
        let model = PlayerMenuModel(defaults: nil)
        var writes: [String] = []
        model.setProperty = { name, _ in writes.append(name) }
        model.receive(payload(session: 1))
        XCTAssertEqual(model.tab, .sub)
        XCTAssertTrue(model.rows.contains(.more(2)))
        XCTAssertTrue(model.rows.contains(.second("Off")))
        model.showAllTracks(true)
        XCTAssertTrue(model.rows.contains(.back("All subtitles")))
        model.switchTab(.audio)
        XCTAssertFalse(model.showsAllTracks)
        XCTAssertTrue(model.rows.contains(.more(1)))
        XCTAssertEqual(model.rows.firstIndex(where: \.selected), 2, "Playing track stays in the short list")
        model.showAllTracks(true)
        XCTAssertTrue(model.rows.contains(.back("All audio tracks")))
        model.receive(payload(session: 1))
        XCTAssertTrue(model.showsAllTracks)
        XCTAssertEqual(model.tab, .audio)
        model.receive("")
        model.receive(payload(session: 2, kind: "speed"))
        XCTAssertEqual(model.tab, .speed)
        model.receive(payload(session: 3))
        XCTAssertEqual(model.tab, .audio)
        XCTAssertFalse(model.showsAllTracks)
        model.switchTab(.sub)
        model.switchTab(.secondary)
        model.receive(payload(session: 4))
        XCTAssertEqual(model.tab, .sub)
        XCTAssertTrue(writes.isEmpty)
    }

    func testTrackChoiceKeepsLastUsedDistinctFromAutomaticSelection() throws {
        let model = PlayerMenuModel(defaults: nil)
        var writes: [[String]] = []
        model.setProperty = { writes.append([$0, $1]) }
        model.receive(payload(session: 1))
        model.switchTab(.audio)
        let pick = try XCTUnwrap(model.entries.first { $0.id == "8" })
        model.select(pick)
        XCTAssertEqual(writes, [["aid", "8"]])
        model.receive(payload(session: 2))
        XCTAssertEqual(model.tab, .audio)
        XCTAssertEqual(model.rows.first, .entry(pick, lastUsed: true))
        XCTAssertTrue(model.rows.contains(where: \.selected))
        model.select(.init(id: "999", name: "Unavailable", meta: nil, selected: false))
        XCTAssertEqual(writes.count, 1)
    }

    func testAudioTimingAndStereoAreIndependentAndInactiveAfterClose() {
        let model = PlayerMenuModel(defaults: nil)
        var writes: [[String]] = []
        model.setProperty = { writes.append([$0, $1]) }
        model.receive(payload(session: 1))
        model.switchTab(.audio)
        model.nudgeDelay(0.05)
        model.nudgeDelay(20)
        model.nudgeDelay(1)
        model.setStereoDownmix(true)
        model.setStereoDownmix(true)
        XCTAssertEqual(model.payload?.stereoDownmix, true)
        model.setStereoDownmix(false)
        XCTAssertEqual(model.payload?.delay, 1.5)
        XCTAssertEqual(model.payload?.secondaryDelay, 0)
        XCTAssertEqual(model.payload?.audioDelay, 5)
        XCTAssertEqual(writes, [["audio-delay", "0.150"], ["audio-delay", "5.000"],
                                ["audio-channels", "stereo,mono"], ["audio-channels", "5.1,stereo,mono"]])
        model.receive("")
        model.setStereoDownmix(true)
        model.nudgeDelay(-0.05)
        XCTAssertEqual(writes.count, 4)
    }
}

final class UpNextStillTests: XCTestCase {
    func testOnlyCurrentSessionCanAskForBoundedSixteenByNinePixels() throws {
        let session = UUID()
        let value = "264x148|\(session.uuidString)"
        let request = try XCTUnwrap(UpNextStill.Request(value, session: session))
        XCTAssertEqual(request.width, 264)
        XCTAssertEqual(request.height, 148)
        XCTAssertNil(UpNextStill.Request(value, session: UUID()))
        for size in ["0x148", "300x300", "1280x720", "160xx90", "160x90x2", "160x-90"] {
            XCTAssertNil(UpNextStill.Request("\(size)|\(session.uuidString)", session: session))
        }
    }

    @MainActor
    func testCachedImageProducesOnlySevenFieldsAndReleasesRoundedBitmap() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try XCTUnwrap(CGContext(data: nil, width: 64, height: 36, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        source.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        source.fill(CGRect(x: 0, y: 0, width: 64, height: 36))
        let png = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(source.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let http = URLSession(configuration: config)
        StubURLProtocol.install { _ in .init(body: png as Data) }
        defer { StubURLProtocol.uninstall(); http.invalidateAndCancel() }
        let pipeline = ImagePipeline(directory: directory, session: http)
        let url = try XCTUnwrap(URL(string: "https://image.tmdb.org/t/p/original/episode.png"))
        let session = UUID()
        let ask = "160x90|\(session.uuidString)"
        let size = try XCTUnwrap(UpNextStill.Request(ask, session: session))
        let absent = await UpNextStill.cachedImage(links: [url.absoluteString], size: size, pipeline: pipeline)
        XCTAssertNil(absent)
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
        // A prior Details load placed a provider-sized version on disk.
        let box = await pipeline.imageBox(for: url, targetSize: .init(width: 320, height: 180), scale: 1)
        XCTAssertNotNil(box)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        let fallback = await UpNextStill.cachedImage(links: ["https://fixture.invalid/missing", url.absoluteString],
                                                     size: size, pipeline: pipeline)
        XCTAssertNotNil(fallback)
        let episode = Video(id: "two", title: "Who Is Alive?", season: 2, episode: 3, thumbnail: url.absoluteString)
        let plan = NextEpisodePlan(videoID: "two", season: 2, episode: 3, title: "Severance", itemID: "series",
                                   mediaType: "series", playbackKey: "series:2:3", addonManifests: [], remainingVideos: [episode])
        let card = UpNextStill.Card()
        let metadata = plan.oscPayload(duration: 2400, preferences: .init(), session: session)
        XCTAssertEqual(card.payload(metadata), metadata)
        let ready = expectation(description: "Cached artwork is ready")
        card.request(ask, session: session, plan: plan, pipeline: pipeline) { ready.fulfill() }
        await fulfillment(of: [ready], timeout: 3)
        XCTAssertEqual(StubURLProtocol.requests.count, 1, "The player must not start a second fetch")
        let fields = card.payload(metadata).components(separatedBy: "\n")
        XCTAssertEqual(fields.count, 7)
        XCTAssertEqual(Array(fields.suffix(2)), ["160", "90"])
        XCTAssertTrue(card.payload("").isEmpty)
        let path = try XCTUnwrap(fields.dropFirst(4).first)
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        XCTAssertEqual(bytes.count, 160 * 90 * 4)
        let centre = (45 * 160 + 80) * 4
        XCTAssertLessThan(bytes[centre], 16)
        XCTAssertGreaterThan(bytes[centre + 2], 240)
        XCTAssertEqual(bytes[centre + 3], 255)
        XCTAssertEqual(bytes[3], 0, "Rounded top left")
        XCTAssertEqual(bytes.last, 0, "Rounded bottom right")
        card.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(card.payload(metadata), metadata)
    }
}
