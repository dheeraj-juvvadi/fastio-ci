import Foundation
import XCTest
@testable import Fastio

/// The only permissible overlap is an already-streaming body and an ordinary
/// renewal of the exact same file. A host change is allowed, never requested
/// for the sake of finding a second URL. Every provider/daemon call is inert.
@MainActor
final class ExactMirrorHandoverTests: XCTestCase {
    private enum Step: Sendable, Equatable {
        case mint(String, Int?, String?)
        case renew(String, String)
        case swap
        case remember(LinkRenewalTarget, URL)
    }

    private actor Recorder {
        private(set) var steps = [Step]()
        func add(_ step: Step) { steps.append(step) }
    }

    func testDifferentHostUsesOnlyTheOrdinarySameFileRenewal() async throws {
        let profile = UUID()
        let owner = try XCTUnwrap(DownloadItem.identity(for: "fixture"))
        let account = DebridResolveKey.account("fixture")
        let previous = try XCTUnwrap(URL(string: "https://fixture-a.apac.tb-cdn.pw/media"))
        let fresh = try XCTUnwrap(URL(string: "https://fixture-b.eu.tb-cdn.pw/media"))
        let hash = String(repeating: "a", count: 40)
        let size: Int64 = 536_870_912
        var identity = PlaybackIdentity(itemID: "fixture", mediaType: .series, title: "Episode",
                                        season: 1, episode: 3, resumeSeconds: 450)
        identity.cacheKey = NvpDaemonClient.cacheKey(hash: hash, fileIdx: 7, size: size)
        identity.debridLinkKey = DebridResolveKey.make(hash: hash, fileIdx: 7, season: 1, episode: 3, account: account)
        identity.debridFileBytes = size
        identity.cloudCaptions = CloudCaptionSource(torrentID: "42", videoID: 7, account: owner, knownFiles: nil)

        func target(_ torrent: String, _ file: Int, owner: String = "fixture") -> LinkRenewalTarget? {
            EmbeddedPlaybackSession.renewalTarget(identity: identity, cacheKey: identity.cacheKey, url: previous,
                torrentID: torrent, fileID: file, torboxKey: owner, profile: profile, direct: false, quickStart: false)
        }
        XCTAssertNil(target("42", 8), "Same title and size cannot stand in for the provider file")
        XCTAssertNil(target("43", 7))
        XCTAssertNil(target("42", 7, owner: "another fixture"))
        let verified = try XCTUnwrap(target("42", 7))
        XCTAssertEqual(verified.sizeBytes, size)
        XCTAssertEqual(verified.resolveKey, identity.debridLinkKey)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let recorder = Recorder()
        let stored = expectation(description: "Renewal installed and recorded")
        let environment = LinkRenewalEnvironment(
            mint: { torrent, file, avoid in
                await recorder.add(.mint(torrent, file, avoid))
                return fresh
            },
            currentAccount: { owner },
            currentProfile: { profile },
            renew: { key, url in await recorder.add(.renew(key, url)); return true },
            swap: { _, _ in await recorder.add(.swap); return false },
            remember: { value, url, _ in
                await recorder.add(.remember(value, url))
                stored.fulfill()
            },
            stats: { nil }, events: { AsyncStream { $0.finish() } }, now: { now })
        let renewer = PlaybackLinkRenewer(target: verified, url: previous,
            mintedAt: now.addingTimeInterval(-LinkRenewalPolicy.renewAge),
            environment: environment, measurements: CDNHostMeasurements())
        defer { renewer.stop() }
        renewer.update(.init(ready: true, paused: true))
        renewer.evaluate()
        XCTAssertFalse(renewer.renewing)
        renewer.update(.init(ready: true, seeking: true))
        renewer.evaluate()
        XCTAssertFalse(renewer.renewing)
        renewer.update(.init(ready: true))
        await fulfillment(of: [stored], timeout: 2)
        renewer.evaluate()
        let steps = await recorder.steps
        XCTAssertEqual(steps, [.mint("42", 7, nil), .renew(verified.cacheKey, fresh.absoluteString),
                               .remember(verified, fresh)])
        XCTAssertEqual(renewer.mints, 1)
        XCTAssertEqual(renewer.renewals, 1)
        XCTAssertEqual(renewer.lastOutcome, .renewed(.expiring))
        XCTAssertEqual(renewer.currentHost, fresh.host)
    }
}
