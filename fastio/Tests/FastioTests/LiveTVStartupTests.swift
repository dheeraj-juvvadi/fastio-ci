import AppKit
import AVFoundation
import Testing
import XCTest
@testable import Fastio

@MainActor struct LiveTVSourceMenuTests {
    @Test func `a closed source menu builds no items and each opening uses the latest lineup`() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let button = LiveTVSourceMenu.MenuButton(frame: .zero)
        var openings = 0
        var selected = "Home"
        button.entries = {
            openings += 1
            return ["Home", "Sports"].map { name in
                .init(title: name, selected: selected == name) { selected = name }
            }
        }

        _ = button.intrinsicContentSize
        #expect(openings == 0)
        let first = button.makeMenu()
        #expect(openings == 1)
        #expect(first.items.map(\.title) == ["Home", "Sports"])
        #expect(first.items.map(\.state) == [.on, .off])
        first.performActionForItem(at: 1)
        #expect(selected == "Sports")
        let second = button.makeMenu()
        #expect(openings == 2)
        #expect(second.items.map(\.state) == [.off, .on])
    }

    @Test func `disabling the options button blocks existing menu actions and accessibility activation`() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let button = LiveTVSourceMenu.MenuButton(frame: .zero)
        var removals = 0
        button.entries = { [.init(title: "Remove source", destructive: true) { removals += 1 }] }
        let menu = button.makeMenu()
        button.isEnabled = false
        #expect(!button.accessibilityPerformShowMenu())
        menu.performActionForItem(at: 0)
        #expect(removals == 0)
    }
}

@MainActor final class LiveTVLineupRefreshTests: XCTestCase {
    func testRefreshKeepsTheSameIndexUnlessTheLineupChanges() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { StubURLProtocol.uninstall(); session.invalidateAndCancel() }
        StubURLProtocol.install { request in
            let name = request.url?.lastPathComponent == "updated.m3u" ? "Sports" : "News"
            return .init(body: Data("#EXTM3U\n#EXTINF:-1 tvg-id=\"live\",\(name)\nlive.m3u8\n".utf8))
        }
        let profile = UUID()
        let source = IPTVSource(id: UUID(), name: "Home", kind: .playlist)
        func connection(_ file: String) throws -> String {
            let data = try JSONEncoder().encode(IPTVConnection(address: "https://fixture.invalid/" + file))
            return String(decoding: data, as: UTF8.self)
        }
        var saved = try connection("initial.m3u")
        let store = IPTVStore(profile: profile, file: FileManager.default.temporaryDirectory.appendingPathComponent(profile.uuidString),
                              client: IPTVProvider(session: session), currentProfile: { profile }, read: { _ in saved })
        store.installPreview(sources: .init(sources: [source], selected: source.id), index: .empty, guide: .init(), fetchedAt: nil)
        await store.load(force: true)
        let first = store.channelIndex
        XCTAssertEqual(first.channels.map(\.name), ["News"])
        await store.load(force: true)
        XCTAssertNil(store.error)
        XCTAssertTrue(store.channelIndex === first)
        saved = try connection("updated.m3u")
        await store.load(force: true)
        XCTAssertFalse(store.channelIndex === first)
        XCTAssertEqual(store.channels.map(\.name), ["Sports"])
        XCTAssertEqual(first.channels.map(\.name), ["News"])
    }
}

@MainActor final class LiveTVPlayerRetirementTests: XCTestCase {
    func testLeavingDetachesOnlyTheOutgoingPlayerEvenAfterAnImmediateRetune() async throws {
        let model = LiveChannelPlayer()
        defer { model.stop() }
        let url = URL(fileURLWithPath: "/dev/null")
        model.tune(IPTVChannel(id: "first", name: "First", group: "", guideID: "", url: url))
        let outgoing = try XCTUnwrap(model.player)
        XCTAssertNotNil(outgoing.currentItem)
        let detached = expectation(description: "The outgoing player's item was detached")
        let observation = outgoing.observe(\.currentItem, options: [.new]) { player, _ in
            if player.currentItem == nil { detached.fulfill() }
        }
        defer { observation.invalidate() }

        model.stop(retiringPlayer: true)
        XCTAssertNil(model.player)
        XCTAssertNil(model.channel)
        XCTAssertEqual(outgoing.rate, 0)
        model.tune(IPTVChannel(id: "second", name: "Second", group: "", guideID: "", url: url))
        let replacement = try XCTUnwrap(model.player)
        await fulfillment(of: [detached], timeout: 5)
        XCTAssertNil(outgoing.currentItem)
        XCTAssertNotNil(replacement.currentItem)
        XCTAssertTrue(model.player === replacement)
        model.stop()
        XCTAssertNil(replacement.currentItem)
    }
}
