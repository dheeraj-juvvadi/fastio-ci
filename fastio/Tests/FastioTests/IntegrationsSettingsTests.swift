import Foundation
import Testing
@testable import Fastio

struct IntegrationsSettingsTests {
    @Test func usernamesAllowClearAndRejectPathsWhitespaceAndLongInput() {
        #expect(LetterboxdUsernameDraft.accepts(""))
        #expect(LetterboxdUsernameDraft.accepts("  film_Fan-12\n"))
        #expect(LetterboxdUsernameDraft.accepts(String(repeating: "a", count: 64)))
        #expect(!LetterboxdUsernameDraft.accepts(String(repeating: "a", count: 65)))
        #expect(!LetterboxdUsernameDraft.accepts("https://letterboxd.com/profile"))
        #expect(!LetterboxdUsernameDraft.accepts("a b"))
        #expect(!LetterboxdUsernameDraft.accepts("../rss"))
    }

    @Test func onlyAnOAuthSessionCanExposeTheScrobbleSwitch() {
        for provider in TrackingProviderId.allCases {
            let connected = IntegrationsTrackerState(provider: provider, authenticated: true,
                                                      hasAPIKey: false, hasClient: true, enabled: false)
            #expect(connected == .connected(enabled: false))
            let missing = IntegrationsTrackerState(provider: provider, authenticated: false,
                                                    hasAPIKey: false, hasClient: false, enabled: true)
            #expect(missing == (provider == .mdblist ? .disconnected : .needsKeys))
            let ready = IntegrationsTrackerState(provider: provider, authenticated: false,
                                                  hasAPIKey: false, hasClient: true, enabled: false)
            #expect(ready == .disconnected)
        }
        let keyOnly = IntegrationsTrackerState(provider: .mdblist, authenticated: false,
                                                hasAPIKey: true, hasClient: true, enabled: true)
        #expect(keyOnly == .readOnly)
    }

    @Test func upNextFollowsBothModesAndTheActualPlaybackBounds() {
        var preferences = UpNextPreferences()
        #expect(IntegrationsTrackerState.upNext(preferences) == "99%")
        preferences.percentage = 60
        #expect(IntegrationsTrackerState.upNext(preferences) == "97%")
        preferences.mode = .minutes
        preferences.minutes = 2
        #expect(IntegrationsTrackerState.upNext(preferences) == "2 min left")
        preferences.minutes = -1
        #expect(IntegrationsTrackerState.upNext(preferences) == "0 min left")
    }

    @Test func debridOmitsUnknownCountsAndInvalidQuotas() {
        var facts = IntegrationsDebridFacts()
        #expect(facts.usage == nil)
        #expect(facts.cache == nil)
        #expect(facts.planFact(now: .now) == nil)
        facts.bytes = -1
        facts.active = 4
        facts.capacity = 3
        #expect(facts.usage == "4 active")
        facts.capacity = 10
        #expect(facts.usage == "4 of 10 slots active")
        facts.checked = 4
        facts.cached = 5
        #expect(facts.cache == nil)
        facts.cached = 0
        #expect(facts.cache == "0 of 4 cached on the last check")
    }

    @MainActor @Test func debridMeasurementsStayInTheOriginalProfileAndCanBeCleared() {
        let first = UUID()
        let scope = CloudLibraryScope(profile: first, settings: DebridSettings())
        let other = CloudLibraryScope(profile: UUID(), settings: DebridSettings())
        let diagnostics = IntegrationsDebridDiagnostics()
        diagnostics.validated(DebridAccount(planName: "Pro", downloadedBytes: 1500), scope: scope)
        diagnostics.checked(["first": true, "second": false, "third": true], scope: scope)
        #expect(diagnostics.facts(for: scope).checked == 3)
        #expect(diagnostics.facts(for: scope).cached == 2)
        #expect(diagnostics.facts(for: scope).plan == "Pro")
        #expect(diagnostics.facts(for: scope).bytes == 1500)
        #expect(diagnostics.facts(for: other) == IntegrationsDebridFacts())
        diagnostics.clear(profile: first)
        #expect(diagnostics.facts(for: scope) == IntegrationsDebridFacts())
    }
}
