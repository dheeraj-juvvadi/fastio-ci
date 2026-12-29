import AppKit
import AVFoundation
import Foundation
import SwiftUI
import Testing
@testable import Fastio

/// Intercepts every request made by the test session. No global protocol,
/// provider account, network service or running player is required.
private final class LibraryDownloadFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        var status = 200
        var headers = [String: String]()
        var body = Data()
        switch url.lastPathComponent {
        case "channels.m3u":
            body = Data("""
            #EXTM3U
            #EXTINF:-1 tvg-id="news" group-title="News",Fixture News
            news.m3u8
            """.utf8)
        case "programmes.xml":
            // Deliberately spans the entire fixture period. The store's
            // read horizon must expire even an implausibly long listing.
            body = Data("""
            <tv>
              <programme channel="news" start="200001010000" stop="209901010000"><title>Fixture</title></programme>
            </tv>
            """.utf8)
        case "offline":
            status = 503
        case "done", "changed":
            status = 416
            headers["Content-Range"] = "bytes */4"
            headers["ETag"] = url.lastPathComponent == "done" ? "\"v1\"" : "\"v2\""
        case "malformed", "encoded", "resume":
            guard request.value(forHTTPHeaderField: "Range") == "bytes=4-",
                  request.value(forHTTPHeaderField: "If-Range") == "\"v1\"" else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            status = 206
            headers["Content-Range"] = url.lastPathComponent == "malformed" ? "bytes 4-7//8" : "bytes 4-7/8"
            if url.lastPathComponent == "encoded" { headers["Content-Encoding"] = "gzip" }
            headers["ETag"] = "\"v1\""
            body = Data("TAIL".utf8)
        case "striped":
            let bytes = Array("ABCDEFGHIJKLMNOPQ".utf8)
            headers["ETag"] = "\"striped\""
            if request.httpMethod == "HEAD" {
                headers["Accept-Ranges"] = "bytes"
                headers["Content-Length"] = String(bytes.count)
            } else {
                // The first three ranges are already complete. The last
                // partial is two bytes long, so only 14 through 16 remain.
                guard request.value(forHTTPHeaderField: "Range") == "bytes=14-16",
                      request.value(forHTTPHeaderField: "If-Range") == "\"striped\"" else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                    return
                }
                status = 206
                headers["Content-Range"] = "bytes 14-16/17"
                body = Data(bytes[14...])
            }
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        if headers["Content-Length"] == nil { headers["Content-Length"] = String(body.count) }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.serialized) @MainActor
struct LibraryLiveTVDownloadsTests {
    private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    private var configuration: URLSessionConfiguration {
        let value = URLSessionConfiguration.ephemeral
        value.protocolClasses = [LibraryDownloadFixtureProtocol.self]
        value.urlCache = nil
        return value
    }

    private func directory() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func channel(_ id: String, name: String? = nil, address: String = "current") -> IPTVChannel {
        IPTVChannel(id: id, name: name ?? id, group: "Group", guideID: id,
                    url: URL(fileURLWithPath: "/fixture/\(address)/\(id)"))
    }

    @Test func stillAndFocusedArtworkHaveIndependentIdentitiesAndFrameLifetimes() throws {
        var folder = CollectionFolderDefinition(title: "Films")
        folder.focusGIFURL = " https://fixture.invalid/poster.gif "
        let url = try #require(folder.stillArtworkURL)
        #expect(folder.focusedArtworkURL(active: true, reduceMotion: false) == url)
        #expect(folder.focusedArtworkURL(active: true, reduceMotion: true) == nil)
        let still = CollectionFolderArtworkRequest(url: url, mode: .still, scale: 2, profileRevision: 3)
        let animated = CollectionFolderArtworkRequest(url: url, mode: .focused, scale: 2, profileRevision: 3)
        let next = CollectionFolderArtworkRequest(url: url, mode: .focused, scale: 2, profileRevision: 4)
        #expect(Set([still, animated, next]).count == 3)
        let gif = "R0lGODlhCAAIAPAAAP8AAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQADAAAACwAAAAACAAIAAACB4SPqcvtXQAAIfkEAAwAAAAsAAAAAAgACACAAAD/AAAAAgeEj6nL7V0AADs="
        let bytes = try #require(Data(base64Encoded: gif))
        let source = try #require(ImagePipeline.decodeArtwork(data: bytes, maxPixel: 32))
        let cover = still.representation(of: source)
        #expect(cover.animation == nil)
        #expect(cover.image === source.image)
        #expect(animated.representation(of: source).animation?.count == 2)
        #expect(cover.cost < source.cost)
        folder.coverEmoji = "🎥"
        #expect(folder.stillArtworkURL == nil)
        folder.coverImageURL = "https://fixture.invalid/still.jpg"
        #expect(folder.stillArtworkURL?.lastPathComponent == "still.jpg")
        folder.focusGIFEnabled = false
        #expect(folder.focusedArtworkURL(active: true, reduceMotion: false) == nil)
        folder.coverEmoji = ""
        folder.coverImageURL = ""
        #expect(folder.stillArtworkURL == nil)
    }

