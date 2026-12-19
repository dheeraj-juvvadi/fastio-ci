import AppKit
import Combine
import os
import SwiftUI
import XCTest
@testable import Fastio

@MainActor final class LiveTVResponsivenessTests: XCTestCase {
    private final class HiddenWindow: NSWindow {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect { rect }
    }

    private final class Visibility: ObservableObject {
        @Published var active = false
        @Published var guideInterval: TimeInterval = 60
    }

    private final class OtherPlayback {
        @Published var state = PlaybackState.idle
    }

    private final class Counts {
        var bodies = 0
        var presentation = 0
        var ticks = 0
        var playerPublishes = 0
        private let trace = ProcessInfo.processInfo.environment["FASTIO_LIVE_TV_TRACE"] == "1"

        func evaluate(_ stage: Int) {
            bodies += 1
            presentation = stage
            if trace && (bodies <= 12 || bodies == 100) {
                print("Live TV body \(bodies), stage \(stage)")
                fflush(stdout)
            }
        }

        func refresh() {
            ticks += 1
            if trace && (ticks == 100 || ticks == 1_000 || ticks == 10_000) {
                print("Live TV rendered \(ticks) guide rows through stage \(presentation)")
                fflush(stdout)
            }
        }
    }

    private struct Root: View {
        @ObservedObject var visibility: Visibility
        let profile: UUID
        let store: IPTVStore
        let playback: LiveChannelPlayer
        let activity: OtherPlayback
        let filters: LiveTVFilters
        let counts: Counts

        var body: some View {
            var screen = ProfileLiveTV(profile: profile, active: visibility.active, store: store,
                                       playback: playback, filters: filters)
            screen.playbackActivity = activity.$state
            screen.probe = LiveTVRenderProbe(evaluated: counts.evaluate,
                                            refreshed: counts.refresh, guideInterval: visibility.guideInterval)
            return screen
        }
    }

    private func measure(_ label: String, seconds: Double, counts: Counts,
                         until finished: (() -> Bool)? = nil, change: () -> Void = {}) async -> (bodies: Int, ticks: Int, publishes: Int, block: Double) {
        let initial = (counts.bodies, counts.ticks, counts.playerPublishes)
        var longest = 0.0
        var longestMainCPU: UInt64 = 0
        var longestStage = counts.presentation
        var woke = CACurrentMediaTime()
        var wokeCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let observer = CFRunLoopObserverCreateWithHandler(nil,
            CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.afterWaiting.rawValue, true, .max) { _, activity in
            let now = CACurrentMediaTime()
            let nowCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            if activity == .beforeWaiting {
                if now - woke > longest {
                    longest = now - woke
                    longestStage = counts.presentation
                }
                longestMainCPU = max(longestMainCPU, nowCPU - wokeCPU)
            }
            woke = now
            wokeCPU = nowCPU
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        let cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let start = CACurrentMediaTime()
        woke = start
        wokeCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        change()
        let actionTime = CACurrentMediaTime() - start
        let deadline = Date().addingTimeInterval(seconds)
        if let finished {
            repeat {
                try? await Task.sleep(for: .milliseconds(50))
            } while !finished() && Date() < deadline
            // Include layout after the asynchronous result reaches the model.
            try? await Task.sleep(for: .milliseconds(250))
        } else {
            try? await Task.sleep(for: .seconds(seconds))
        }
        let wall = CACurrentMediaTime() - start
        let cpuPercent = Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - cpu) / 1e7 / wall
        CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
        let bodies = counts.bodies - initial.0, ticks = counts.ticks - initial.1
        print(String(format: "PANEL LiveTV %@ CPU=%.2f%% block=%.2fms mainCPU=%.2fms action=%.2fms stage=%d bodies=%d ticks=%d publishes=%d",
                     label, cpuPercent, longest * 1000, Double(longestMainCPU) / 1e6, actionTime * 1000, longestStage, bodies, ticks, counts.playerPublishes - initial.2))
        fflush(stdout)
        return (bodies, ticks, counts.playerPublishes - initial.2, longest)
    }

