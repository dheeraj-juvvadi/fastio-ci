import XCTest
@testable import Fastio

@MainActor final class AddonActivityConsentTests: XCTestCase {
    private let first = UUID()
    private let second = UUID()
    private func tracker() -> InstalledAddon {
        InstalledAddon(name: "Fixture", manifestURL: "https://fixture.invalid/user/manifest.json?config=dummy",
            manifest: .init(id: "fixture.test", name: "Fixture", types: ["movie", "series"],
                resources: [.init(name: "player", types: ["series"], idPrefixes: ["tt"]),
                            .init(name: "library", types: ["movie", "series"], idPrefixes: ["tt"])]))
    }
    private var watched: AddonActivity {
        .init(kind: .library, type: "movie", id: "tt123", action: "watched")
    }
    private func settle() async {
        for _ in 0..<150 { await Task.yield() }
    }

    func testDeniedUntilExplicitConsentScopedToProfileEndpointAndCapabilities() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var profile = first, addon = tracker()
        var sent: [URLRequest] = []
        let center = AddonActivityCenter(scope: { (profile, [addon]) }, directory: { directory.appending(path: $0.uuidString) }, send: { sent.append($0) })
        center.emit(watched, profile: first); await settle()
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(center.set([.library], addon: addon, profile: first))
        center.emit(watched, profile: first); await settle()
        XCTAssertEqual(sent.count, 1)
        center.emit(.init(kind: .player, type: "series", id: "tt123:1:4", action: "start", positionMS: 0, durationMS: 40_000), profile: first)
        profile = second
        center.emit(watched, profile: second); await settle()
        XCTAssertEqual(sent.count, 1)
        profile = first
        addon.manifest?.resources[1].idPrefixes = nil
        center.emit(watched, profile: first); await settle()
        XCTAssertEqual(center.allowed(addon, profile: first), [])
        addon = tracker() // new installation ID, same URL and declaration
        center.emit(watched, profile: first); await settle()
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(center.set([.library], addon: addon, profile: first))
        addon.manifestURL = "https://other.invalid/manifest.json"
        center.emit(watched, profile: first); await settle()
        XCTAssertEqual(sent.count, 1)
    }

    func testRevocationBeforeDeliveryAndReloadFromDisk() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let addon = tracker(), profile = first
        var sent: [URLRequest] = []
        func make() -> AddonActivityCenter {
            AddonActivityCenter(scope: { (profile, [addon]) }, directory: { directory.appending(path: $0.uuidString) },
                                send: { sent.append($0) })
        }
        let center = make()
        XCTAssertTrue(center.set([.library], addon: addon, profile: profile))
        XCTAssertEqual(make().allowed(addon, profile: profile), [.library])
        center.emit(watched, profile: profile)
        XCTAssertTrue(center.set([], addon: addon, profile: profile))
        await settle()
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(make().allowed(addon, profile: profile).isEmpty)
    }

    func testRevocationDropsBacklogEvenWhenPreviousSendFinishesAfterRegrant() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let addon = tracker(), profile = first
        var sent: [URLRequest] = []
        var releaseFirst: CheckedContinuation<Void, Never>?
        let started = expectation(description: "First delivery is in flight")
        let fresh = expectation(description: "Fresh grant delivers a new event")
        let center = AddonActivityCenter(scope: { (profile, [addon]) },
            directory: { directory.appending(path: $0.uuidString) }, send: { request in
                sent.append(request)
                if sent.count == 1 {
                    await withCheckedContinuation { releaseFirst = $0; started.fulfill() }
                } else if request.url?.absoluteString.contains("tt789") == true { fresh.fulfill() }
            })
        XCTAssertTrue(center.set([.library], addon: addon, profile: profile))
        center.emit(watched, profile: profile)
        await fulfillment(of: [started], timeout: 2)
        center.emit(.init(kind: .library, type: "movie", id: "tt456", action: "watched"), profile: profile)
        XCTAssertTrue(center.set([], addon: addon, profile: profile))
        XCTAssertTrue(center.set([.library], addon: addon, profile: profile))
        center.emit(.init(kind: .library, type: "movie", id: "tt789", action: "watched"), profile: profile)
        releaseFirst?.resume()
        await fulfillment(of: [fresh], timeout: 2)
        XCTAssertEqual(sent.count, 2)
        XCTAssertFalse(sent.contains { $0.url?.absoluteString.contains("tt456") == true })
    }

    func testPlayerTransitionsArePerSessionAndIgnoreDuplicateObservations() {
        var activity = AddonPlayerActivity()
        XCTAssertNil(activity.transition(to: false))
        XCTAssertNil(activity.transition(to: nil))
        XCTAssertEqual(activity.transition(to: true), "start")
        XCTAssertNil(activity.transition(to: true))
        XCTAssertEqual(activity.transition(to: false), "pause")
        XCTAssertNil(activity.transition(to: false))
        XCTAssertEqual(activity.transition(to: true), "start")
        XCTAssertEqual(activity.transition(to: nil), "stop")
        XCTAssertNil(activity.transition(to: nil))
    }

    func testScopeRulesAndPrivateMediaNeverSend() async {
        let addon = tracker()
        XCTAssertFalse(addon.receives(.init(kind: .player, type: "movie", id: "tt12", action: "stop")))
        XCTAssertFalse(addon.receives(.init(kind: .library, type: "series", id: "tmdb:42", action: "watched")))
        for id in ["srv1:host:record", "https://source.invalid/private", "local?token=123", "..", ""] {
            let event = AddonActivity(kind: .library, type: "movie", id: id, action: "libraryAdd")
            XCTAssertFalse(event.valid); XCTAssertNil(event.request(for: addon))
        }
    }

    func testOpaqueEpisodeIDsChunksPlayerTimesOrderAndNoCache() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = first, addon = tracker()
        var sent: [URLRequest] = []
        let center = AddonActivityCenter(scope: { (profile, [addon]) }, directory: { directory.appending(path: $0.uuidString) }, send: { sent.append($0) })
        XCTAssertTrue(center.set([.library, .player], addon: addon, profile: profile))
        for index in 0..<103 {
            center.emit(.init(kind: .library, type: "series", id: "tt123", action: "watched", videos: ["opaque:\(index)"]), profile: profile)
        }
        for action in ["start", "pause", "stop"] {
            center.emit(.init(kind: .player, type: "series", id: "tt123:custom 01", action: action,
                              positionMS: 12_500, durationMS: 90_000), profile: profile)
        }
        await settle()
        XCTAssertEqual(sent.count, 5)
        let urls = sent.compactMap { $0.url?.absoluteString }
        XCTAssertTrue(urls[0].contains("videoId=opaque%3A0%2Copaque%3A1"))
        XCTAssertTrue(urls[1].contains("videoId=opaque%3A100%2Copaque%3A101%2Copaque%3A102"))
        for (index, action) in ["start", "pause", "stop"].enumerated() {
            XCTAssertEqual(urls[index + 2], "https://fixture.invalid/user/player/series/tt123%3Acustom%2001/action=\(action)&currentTime=12500&duration=90000.json?config=dummy")
        }
        XCTAssertTrue(sent.allSatisfy { $0.httpMethod == "GET" && $0.value(forHTTPHeaderField: "Cache-Control") == "no-cache" })
    }
}