    @Test func switchingLibraryTabsAndDrillingIntoShelvesRestoresOnlyTheRightOffset() {
        let offsets = LibraryVerticalOffsets()
        let saved = offsets.memory(for: .saved)
        let expanded = offsets.memory(for: .saved, section: "movie")
        let watched = offsets.memory(for: .watched)
        let collections = offsets.memory(for: .collections)
        let folder = offsets.memory(for: .collections, collection: "movie")
        for (index, memory) in [saved, expanded, watched, collections, folder].enumerated() {
            memory.record(CGFloat(index + 1) * 100, userInitiated: true)
        }
        #expect(offsets.memory(for: .saved).beginRestore() == 100)
        #expect(offsets.memory(for: .saved, section: "movie").beginRestore() == 200)
        #expect(offsets.memory(for: .watched).beginRestore() == 300)
        #expect(offsets.memory(for: .collections).beginRestore() == 400)
        #expect(offsets.memory(for: .collections, collection: "movie").beginRestore() == 500)
        #expect(offsets.loading.beginRestore() == nil)
        offsets.resetSaved()
        saved.record(700, userInitiated: true)
        #expect(offsets.memory(for: .saved).beginRestore() == nil)
        #expect(offsets.memory(for: .saved, section: "movie").beginRestore() == nil)
        #expect(offsets.memory(for: .watched) === watched)
        #expect(offsets.memory(for: .collections) === collections)
    }

    @Test func sourceSelectionsQueriesAndRowPositionsSurviveUnloading() {
        let browsing = CollectionFolderBrowsing(showAll: true)
        #expect(browsing.selected == -1)
        browsing.query(for: -1).wrappedValue = "all"
        let all = browsing.position(rows: false)
        all.record(90, userInitiated: true)
        browsing.selected = 2
        browsing.query(for: 2).wrappedValue = "drama"
        let source = browsing.position(rows: false)
        source.record(270, userInitiated: true)
        #expect(browsing.position(rows: true) !== source)
        browsing.selected = -1
        #expect(browsing.query(for: -1).wrappedValue == "all")
        #expect(browsing.position(rows: false).beginRestore() == 90)
        browsing.selected = 2
        #expect(browsing.query(for: 2).wrappedValue == "drama")
        #expect(browsing.position(rows: false).beginRestore() == 270)
        let other = CollectionFolderBrowsing(showAll: false)
        #expect(other.selected == 0 && other.query(for: 2).wrappedValue.isEmpty)
    }

    @Test func profileSwitchCanReadTheNewestQueuedSaveIncludingAnEmptyLibrary() {
        let saves = PendingLibrarySaves()
        let a = URL(fileURLWithPath: "/fixture/a.json")
        let b = URL(fileURLWithPath: "/fixture/b.json")
        let movie = LibraryItem(id: "m", type: "movie", name: "Film")
        let old = saves.enqueue([movie], at: a)
        let other = saves.enqueue([movie], at: b)
        let latest = saves.enqueue([], at: a)
        saves.finish(old, at: a)
        #expect(saves.snapshot(at: a, matching: old) == nil)
        #expect(saves.snapshot(at: a)?.isEmpty == true)
        #expect(saves.snapshot(at: b, matching: other) == [movie])
        saves.finish(latest, at: a)
        #expect(saves.snapshot(at: a) == nil)
        #expect(saves.snapshot(at: b) == [movie])
    }

