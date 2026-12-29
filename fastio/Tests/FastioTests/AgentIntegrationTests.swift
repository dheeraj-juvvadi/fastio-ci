import Combine
import FastioControlKit
import Foundation
import XCTest
@testable import Fastio

@MainActor final class AgentIntegrationTests: XCTestCase {
    func testOfflineCatalogueMatchesRouterAndValidatesEveryField() {
        XCTAssertEqual(AgentRouter.commands.map(\.name), ControlCatalog.entries.map(\.name))
        for entry in ControlCatalog.entries {
            XCTAssertTrue(JSONSerialization.isValidJSONObject(entry.manifest))
            XCTAssertNotNil(entry.problem(["unrecognized": false]), entry.name)
            let values = Dictionary(uniqueKeysWithValues: entry.parameters.map { ($0.key, $0.kind) })
            XCTAssertEqual(values.count, entry.parameters.count)
            for arg in entry.parameters {
                XCTAssertFalse(arg.accepts(NSNull()), entry.name)
                if arg.kind == "number" || arg.kind == "integer" {
                    XCTAssertFalse(arg.accepts(true))
                    XCTAssertFalse(arg.accepts(Double.infinity))
                }
                if arg.kind == "boolean" { XCTAssertFalse(arg.accepts(NSNumber(value: 1))) }
            }
        }
        XCTAssertNotNil(ControlCatalog.byName["player.seek"]?.problem(["by": 2, "seconds": 2]))
        XCTAssertNil(ControlCatalog.byName["player.seek"]?.problem(["by": -4]))
        XCTAssertNotNil(ControlCatalog.byName["search"]?.problem(["query": "North", "limit": 2.1]))
    }

    func testAccessEndsAtDeadlineOrWhenScopeChanges() {
        let now = ContinuousClock.now
        let profile = UUID()
        let grant = AgentGrant(profile: profile, access: .control, duration: .quarterHour, now: now)
        XCTAssertTrue(grant.permits(grant.id, profile: profile, now: now + .seconds(899)))
        XCTAssertFalse(grant.permits(grant.id, profile: profile, now: now + .seconds(900)))
        XCTAssertFalse(grant.permits(grant.id, profile: UUID(), now: now))
        XCTAssertFalse(grant.permits(UUID(), profile: profile, now: now))
        XCTAssertFalse(grant.permits(grant.id, profile: nil, now: now))
        let disabled = AgentGrant(profile: profile, access: .off, duration: .session)
        XCTAssertFalse(disabled.permits(disabled.id, profile: profile))
    }

    func testStrictIntegersAndBooleans() throws {
        for value in [1.5, -Double.greatestFiniteMagnitude, 1e22] {
            let request = AgentRequest(id: "", command: "search", args: ["limit": value])
            XCTAssertThrowsError(try request.optionalInt("limit"))
        }
        XCTAssertThrowsError(try AgentRequest.parse(Data(#"{"v":true,"cmd":"state"}"#.utf8)))
        XCTAssertThrowsError(try AgentRequest(id: "a", command: "play", args: ["saved": 1]).bool("saved"))
        XCTAssertEqual(AgentMedia.identifier("movie/tt333"), "movie/tt333")
        XCTAssertEqual(AgentMedia.identifier("movie/https://example.invalid/movie.mp4?a=b"), "")
        XCTAssertEqual(AgentMedia.identifier("movie/magnet:?foo"), "")
        XCTAssertTrue(Set(AgentPreferences.keys).count == AgentPreferences.keys.count)
        for name in ["agent", "control", "password", "secret", "url", "path", "upload", "account", "profile"] {
            XCTAssertFalse(AgentPreferences.keys.contains { $0.lowercased().contains(name) }, name)
        }
    }

    func testThemePreviewIsAtomicAndReversible() throws {
        let original = AppearanceSettings()
        let next = try AgentPreferences.applying(AgentRequest(id: "a", command: "theme.set", args: [
            "interface": "nuvio", "colors": ["#AABBCC", "ff1111", "FFFFFF"], "navigation": "topBar",
            "glow": false, "sounds": false]), to: original)
        XCTAssertTrue(next.activeAMOLED)
        XCTAssertEqual(next.desktopNavigationLayout, .topBar)
        XCTAssertEqual(next.activeCustomAccentColors, ["AABBCC", "FF1111", "FFFFFF"])
        XCTAssertFalse(next.activeNavBarGlow)
        XCTAssertFalse(next.controllerNavigationSounds)
        XCTAssertEqual(next.themePreset, original.themePreset)
        XCTAssertNotEqual(next, original)
        for broken: [String: Any] in [["colors": ["000000","FFFFFF"]], ["colors": ["abc"]],
                                    ["colors": ["FFFFFF"], "preset": "red"], ["style": "nonsense"],
                                    ["preset": "nonsense"], ["amoled": 1]] {
            XCTAssertThrowsError(try AgentPreferences.applying(AgentRequest(id: "a", command: "theme.set", args: broken), to: original))
        }
    }

    func testStateWaitIsEventDrivenAndCanBeCancelled() async throws {
        let signal = PassthroughSubject<Int, Never>()
        var count = 0, done = false
        let waiter = Task { @MainActor in
            try await AgentWait.until(signal, timeout: 1) { count += 1; return done }
        }
        try await Task.sleep(for: .milliseconds(110))
        XCTAssertLessThanOrEqual(count, 2)
        done = true
        signal.send(1)
        let result = try await waiter.value
        XCTAssertTrue(result)
        let second = Task { @MainActor in try await AgentWait.until(signal, timeout: 30) { false } }
        try await Task.sleep(for: .milliseconds(20))
        second.cancel()
        do { _ = try await second.value; XCTFail("Expected immediate cancellation") }
        catch is CancellationError {}
        let expired = try await AgentWait.until(signal, timeout: 0.02) { false }
        XCTAssertFalse(expired)
    }
}