    func testIdleStopDoesNotPublish() {
        let player = LiveChannelPlayer()
        var publishes = 0
        let subscription = player.objectWillChange.sink { publishes += 1 }
        player.stop()
        withExtendedLifetime(subscription) { XCTAssertEqual(publishes, 0) }
    }

    func testLargeLineupOffscreen() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        guard app.activationPolicy() == .prohibited else {
            XCTFail("The test process must remain nonactivating.")
            return
        }
        let profile = UUID()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(profile.uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        await Task.detached { _ = LiveTVFixtureProtocol.payloads }.value
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LiveTVFixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let connection = IPTVConnection(address: "https://livetv.fixture.invalid/channels.m3u")
        let secret = String(decoding: try JSONEncoder().encode(connection), as: UTF8.self)
        let source = IPTVSource(id: UUID(), name: "Fixture lineup", kind: .playlist)
        let second = IPTVSource(id: UUID(), name: "Other lineup", kind: .playlist)
        let file = directory.appendingPathComponent("sources.json")
        try JSONEncoder().encode(IPTVSourceList(sources: [source, second], selected: source.id)).write(to: file)
        let store = IPTVStore(profile: profile, file: file, client: IPTVProvider(session: session),
                              currentProfile: { profile }, read: { _ in secret }, write: { _, _ in }, erase: { _ in })
        let initialRequests = LiveTVFixtureProtocol.playlistRequests.withLock { $0 }
        await store.load()
        XCTAssertEqual(store.channels.count, 30_000)
        XCTAssertEqual(store.groups.count, 300)
        XCTAssertEqual(store.guide.schedules.values.reduce(0) { $0 + $1.programmes.count }, 100_000)

        let playback = LiveChannelPlayer()
        let activity = OtherPlayback()
        activity.state = .playing
        let filters = LiveTVFilters()
        let counts = Counts()
        let subscription = playback.objectWillChange.sink { counts.playerPublishes += 1 }
        defer { subscription.cancel() }
        let visibility = Visibility()
        let window = HiddenWindow(contentRect: .init(x: -30_000, y: -30_000, width: 1_340, height: 900),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // The real window owns its viewport. Don't let a transient document
        // height feed back into AppKit's fitting-size negotiation on mount.
        let size = NSSize(width: 1_340, height: 900)
        let host = NSHostingView(rootView: Root(visibility: visibility, profile: profile, store: store,
             playback: playback, activity: activity, filters: filters, counts: counts)
            .frame(width: size.width, height: size.height))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        window.setContentSize(size)
        defer { window.orderOut(nil); window.close() }
        guard !NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) else {
            XCTFail("The fixture window must stay off every display.")
            return
        }
        window.orderBack(nil)

        let hidden = await measure("hidden", seconds: 1.2, counts: counts)
        XCTAssertEqual(hidden.bodies, 0)
        XCTAssertEqual(hidden.ticks, 0)

        let open = await measure("open", seconds: 0.8, counts: counts, change: { visibility.active = true })
        XCTAssertGreaterThan(open.bodies, 0)
        XCTAssertGreaterThan(open.ticks, 0)
        XCTAssertLessThan(open.ticks, 100, "Guide work is limited to the viewport")
        XCTAssertEqual(host.bounds.size, size)

        let idle = await measure("idle", seconds: 5, counts: counts)
        XCTAssertLessThanOrEqual(idle.bodies, 2)
        XCTAssertEqual(open.publishes + idle.publishes, 0)
        XCTAssertEqual(LiveTVFixtureProtocol.playlistRequests.withLock { $0 } - initialRequests, 1)

        let filterStart = CACurrentMediaTime()
        let matches = try await store.channelIndex.matches(group: "", query: "channel 2999", favorites: nil)
        let filterTime = CACurrentMediaTime() - filterStart
        print(String(format: "PANEL LiveTV 30k filter=%.2fms matches=%d", filterTime * 1000, matches.count))
        XCTAssertEqual(matches.count, 11)
        XCTAssertLessThan(filterTime, 0.05)

        let search = await measure("search", seconds: 2, counts: counts, until: { filters.result?.channels.count == 11 },
                                   change: { filters.query = "channel 2999" })
        XCTAssertEqual(filters.result?.channels.count, 11)
        let group = await measure("group", seconds: 0.4, counts: counts, change: {
            filters.query = ""
            filters.group = "Group 299"
        })
        XCTAssertEqual(store.channelIndex.channels(in: filters.group).count, 100)
        let visibleClock = await measure("visible clock", seconds: 0.8, counts: counts, change: { visibility.guideInterval = 0.2 })
        XCTAssertGreaterThan(visibleClock.ticks, open.ticks, "Visible rows refresh on the test clock")
        activity.state = .idle
        let channel = IPTVChannel(id: "local", name: "Local channel", group: "", guideID: "",
                                  url: URL(fileURLWithPath: "/dev/null"))
        playback.tune(channel)
        let player = try XCTUnwrap(playback.player)
        _ = await measure("leave", seconds: 0.4, counts: counts, change: {
            withAnimation(.easeInOut(duration: 0.25)) { visibility.active = false }
        })
        XCTAssertNil(playback.player)
        XCTAssertNil(player.currentItem)
        let inactive = await measure("inactive", seconds: 1.2, counts: counts, change: { activity.state = .playing })
        XCTAssertEqual(inactive.bodies, 0)
        XCTAssertEqual(inactive.ticks, 0)
        XCTAssertEqual(inactive.publishes, 0)
        XCTAssertFalse(store.loading)

        _ = await measure("reopen", seconds: 0.4, counts: counts, change: {
            visibility.guideInterval = 60
            visibility.active = true
        })
        XCTAssertEqual(filters.group, "Group 299")
        let sourceSwitch = await measure("source", seconds: 10, counts: counts, until: { store.channels.count == 30_000 },
                                         change: {
                                             do { try store.select(second.id) }
                                             catch { XCTFail("Could not select the fixture source.") }
                                         })
        XCTAssertEqual(store.selected?.id, second.id)
        XCTAssertEqual(store.channels.count, 30_000)
        XCTAssertEqual(filters.group, "")
        for measurement in [open, idle, search, group, sourceSwitch] {
            XCTAssertLessThan(measurement.block, 0.05, "Main-thread run-loop turn exceeded 50 ms")
        }
        XCTAssertFalse(NSScreen.screens.contains { $0.frame.intersects(window.frame) })
    }