    @Test func remoteLibraryIdentityIsStableAndRetirementClearsItsOwner() async {
        let profile = UUID()
        let state = TrackerAuthState(apiKey: "fixture", enabled: true)
        let identity = RemoteLibraryStore.identity(source: .mdblist, profileID: profile, state: state)
        #expect(!identity.contains("fixture"))
        for _ in 0..<5 {
            #expect(RemoteLibraryStore.identity(source: .mdblist, profileID: profile, state: state) == identity)
        }
        let store = RemoteLibraryStore()
        await store.load(source: .mdblist, profileID: profile, identity: identity, connected: false)
        #expect(store.identity == identity)
        store.release()
        #expect(store.identity.isEmpty && store.snapshot == nil && !store.loading && store.error == nil)
    }

    @Test func cancelledFolderPageStopsBeforeOpeningTheNextSource() async {
        var calls = 0
        let loader = CollectionFolderLoader(sources: [.init(), .init()]) { _, _ in
            calls += 1
            withUnsafeCurrentTask { $0?.cancel() }
            return CollectionSourcePage(items: [MediaItem(id: "old", type: .movie, name: "Old")], next: nil)
        }
        let task = Task { await loader.load() }
        await task.value
        #expect(calls == 1 && loader.items.isEmpty && !loader.loading)
        loader.reset()
        #expect(loader.hasMore && loader.error == nil)
    }

    @Test func guideExpiresAtTheLastNestedStopAndBacksOffOnFailure() {
        let long = IPTVProgramme(title: "Film", start: epoch, stop: epoch + 4_000)
        let nested = IPTVProgramme(title: "Short", start: epoch + 60, stop: epoch + 120)
        let schedule = IPTVGuide.Schedule([nested, long])
        let guide = IPTVGuide(schedules: ["one": schedule])
        #expect(guide.lastStop == long.stop)
        #expect(schedule.programmes(from: epoch + 60, to: epoch + 60).isEmpty)
        #expect(schedule.programmes(from: epoch + 90, to: epoch + 60).isEmpty)
        let fresh = IPTVGuideFreshness(fetchedAt: epoch, lastStop: guide.lastStop, retryAfter: nil)
        #expect(!fresh.needsRefresh(at: epoch + 3_599))
        #expect(fresh.needsRefresh(at: epoch + 3_600) && !fresh.expired(at: epoch + 3_600))
        #expect(fresh.expired(at: long.stop))
        let failed = IPTVGuideFreshness(fetchedAt: epoch, lastStop: guide.lastStop, retryAfter: epoch + 4_500)
        #expect(failed.expired(at: long.stop) && !failed.needsRefresh(at: long.stop))
        #expect(failed.needsRefresh(at: epoch + 4_500))
        let empty = IPTVGuideFreshness(fetchedAt: epoch, lastStop: nil, retryAfter: nil)
        #expect(!empty.needsRefresh(at: epoch + 1))
        #expect(empty.needsRefresh(at: epoch + 3_600))
        let distant = IPTVGuideFreshness(fetchedAt: epoch, lastStop: .distantFuture, retryAfter: nil)
        #expect(distant.expired(at: epoch + 48 * 3_600))
    }

    @Test func duplicateNamesDoNotBorrowAnotherChannelsGuideAndMinuteBoundariesRemainExact() throws {
        let now = try Date("2026-12-29T05:00:00Z", strategy: .iso8601)
        let a = channel("a", name: "News"), b = channel("b", name: "News")
        let ambiguous = channel("missing", name: "NEWS")
        let xml = """
        <tv>
          <channel id="a"><display-name>News</display-name></channel>
          <channel id="b"><display-name> news </display-name></channel>
          <programme channel="a" start="202612291030 +0530" stop="202612290530"><title>One</title></programme>
          <programme channel="b" start="202612290500" stop="20261229060000 +0000"><title>Two</title></programme>
        </tv>
        """
        let guide = try IPTVGuide.read(Data(xml.utf8), channels: [a, b, ambiguous], now: now)
        #expect(guide.listings(for: a, at: now).now?.title == "One")
        #expect(guide.listings(for: a, at: now + 1_800).now == nil)
        #expect(guide.listings(for: b, at: now + 1_800).now?.title == "Two")
        #expect(guide.schedule(for: ambiguous) == nil)
    }

