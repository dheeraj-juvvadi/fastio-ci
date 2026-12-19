import XCTest
@testable import Fastio

final class ProfilePickerTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testDesktopMatchesApprovedFiveTileCentres() {
        let grid = ProfilePickerLayout(width: 1440, height: 900, count: 5)
        XCTAssertEqual(grid.columns, 5)
        XCTAssertEqual(grid.rows, 1)
        XCTAssertEqual(grid.diameter, 120)
        XCTAssertEqual(grid.top, 250)
        XCTAssertEqual((0..<5).map { grid.centerX(at: $0) + 720 }, [288, 504, 720, 936, 1152])
    }

    func testLayoutsStayInsideNarrowAndShortWindows() {
        for width: CGFloat in [240, 320, 390, 600, 768, 900, 1024, 1440] {
            for count in 1...Profile.maxProfiles {
                let grid = ProfilePickerLayout(width: width, height: 360, count: count)
                XCTAssertGreaterThanOrEqual(grid.top, 16)
                XCTAssertGreaterThanOrEqual(grid.cellWidth, grid.diameter + 10)
                XCTAssertGreaterThanOrEqual(grid.cellWidth, 112)
                XCTAssertLessThanOrEqual(grid.pitch * CGFloat(grid.columns), width)
                for index in 0..<count {
                    XCTAssertLessThanOrEqual(abs(grid.centerX(at: index)) + grid.cellWidth / 2, width / 2)
                    for direction in [ProfilePickerLayout.Direction.left, .right, .up, .down] {
                        let next = grid.move(from: index, toward: direction)
                        XCTAssertTrue(next.map { (0..<count).contains($0) } ?? false)
                    }
                }
            }
        }
    }

    func testArrowsUseTheVisibleRowsAndDoNotWrapAcrossAnEdge() {
        let grid = ProfilePickerLayout(width: 390, height: 844, count: 5)
        XCTAssertEqual(grid.columns, 2)
        XCTAssertEqual(grid.rows, 3)
        XCTAssertEqual(grid.centerX(at: 4), 0)
        XCTAssertEqual(grid.move(from: 1, toward: .down), 3)
        XCTAssertEqual(grid.move(from: 3, toward: .down), 4)
        XCTAssertEqual(grid.move(from: 4, toward: .down), 4)
        XCTAssertEqual(grid.move(from: 1, toward: .right), 1)
        XCTAssertEqual(grid.move(from: 2, toward: .left), 2)
        XCTAssertEqual(grid.move(from: 2, toward: .up), 0)
        XCTAssertNil(grid.move(from: -1, toward: .left))
        XCTAssertNil(grid.move(from: 5, toward: .right))
    }

    func testShortcutOrderFollowsTheProfilesAndNeverTargetsAdd() {
        let profiles = [Profile(name: "Mira"), Profile(name: "Leon")]
        XCTAssertEqual(ProfilePickerState.shortcut("2", profiles: profiles), .profile(profiles[1].id))
        XCTAssertEqual(ProfilePickerState.shortcut("1", profiles: Array(profiles.reversed())), .profile(profiles[1].id))
        for input in ["", "0", "01", "3", "E", " 1", "1 "] {
            XCTAssertNil(ProfilePickerState.shortcut(input, profiles: profiles))
        }
    }

    func testAddAppearsUntilTheLimitAndStaleSelectionsAreRepaired() {
        var state = ProfilePickerState()
        state.reconcile([], active: nil)
        XCTAssertEqual(state.selection, .add)
        XCTAssertEqual(state.choose(.add, in: []), .create)
        let profiles = (1...Profile.maxProfiles).map { Profile(name: "Viewer \($0)") }
        state.reconcile(profiles, active: profiles[2].id)
        XCTAssertEqual(state.selection, .profile(profiles[2].id))
        XCTAssertFalse(ProfilePickerState.items(profiles).contains(.add))
        XCTAssertNil(state.choose(.add, in: profiles))
        XCTAssertEqual(ProfilePickerState.shortcut("6", profiles: profiles), .profile(profiles[5].id))
        state.reconcile([profiles[0]], active: profiles[2].id)
        XCTAssertEqual(state.selection, .profile(profiles[0].id))
        XCTAssertNil(state.choose(.profile(profiles[2].id), in: [profiles[0]]))
    }

    func testUnlockedProfilesKeepEditingDistinctFromEntry() {
        let profile = Profile(name: "Rina")
        var state = ProfilePickerState()
        XCTAssertEqual(state.choose(.profile(profile.id), in: [profile]), .enter(profile))
        state.editing = true
        XCTAssertEqual(state.choose(.profile(profile.id), in: [profile]), .edit(profile))
        XCTAssertNil(state.challenge)
    }

    func testLastUsedProtectedProfileRequiresVerificationForEntryAndEditing() throws {
        for profile in [Profile(name: "Mia", pin: "3210"),
                        Profile(name: "Leon", profileIndex: 2, pinEnabled: true)] {
            for editing in [false, true] {
                var state = ProfilePickerState()
                state.reconcile([profile], active: profile.id)
                state.editing = editing
                XCTAssertNil(state.choose(.profile(profile.id), in: [profile]))
                let attempt = try XCTUnwrap(state.challenge?.id)
                XCTAssertNil(state.complete(attempt, accepted: false, in: [profile]))
                XCTAssertEqual(state.challenge?.id, attempt)
                XCTAssertEqual(state.complete(attempt, accepted: true, in: [profile]),
                               editing ? .edit(profile) : .enter(profile))
                XCTAssertNil(state.complete(attempt, accepted: true, in: [profile]))
            }
        }
    }

    func testOldResponseCannotEnterAfterEscapeAndReselection() throws {
        let profile = Profile(name: "Rina", profileIndex: 4, pinEnabled: true)
        let other = Profile(name: "Ari")
        var state = ProfilePickerState()
        let profiles = [profile, other]
        XCTAssertNil(state.choose(.profile(profile.id), in: profiles))
        let old = try XCTUnwrap(state.challenge?.id)
        XCTAssertNil(state.choose(.profile(other.id), in: profiles))
        XCTAssertNil(state.choose(.add, in: profiles))
        state.cancelPIN()
        XCTAssertEqual(state.selection, .profile(profile.id))
        XCTAssertNil(state.choose(.profile(profile.id), in: profiles))
        let next = try XCTUnwrap(state.challenge?.id)
        XCTAssertNotEqual(old, next)
        XCTAssertNil(state.complete(old, accepted: true, in: profiles))
        XCTAssertEqual(state.challenge?.id, next)
        XCTAssertEqual(state.complete(next, accepted: true, in: profiles), .enter(profile))
    }

    func testRemovalOrReplacementInvalidatesAnOutstandingChallenge() throws {
        let original = Profile(name: "Ana", profileIndex: 2, pinEnabled: true)
        let replacement = Profile(id: original.id, name: "Ana", profileIndex: 3, pinEnabled: true)
        let unlocked = Profile(id: original.id, name: "Ana")
        for profiles in [[], [replacement], [unlocked]] {
            var state = ProfilePickerState()
            XCTAssertNil(state.choose(.profile(original.id), in: [original]))
            let attempt = try XCTUnwrap(state.challenge?.id)
            XCTAssertNil(state.complete(attempt, accepted: true, in: profiles))
            state.reconcile(profiles, active: nil)
            XCTAssertNil(state.challenge)
        }
    }

    func testLockoutRefreshKeepsThePromptButBlocksActivationUntilExpiry() throws {
        var profile = Profile(name: "Sal", profileIndex: 2, pinEnabled: true)
        var state = ProfilePickerState()
        XCTAssertNil(state.choose(.profile(profile.id), in: [profile]))
        let attempt = try XCTUnwrap(state.challenge?.id)
        profile.pinLockedUntil = now.addingTimeInterval(30)
        state.reconcile([profile], active: nil)
        XCTAssertEqual(state.challenge?.id, attempt)
        XCTAssertNil(state.complete(attempt, accepted: true, in: [profile], now: now))
        XCTAssertEqual(state.complete(attempt, accepted: true, in: [profile], now: now.addingTimeInterval(30)),
                       .enter(profile))
    }

    func testSecureInputKeepsTheExistingFourNumberRule() {
        XCTAssertEqual(ProfilePickerState.digits(" 0 1a2+34"), "0123")
        XCTAssertEqual(ProfilePickerState.digits("09"), "09")
        XCTAssertEqual(ProfilePickerState.digits("x"), "")
        XCTAssertEqual(ProfilePickerState.digits(""), "")
    }

    func testProtectedAndHiddenHistoryNeverCallTheReader() {
        let protected = Profile(name: "Rina", profileIndex: 1, pinEnabled: true)
        let hidden = Profile(name: "Mika")
        var preferences = HomePreferences()
        preferences.showContinueWatching = false
        let unexpected: (UUID) throws -> Data = { _ in
            XCTFail("Private history must not be read")
            return Data()
        }
        XCTAssertEqual(ProfilePickerProgress.caption(for: protected, home: nil, read: unexpected), .protected)
        XCTAssertEqual(ProfilePickerProgress.caption(for: hidden, home: preferences, read: unexpected).label, "Local profile")
    }

    func testCaptionUsesOnlyTheRequestedProfilesData() throws {
        let first = Profile(name: "Ari")
        let second = Profile(name: "Lia")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let documents = [
            first.id: try encoder.encode([entry("Gravity", position: 1200, duration: 5520)]),
            second.id: try encoder.encode([entry("Moon", position: 3000, duration: 5460)])
        ]
        let read: (UUID) throws -> Data = { try XCTUnwrap(documents[$0]) }
        XCTAssertEqual(ProfilePickerProgress.caption(for: first, home: nil, read: read).label, "Gravity · 1 h 12 m left")
        XCTAssertEqual(ProfilePickerProgress.caption(for: second, home: nil, read: read).label, "Moon · 41 m left")
    }

    func testCaptionSkipsCompletedDismissedUnstartedAndPlaceholderEntries() {
        var home = HomePreferences()
        home.dismissedEntries["Hidden"] = now
        var marked = entry("Done")
        marked.watched = true
        let excluded = [entry("Complete", position: 900, duration: 1000), entry("Hidden"),
                        entry("Empty", position: 0), entry("Short", duration: 100), marked]
        XCTAssertEqual(ProfilePickerProgress.summary(excluded, home: home), .empty)
        let older = entry("Older", age: 60)
        let active = entry("Arrival", position: 60, duration: 3660, age: 30)
        XCTAssertEqual(ProfilePickerProgress.summary([older] + excluded + [active], home: home).label,
                       "Arrival · 1 h left")
    }

    func testCaptionHandlesUnknownDurationMissingAndUnreadableDocuments() {
        let profile = Profile(name: "Mira")
        var remote = entry("Moon", position: 0, duration: 0)
        remote.remoteProgressPercent = 33
        XCTAssertEqual(ProfilePickerProgress.summary([remote], home: nil).label, "Moon · 33% watched")
        XCTAssertEqual(ProfilePickerProgress.summary([entry("Tenet", duration: 0)], home: nil).label, "Tenet · In progress")
        XCTAssertEqual(ProfilePickerProgress.caption(for: profile, home: nil) { _ in
            throw CocoaError(.fileReadNoSuchFile)
        }, .empty)
        XCTAssertEqual(ProfilePickerProgress.caption(for: profile, home: nil) { _ in Data("[".utf8) }.label,
                       "Progress unavailable")
    }

    private func entry(_ title: String, position: Double = 60, duration: Double = 1800,
                       age: TimeInterval = 0) -> WatchHistoryEntry {
        WatchHistoryEntry(id: title, itemID: title, mediaType: "movie", title: title,
                          positionSeconds: position, durationSeconds: duration, updatedAt: now.addingTimeInterval(-age))
    }
}
