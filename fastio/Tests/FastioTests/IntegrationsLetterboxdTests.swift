#if DEBUG
import Foundation
import Testing
@testable import Fastio

struct IntegrationsLetterboxdTests {
    private typealias Scope = LetterboxdIsolatedEditor.Scope
    private let profile = UUID()
    private let directory = URL(fileURLWithPath: "/synthetic/first/s", isDirectory: true)

    private func scope(enabled: Bool = true, viewOnly: Bool = false) -> Scope? {
        Scope(enabled: enabled, viewOnly: viewOnly, isolated: directory, override: directory,
              fixture: profile, active: profile, profiles: [profile])
    }

    @Test func ordinaryIsolationAndViewOnlyHostsCannotSave() {
        #expect(scope(enabled: false) == nil)
        #expect(scope(viewOnly: true) == nil)
        let noStore = Scope(enabled: true, viewOnly: false, isolated: nil, override: nil,
                            fixture: profile, active: profile, profiles: [profile])
        let noOverride = Scope(enabled: true, viewOnly: false, isolated: directory, override: nil,
                               fixture: profile, active: profile, profiles: [profile])
        #expect(noStore == nil)
        #expect(noOverride == nil)
    }

    @Test func requiresOneSyntheticProfileAndItsOwnStore() {
        let other = UUID()
        let second = URL(fileURLWithPath: "/synthetic/second/s", isDirectory: true)
        let foreign = Scope(enabled: true, viewOnly: false, isolated: directory, override: second,
                            fixture: profile, active: profile, profiles: [profile])
        let wrongProfile = Scope(enabled: true, viewOnly: false, isolated: directory, override: directory,
                                 fixture: profile, active: other, profiles: [other])
        let mixed = Scope(enabled: true, viewOnly: false, isolated: directory, override: directory,
                          fixture: profile, active: profile, profiles: [profile, other])
        #expect(foreign == nil)
        #expect(wrongProfile == nil)
        #expect(mixed == nil)
    }

    @Test func permissionIsCheckedAgainAgainstTheCurrentTrialAndOwner() throws {
        let expected = try #require(scope())
        let second = URL(fileURLWithPath: "/synthetic/second/s", isDirectory: true)
        let moved = Scope(enabled: true, viewOnly: false, isolated: second, override: second,
                          fixture: profile, active: profile, profiles: [profile])
        #expect(expected.accepts(scope(), owner: profile))
        #expect(!expected.accepts(scope(), owner: UUID()))
        #expect(!expected.accepts(scope(), owner: nil))
        #expect(!expected.accepts(scope(enabled: false), owner: profile))
        #expect(!expected.accepts(scope(viewOnly: true), owner: profile))
        #expect(!expected.accepts(moved, owner: profile))
    }
}
#endif
