import XCTest
@testable import Fastio

@MainActor
final class ProfileSelectionTests: XCTestCase {
    func testExplicitChoiceFinishesPickerWithoutRememberingBetweenLaunches() {
        let profile = Profile(name: "Someone")
        XCTAssertFalse(AppGateView.mayEnter(profile: profile, confirmedID: nil, profileCount: 2, rememberLast: false))
        XCTAssertTrue(AppGateView.mayEnter(profile: profile, confirmedID: profile.id, profileCount: 2, rememberLast: false))
    }

    func testLockedProfilesRequireTheirOwnSessionConfirmation() {
        for profile in [Profile(name: "Local", pin: "1234"),
                        Profile(name: "Account", profileIndex: 2, pinEnabled: true)] {
            XCTAssertFalse(AppGateView.mayEnter(profile: profile, confirmedID: UUID(), profileCount: 1, rememberLast: true))
            XCTAssertTrue(AppGateView.mayEnter(profile: profile, confirmedID: profile.id, profileCount: 2, rememberLast: false))
        }
    }

    func testAccountOnlyLockCannotBeUnlockedByLocalPINVerification() throws {
        let source = Profile(name: "Account", profileIndex: 2, pinEnabled: true)
        let profile = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(source))
        XCTAssertTrue(profile.isLocked)
        XCTAssertFalse(profile.verify(pin: "1234"))
    }

    func testStandardAvatarCatalogUsesConfiguredStorageAndFiltersInactiveRows() throws {
        let data = Data(#"[{"id":"owl","storage_path":"birds/owl.png"},{"id":"gone","storage_path":"old.png","is_active":false},{"id":"invalid","storage_path":"../file"},{"id":"owl","storage_path":"birds/owl.png"}]"#.utf8)
        let items = try ProfileAvatarOption.decode(data, base: URL(string: "https://example.test")!)
        XCTAssertEqual(items.map(\.id), ["owl"])
        XCTAssertEqual(items.first?.url.absoluteString, "https://example.test/storage/v1/object/public/avatars/birds/owl.png")
    }

    func testLegacyLocalProfileWithRemovedPINIsStillAccessible() {
        let legacy = Profile(name: "Formerly locked", pinEnabled: true)
        XCTAssertFalse(legacy.isLocked)
        XCTAssertTrue(AppGateView.mayEnter(profile: legacy, confirmedID: nil, profileCount: 1, rememberLast: true))
    }

    func testLocalPINChangesKeepPersistedStateConsistent() {
        var profile = Profile(name: "Local")
        profile.setPIN("4321")
        XCTAssertTrue(profile.pinEnabled)
        XCTAssertTrue(profile.verify(pin: "4321"))
        XCTAssertFalse(profile.verify(pin: "1234"))
        profile.setPIN(nil)
        XCTAssertFalse(profile.isLocked)
        XCTAssertFalse(profile.pinEnabled)
    }
}