    nonisolated fileprivate static func fixture() -> (Data, Data) {
        var playlist = "#EXTM3U x-tvg-url=\"guide.xml\"\n"
        var xml = "<tv>"
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMddHHmmss Z"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let date = Date().addingTimeInterval(-900)
        let times = (0...4).map { formatter.string(from: date.addingTimeInterval(Double($0) * 1800)) }
        for i in 0..<30_000 {
            playlist += "#EXTINF:-1 tvg-id=\"ch\(i)\" group-title=\"Group \(i % 300)\",Fixture Channel \(i)\nstream/\(i).m3u8\n"
            xml += "<channel id=\"ch\(i)\"><display-name>Fixture Channel \(i)</display-name></channel>"
        }
        for i in 0..<30_000 {
            for j in 0..<(i < 10_000 ? 4 : 3) {
                xml += "<programme channel=\"ch\(i)\" start=\"\(times[j])\" stop=\"\(times[j + 1])\"><title>Programme \(j)</title></programme>"
            }
        }
        xml += "</tv>"
        return (Data(playlist.utf8), Data(xml.utf8))
    }
}

private final class LiveTVFixtureProtocol: URLProtocol {
    static let payloads = LiveTVResponsivenessTests.fixture()
    static let playlistRequests = OSAllocatedUnfairLock(initialState: 0)

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "livetv.fixture.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let isGuide = url.pathExtension == "xml"
        if !isGuide { Self.playlistRequests.withLock { $0 += 1 } }
        let data = isGuide ? Self.payloads.1 : Self.payloads.0
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Length": String(data.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
