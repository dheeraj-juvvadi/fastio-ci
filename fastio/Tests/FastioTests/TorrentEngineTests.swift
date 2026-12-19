import Foundation
import XCTest
@testable import Fastio

final class TorrentEngineTests: XCTestCase {
    func testMagnetOnlyForTorrentSourcesAndValidTrackerURLs() throws {
        let hash = String(repeating: "a", count: 40)
        let tracker = "udp://tracker.example.invalid:6881/announce"
        let magnet = try TorrentSource.magnet(hash: hash, trackers: ["tracker:" + tracker, tracker, "dht:" + hash, "file:///tmp/test"])
        XCTAssertEqual(TorrentSource.identity(Stream(url: magnet))?.0, hash)
        XCTAssertEqual(TorrentSource.identity(Stream(url: magnet))?.1, [tracker])
        XCTAssertNil(TorrentSource.identity(Stream(url: "https://cdn.invalid/video", infoHash: hash)))
        XCTAssertEqual(TorrentSource.identity(Stream(infoHash: hash))?.0, hash)
        XCTAssertThrowsError(try TorrentSource.magnet(hash: "unsafe&tr=file:///private", trackers: []))
    }

    func testLegacyProfileStartsWithNetworkingOff() throws {
        let settings = try JSONDecoder().decode(PlaybackSettings.self, from: Data("{}".utf8))
        XCTAssertFalse(settings.torrent.enabled)
        XCTAssertFalse(settings.torrent.upload)
        XCTAssertEqual(settings.torrent.profile, .balanced)
        XCTAssertEqual(settings.torrent.cache, .two)
        var changed = settings
        changed.torrent.enabled = true
        changed.torrent.cache = .five
        XCTAssertEqual(try JSONDecoder().decode(PlaybackSettings.self, from: JSONEncoder().encode(changed)).torrent, changed.torrent)
    }

    func testClearOnlyOwnProfileCacheWhileIdle() async throws {
        let old = StoreLocation.overrideDirectory
        let testRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        StoreLocation.overrideDirectory = testRoot
        defer {
            StoreLocation.overrideDirectory = old
            try? FileManager.default.removeItem(at: testRoot)
        }
        let mine = UUID(), other = UUID()
        for profile in [mine, other] {
            let root = TorrentEngine.cacheRoot(profile: profile)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data([1]).write(to: root.appendingPathComponent("piece"))
        }
        try await TorrentEngine().clearCache(profile: mine)
        XCTAssertFalse(FileManager.default.fileExists(atPath: TorrentEngine.cacheRoot(profile: mine).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: TorrentEngine.cacheRoot(profile: other).appendingPathComponent("piece").path))
    }

    func testLocalSeedStreamsSelectedFileAndStops() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["FASTIO_P2P_LOOPBACK_FIXTURE"] else {
            throw XCTSkip("Run fastio/scripts/tests/p2p_loopback.py to launch the loopback-only peer and isolated engine.")
        }
        let folder = URL(fileURLWithPath: dir)
        let metadata = try Data(contentsOf: folder.appendingPathComponent("fixture.torrent"))
        let bytes = try Data(contentsOf: folder.appendingPathComponent("movie.mp4"))
        let hash = try String(contentsOf: folder.appendingPathComponent("infohash"), encoding: .utf8)
        let tracker = try String(contentsOf: folder.appendingPathComponent("tracker"), encoding: .utf8)
        var options = TorrentPreferences()
        options.enabled = true
        let runtime = TorrentEngine()
        for (index, source) in [TorrentSource.data(metadata), .magnet(try TorrentSource.magnet(hash: hash, trackers: [tracker]))].enumerated() {
            let token = UUID()
            let prepared = try await runtime.prepare(token: token, source: source, fileIndex: 0, filename: "movie.mp4",
                options: options, root: folder.appendingPathComponent("cache-\(index)"))
            do {
                XCTAssertEqual(prepared.fileIndex, 1, "filename should repair a stale addon file index")
                XCTAssertEqual(prepared.size, UInt64(bytes.count))
                var range = URLRequest(url: prepared.url, timeoutInterval: 12)
                range.setValue("bytes=123-4122", forHTTPHeaderField: "Range")
                let (payload, response) = try await URLSession.shared.data(for: range)
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
                XCTAssertEqual(payload, bytes.subdata(in: 123..<4123))
                let stats = await runtime.status(token: token)
                XCTAssertNotNil(stats)
                do {
                    try await runtime.clearCache(profile: UUID())
                    XCTFail("Clearing an active cache should fail")
                } catch TorrentPlaybackError.active {}
                let decode = Process()
                decode.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/mpv")
                decode.arguments = ["--no-config","--terminal=no","--vo=null","--ao=null","--hwdec=no","--frames=1", prepared.url.absoluteString]
                try decode.run()
                decode.waitUntilExit()
                XCTAssertEqual(decode.terminationStatus, 0)
            } catch {
                await runtime.close(token: token)
                throw error
            }
            await runtime.close(token: token)
            let after = await runtime.status(token: token)
            XCTAssertNil(after)
            do {
                let (_, response) = try await URLSession.shared.data(for: URLRequest(url: prepared.url, timeoutInterval: 2))
                XCTAssertGreaterThanOrEqual((response as? HTTPURLResponse)?.statusCode ?? 0, 400, "Closed stream still accepted reads")
            } catch let error as URLError {
                XCTAssertNotEqual(error.code, .timedOut, "A torn-down server must release its socket")
            }
        }
    }
}