    @Test func storeRefreshKeepsTheLineupAndRetiresExpiredGuideStorage() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let owner = UUID()
        let source = IPTVSource(id: UUID(), name: "Fixture", kind: .playlist)
        let connection = IPTVConnection(address: "https://fixture.invalid/channels.m3u",
                                        guide: "https://fixture.invalid/programmes.xml")
        let encoded = String(decoding: try JSONEncoder().encode(connection), as: UTF8.self)
        let store = IPTVStore(profile: owner, file: root.appendingPathComponent("source.json"),
                              client: IPTVProvider(session: session), currentProfile: { owner }, read: { _ in encoded })
        store.installPreview(sources: .init(sources: [source], selected: source.id), index: .empty,
                             guide: .init(), fetchedAt: nil)
        await store.load(force: true)
        let index = store.channelIndex
        let row = try #require(index.channels.first)
        let first = try #require(store.guide.schedule(for: row))
        let stamp = try #require(store.guideFetchedAt)
        await store.maintainGuide(at: stamp + 3_600)
        #expect(store.guide.schedule(for: row) === first)
        let refreshed = try #require(store.guideFetchedAt)
        await store.maintainGuide(at: refreshed + 48 * 3_600)
        #expect(store.channelIndex === index)
        let replacement = try #require(store.guide.schedule(for: row))
        #expect(replacement !== first)
        #expect(replacement.programmes == first.programmes)
        #expect(!store.loading && !store.guideLoading && store.guideError == nil)
    }

    @Test func overlappedProgrammesHaveOneLiveCellAndInvalidViewportsAreBounded() {
        let window = LiveTVGuideWindow(start: epoch)
        let first = IPTVProgramme(title: "First", start: epoch, stop: epoch + 1_800)
        let second = IPTVProgramme(title: "Second", start: epoch + 1_000, stop: epoch + 3_600)
        let cells = window.cells([first, second], width: 900)
        #expect(cells.filter { $0.isCurrent(at: epoch + 1_100) }.map(\.programme) == [first])
        #expect(cells.filter { $0.isCurrent(at: epoch + 1_800) }.map(\.programme) == [second])
        #expect(window.cells([first], width: .infinity).isEmpty)
        #expect(LiveTVGuideWindow(now: epoch, shift: .max) == LiveTVGuideWindow(now: epoch, shift: 44))
        #expect(LiveTVRulerLayout(width: 10, nowX: 5, nowWidth: 42).now == nil)
        #expect(LiveTVRowWindow(offset: .infinity, viewport: 44, rowHeight: 44, total: 4).range.isEmpty)
        #expect(LiveTVRowWindow(offset: 0, viewport: .nan, rowHeight: 44, total: 4).range.isEmpty)
        let huge = LiveTVRowWindow(offset: .greatestFiniteMagnitude, viewport: 88, rowHeight: 0.1, total: 12)
        #expect(huge.range == 11..<12)
        let bounds = CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 44)
        #expect(LiveTVChannelList.visibleSlots(in: bounds, count: 10).isEmpty)
    }

    @Test func refreshDropsRetiredStreamsAndKeepsOnlyCurrentPreviousChannel() {
        let a = channel("one"), b = channel("two")
        let player = LiveChannelPlayer()
        player.showPreview(a, previous: b)
        let next = channel("two", address: "new")
        player.reconcile(with: IPTVChannelIndex(channels: [a, next]))
        #expect(player.previous == next && player.channel == a)
        player.reconcile(with: IPTVChannelIndex(channels: [a]))
        #expect(player.previous == nil && player.channel == a)
        player.reconcile(with: IPTVChannelIndex(channels: [channel("one", address: "rotated")]))
        #expect(player.player == nil && player.channel == nil)
        player.showPreview(b, previous: a)
        player.stop()
        #expect(player.previous == nil && !player.ready)
    }

    @Test func shortenedChannelDocumentClampsTheViewportAndRetiresOldActions() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let index = IPTVChannelIndex(channels: (0..<20).map { channel(String($0)) })
        let list = LiveTVChannelList.ListView(frame: CGRect(x: 0, y: 0, width: 920, height: 88))
        defer { list.clear() }
        list.tile()
        let request = LiveTVFilters.Request(lineup: index.id, group: "", query: "", favorites: nil)
        let schedule = IPTVGuide.Schedule([.init(title: "Now", start: epoch, stop: epoch + 1_800)])
        let guide = IPTVGuide(schedules: ["19": schedule])
        func update(limit: Int) {
            list.update(LiveTVChannelList(rows: index.channels(in: ""), guide: guide, favorites: [], playingID: nil,
                now: epoch, column: 248, timeline: 672, window: LiveTVGuideWindow(start: epoch + 3_600),
                hasGuide: true, probe: nil, rowLimit: limit, resetKey: request, play: { _ in }, toggleFavorite: { _ in }))
        }
        update(limit: 20)
        list.move(to: 19)
        let action = try #require(list.documentView?.subviews.flatMap(\.subviews).first { $0.accessibilityLabel() == "Play 19" })
        #expect(action.accessibilityValue() as? String == "On now, Now")
        update(limit: 1)
        #expect(list.slots == 0..<1)
        #expect(list.contentView.bounds.minY == 0 && list.selectedSlot == nil)
        #expect(!action.accessibilityPerformPress())
    }

    @Test func aReplacedLineupCannotFavoriteAnOldChannelWithTheSameID() throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let owner = UUID()
        let store = IPTVStore(profile: owner, file: folder.appendingPathComponent("source.json"),
                              currentProfile: { owner }, read: { _ in nil })
        let source = IPTVSource(id: UUID(), name: "Channels", kind: .playlist)
        let old = channel("one", address: "old")
        let current = channel("one")
        store.installPreview(sources: .init(sources: [source], selected: source.id),
                             index: IPTVChannelIndex(channels: [current]), guide: .init(), fetchedAt: nil)
        #expect(!store.isCurrent(old))
        #expect(throws: IPTVError.self) { try store.toggleFavorite(old) }
        #expect(store.favoriteIDs.isEmpty)
        try store.toggleFavorite(current)
        #expect(store.favoriteIDs == [current.id])
    }

    @Test func progressUsesOneSecondAcrossFourSegmentsAndAlwaysPublishesCompletion() {
        var updates = [Int64]()
        let progress = SegmentProgress(total: 100, initial: [5, 5, 5, 5]) { received, _ in updates.append(received) }
        progress.update(0, 5, at: 10)
        progress.update(1, 10, at: 10.1)
        progress.update(2, 15, at: 10.8)
        progress.update(3, 20, at: 10.99)
        #expect(updates == [20])
        progress.update(0, 15, at: 11)
        progress.update(1, 4, at: 11.1)
        #expect(updates == [20, 60])
        for index in 0..<4 { progress.update(index, 25, at: 11.2) }
        progress.update(0, 25, at: 12.5)
        progress.close()
        progress.update(1, 30, at: 14)
        #expect(updates == [20, 60, 100])
        var gate = DownloadProgressGate()
        let first = gate.admit(received: 0, total: nil, at: 20)
        let intermediate = gate.admit(received: 10, total: nil, at: 20.25)
        let final = gate.admit(received: 12, total: nil, final: true, at: 20.3)
        #expect(first && !intermediate && final)
        #expect(DownloadFormat.eta(remaining: .max, rate: .leastNonzeroMagnitude) == nil)
    }

    @Test func rangesCoverEveryByteOnceIncludingInt64Boundaries() {
        typealias Representation = ParallelFileTransfer.Representation
        #expect(Representation(total: 3, etag: "\"a\"").ranges.isEmpty)
        #expect(Representation(total: 17, etag: "W/\"weak\"").ranges.isEmpty)
        for size in [Int64(4), 17, .max] {
            let spans = Representation(total: size, etag: "\"version\"").ranges
            #expect(spans.count == 4 && spans.first?.lower == 0 && spans.last?.upper == size - 1)
            #expect(spans.map(\.length).reduce(0, +) == size)
            #expect(zip(spans, spans.dropFirst()).allSatisfy { left, right in left.upper + 1 == right.lower })
        }
    }

    @Test func resumedParallelTransferRequestsOnlyMissingBytesAndMergesInOrder() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let part = root.appendingPathComponent("film.mkv.part")
        let area = ParallelFileTransfer.folder(part)
        try FileManager.default.createDirectory(at: area, withIntermediateDirectories: true)
        let representation = ParallelFileTransfer.Representation(total: 17, etag: "\"striped\"")
        try JSONEncoder().encode(representation).write(to: area.appendingPathComponent("manifest.json"))
        for (index, text) in ["ABCD", "EFGH", "IJKL", "MN"].enumerated() {
            try Data(text.utf8).write(to: area.appendingPathComponent(String(index)))
        }
        #expect(ParallelFileTransfer.retainedBytes(part) == 14)
        var samples = [Int64]()
        let url = try #require(URL(string: "https://fixture.invalid/striped"))
        let length = try await ParallelFileTransfer.run(url: url, destination: part, expectedSize: 17,
            headers: [:], configuration: configuration, slots: root.appendingPathComponent("slots"),
            allowParallel: true, minimum: 1) { received, _ in samples.append(received) }
        #expect(length == 17 && samples.first == 14 && samples.last == 17)
        #expect(try Data(contentsOf: part) == Data("ABCDEFGHIJKLMNOPQ".utf8))
        #expect(!FileManager.default.fileExists(atPath: area.path))
    }

    @Test func failedFallbackKeepsUnconsumedRangesForAnotherAttempt() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let part = root.appendingPathComponent("film.mkv.part")
        let area = ParallelFileTransfer.folder(part)
        try FileManager.default.createDirectory(at: area, withIntermediateDirectories: true)
        try Data("ABCD".utf8).write(to: area.appendingPathComponent("0"))
        let url = try #require(URL(string: "https://fixture.invalid/offline"))
        do {
            _ = try await ParallelFileTransfer.run(url: url, destination: part, expectedSize: 16,
                headers: [:], configuration: configuration, slots: root.appendingPathComponent("slots"),
                allowParallel: false) { _, _ in }
            Issue.record("The disconnected fixture must fail")
        } catch let error as DownloadError { #expect(error.status == 503) }
        #expect(ParallelFileTransfer.retainedBytes(part) == 4)
    }

    @Test func cancellationWhileWaitingForASlotAndDownloadCooldownLeavePlaybackAvailable() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try #require(URL(string: "https://fixture.invalid/done"))
        var leases = [MediaConnectionSlot]()
        for _ in 0..<4 { leases.append(try await MediaConnectionSlot.acquire(in: root)) }
        #expect(Set(leases.map(\.number)) == [0, 1, 2, 3])
        let stream = DownloadStream(url: url, fileURL: root.appendingPathComponent("test.part"),
                                    startOffset: 0, slotDirectory: root, configuration: configuration) { _, _ in }
        let blocked = Task { try await stream.run() }
        await Task.yield()
        stream.cancel()
        do {
            _ = try await blocked.value
            Issue.record("Waiting transfer did not cancel")
        } catch is CancellationError { }
        let released = try #require(leases.last?.number)
        leases.removeLast()
        MediaCooldown.record(in: root, key: "download-queue", seconds: 300)
        do {
            _ = try await MediaConnectionSlot.acquireForDownload(in: root, for: url)
            Issue.record("Download ignored the queue cooldown")
        } catch let error as DownloadError {
            #expect(error.status == 429 && (error.retryAfter ?? 0) > 0)
        }
        let playback = try await MediaConnectionSlot.acquire(in: root, for: url)
        #expect(playback.number == released)
        withExtendedLifetime(leases) {}
    }

    @Test func validatedResumeAnd416RejectStaleOrMalformedProofWithoutWriting() async throws {
        let sanitized = DownloadStream.sanitizedHeaders(["if-RANGE": "stale", "User-Agent": "fixture"])
        #expect(sanitized == ["User-Agent": "fixture"])
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let part = root.appendingPathComponent("film.part")
        try Data("HEAD".utf8).write(to: part)
        try Data("\"v1\"".utf8).write(to: part.appendingPathExtension("etag"))
        func stream(_ route: String, offset: Int64 = 4) throws -> DownloadStream {
            let url = try #require(URL(string: "https://fixture.invalid/\(route)"))
            return DownloadStream(url: url, fileURL: part, startOffset: offset,
                                  requestHeaders: ["If-Range": "\"other\""], configuration: configuration) { _, _ in }
        }
        let done = try await stream("done").run()
        #expect(done == 4)
        for route in ["changed", "malformed", "encoded", "done"] {
            do {
                _ = try await stream(route, offset: route == "done" ? 5 : 4).run()
                Issue.record("Accepted a mismatched \(route) response")
            } catch { }
            #expect(try Data(contentsOf: part) == Data("HEAD".utf8))
        }
        let resumed = try await stream("resume").run()
        #expect(resumed == 8)
        #expect(try Data(contentsOf: part) == Data("HEADTAIL".utf8))
    }

    @Test func explicitPausedReselectionDoesNotLaunchAndChangedLengthsDiscardOldBytes() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = root.appendingPathComponent("queue.json")
        let url = try #require(URL(string: "https://fixture.invalid/resume"))
        let item = DownloadItem(title: "Film", sourceURL: url.absoluteString, itemID: "one", mediaType: "movie",
                                fileName: "film.mp4", bytesReceived: 4, bytesTotal: 8, state: .paused)
        try JSONEncoder().encode([item]).write(to: queue)
        let part = root.appendingPathComponent("film.mp4.part")
        try Data("HEAD".utf8).write(to: part)
        let manager = DownloadManager(configuration: configuration, rootURL: root, file: queue)
        func add(_ size: Int64) {
            manager.enqueue(title: "Film", subtitle: nil, poster: nil, url: url, sizeBytes: size,
                            itemID: "one", mediaType: "movie", startPaused: true)
        }
        add(8)
        #expect(manager.items.first?.bytesReceived == 4 && manager.activeID == nil)
        add(9)
        #expect(manager.items.count == 1 && manager.items.first?.id == item.id)
        #expect(manager.items.first?.state == .paused && manager.activeID == nil)
        #expect(manager.items.first?.bytesReceived == 0 && !FileManager.default.fileExists(atPath: part.path))
        let saved = try JSONDecoder().decode([DownloadItem].self, from: Data(contentsOf: queue))
        #expect(saved.first?.state == .paused && saved.first?.sourceURL == "")
    }

    @Test func lateProviderErrorCannotOverwriteAnImmediatePauseAndResume() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        var attempt = 0
        weak var owner: DownloadManager?
        let manager = DownloadManager(configuration: configuration, mintOverride: { id, _ in
            attempt += 1
            owner?.pause(id)
            if attempt == 1 { owner?.resume(id) }
            throw URLError(.networkConnectionLost)
        }, rootURL: root, file: root.appendingPathComponent("queue.json"))
        owner = manager
        manager.enqueue(title: "Film", subtitle: nil, poster: nil, url: nil, infoHash: "fixture")
        for _ in 0..<100 where manager.activeID != nil { await Task.yield() }
        #expect(attempt == 2 && manager.activeID == nil)
        #expect(manager.items.first?.state == .paused && manager.items.first?.error == nil)
    }

    @Test func offlinePlaybackRejectsPartialAliasesAndMismatchedHistory() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        var item = DownloadItem(title: "Series", itemID: "show", mediaType: "series", season: 2, episode: 3,
                                fileName: "episode.mkv", bytesReceived: 4, bytesTotal: 4, state: .completed)
        let partial = root.appendingPathComponent("other.mkv.part")
        try Data("DATA".utf8).write(to: partial)
        let target = root.appendingPathComponent(item.fileName)
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: partial)
        #expect(throws: DownloadError.self) { try OfflinePlaybackCoordinator.localFile(item, rootURL: root) }
        try FileManager.default.removeItem(at: target)
        try Data("DATA".utf8).write(to: target)
        #expect(try OfflinePlaybackCoordinator.localFile(item, rootURL: root).lastPathComponent == item.fileName)
        var entry = WatchHistoryEntry(id: "show:2:3", itemID: "show", mediaType: "tv", title: "Series",
                                      positionSeconds: 100, durationSeconds: 600, season: 2, episode: 3)
        #expect(OfflinePlaybackCoordinator.resumePosition(item, entry: entry) == 100)
        entry.episode = 4
        #expect(OfflinePlaybackCoordinator.resumePosition(item, entry: entry) == nil)
        entry.episode = 3
        entry.mediaType = "movie"
        #expect(OfflinePlaybackCoordinator.resumePosition(item, entry: entry) == nil)
        entry.mediaType = "series"
        entry.durationSeconds = 120
        #expect(OfflinePlaybackCoordinator.resumePosition(item, entry: entry) == nil)
        entry.durationSeconds = 600
        item.state = .paused
        #expect(OfflinePlaybackCoordinator.resumePosition(item, entry: entry) == nil)
    }
}
