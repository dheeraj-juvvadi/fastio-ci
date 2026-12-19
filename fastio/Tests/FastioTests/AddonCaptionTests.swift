import XCTest
@testable import Fastio

final class AddonCaptionTests: XCTestCase {
    func testSidecarRowsCannotDiscardAPlayableSource() throws {
        let json = #"{"url":"https://video.invalid/media","subtitles":[null,{"lang":"en","url":"file:///secret"},{"lang":"fr","url":"https://sub.invalid/fr.srt"}]}"#
        let stream = try JSONDecoder().decode(Stream.self, from: Data(json.utf8))
        XCTAssertEqual(stream.url, "https://video.invalid/media")
        XCTAssertEqual(stream.subtitles?.map(\.lang), ["fr"])
    }

    func testScopedCapabilityAndExactEpisodeRequest() throws {
        let manifest = AddonManifest(id: "test", name: "Test", types: ["movie", "series"],
            resources: [.init(name: "subtitles", types: ["series"], idPrefixes: ["custom:"])], idPrefixes: ["tt"])
        XCTAssertTrue(manifest.supports(resource: "subtitles", type: "series", id: "custom:episode"))
        XCTAssertFalse(manifest.supports(resource: "subtitles", type: "movie", id: "tt1"))
        let client = try XCTUnwrap(AddonClient(urlString: "https://captions.invalid/setup/manifest.json?q=a"))
        let url = AddonCaptionRequest(type: "series", videoID: "custom:1/2", videoHash: "001122334455aabb",
                                     videoSize: 42, filename: "folder/S1 & S2.mkv").resourceURL(client)
        XCTAssertEqual(url?.absoluteString, "https://captions.invalid/setup/subtitles/series/custom:1%2F2/videoHash=001122334455aabb&videoSize=42&filename=S1%20%26%20S2.mkv.json?q=a")
    }

    func testRepeatedSelectionsReadEachFileOnlyOnceAndDiscardInvalidData() async throws {
        actor Counter {
            var reads = 0
            func read(_ url: URL) -> Data {
                reads += 1
                return Data((url.lastPathComponent == "bad" ? "<html>invalid" :
                    "1\n00:00:01,000 --> 00:00:03,000\nCaption\n").utf8)
            }
        }
        let counter = Counter()
        let files = CaptionFiles(read: { await counter.read($0) })
        let url = URL(string: "https://captions.invalid/en")!
        let first = try await files.file(for: url)
        _ = try await files.file(for: url.appendingPathComponent("fr"))
        let repeated = try await files.file(for: url)
        let count = await counter.reads
        XCTAssertEqual(count, 2)
        XCTAssertEqual(first, repeated)
        XCTAssertEqual(first.pathExtension, "srt")
        do { _ = try await files.file(for: url.appendingPathComponent("bad")); XCTFail() }
        catch { XCTAssertTrue(error is SubtitleSyncError) }
    }

    @MainActor func testSlowSubtitleChoiceCannotReplaceALaterSelection() async throws {
        let first = URL(string: "https://captions.invalid/slow")!
        let next = URL(string: "https://captions.invalid/next")!
        actor Reader {
            var slow: CheckedContinuation<Void, Never>?
            func read(_ url: URL) async -> Data {
                if url.lastPathComponent == "slow" { await withCheckedContinuation { slow = $0 } }
                return Data("1\n00:00:01,000 --> 00:00:03,000\nCaption\n".utf8)
            }
            func release() { slow?.resume(); slow = nil }
        }
        let reader = Reader()
        var identity = PlaybackIdentity(itemID: "fixture", mediaType: .movie, title: "Fixture", resumeSeconds: 0)
        identity.sourceCaptions = [AddonCaption(id: nil, lang: "en", url: first.absoluteString),
                                   AddonCaption(id: nil, lang: "fr", url: next.absoluteString)]
        let choices = PlayerCaptionChoices(identity: identity, settings: Settings.shared,
            files: CaptionFiles(read: { await reader.read($0) }))
        var installed: [String] = []
        let chosen = expectation(description: "new selection installed")
        choices.install = { _, _, lang in installed.append(lang); chosen.fulfill() }
        XCTAssertTrue(choices.handle("caption-0"))
        while await reader.slow == nil { await Task.yield() }
        XCTAssertTrue(choices.handle("caption-1"))
        await fulfillment(of: [chosen], timeout: 3)
        await reader.release()
        XCTAssertEqual(installed, ["fr"])
    }

    func testSeasonPackCaptionsMatchTheChosenCutAndSkipExtras() {
        let files = [
            DebridFile(id: 1, name: "Season/E01.mkv"), DebridFile(id: 2, name: "Season/E01.Extended.mkv"),
            DebridFile(id: 3, name: "Season/E02.mkv"), DebridFile(id: 4, name: "Season/Subs/E01.fr.srt"),
            DebridFile(id: 5, name: "Season/E01.Extended.en.srt"), DebridFile(id: 6, name: "Season/en.srt"),
            DebridFile(id: 7, name: "Season/E02.srt"), DebridFile(id: 8, name: "Season/E01.en.srt", sizeBytes: 10_000_000)]
        let source = CloudCaptionSource(torrentID: "11", videoID: 1, account: "test", knownFiles: files)
        XCTAssertEqual(source.matchingFiles(files).map(\.id), [4])
    }

    @MainActor func testBatchEnqueueIsIdempotentAndPreservesProviderFileIDs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = DownloadManager(mintOverride: { _, _ in throw CancellationError() },
            rootURL: root, file: root.appendingPathComponent("queue.json"))
        let pack = DebridTorrent(id: "44", name: "Season one", hash: String(repeating: "a", count: 40),
            status: .completed, files: [.init(id: 10, name: "season/one.mp4"), .init(id: 7, name: "season/two.mkv"),
                .init(id: 2, name: "sample/clip.mp4"), .init(id: 3, name: "one.srt"), .init(id: 7, name: "duplicate.mkv")])
        let account = try XCTUnwrap(DownloadItem.identity(for: "fixture-account"))
        XCTAssertEqual(manager.enqueueCloudFiles(pack, selectedIDs: [2, 3, 7, 10], account: account), 2)
        XCTAssertEqual(manager.enqueueCloudFiles(pack, selectedIDs: [7, 10], account: account), 0)
        XCTAssertEqual(manager.items.map(\.fileID), [10, 7])
        XCTAssertEqual(manager.items.map(\.fileName), ["one.mp4", "two.mkv"])
        let disk = DownloadManager.readItems(from: root.appendingPathComponent("queue.json"))
        XCTAssertEqual(disk.map(\.cloudAccount), [account, account])
        XCTAssertTrue(disk.allSatisfy { $0.sourceURL.isEmpty })
        manager.items.forEach { manager.pause($0.id) }
    }
}
