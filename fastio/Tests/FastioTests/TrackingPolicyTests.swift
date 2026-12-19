import XCTest
@testable import Fastio

final class TrackingPolicyTests: XCTestCase {
    private func fixture(_ body: String, status: Int = 200) -> TrackingHTTPResponse {
        TrackingHTTPResponse(status: status, body: body, headers: [:], data: Data(body.utf8))
    }

    func testSimklDesktopPairingSessionUsesProviderLifetimeAndCadence() throws {
        let now = Date(timeIntervalSince1970: 42)
        let pin = try SimklClient.PairingCode(response: fixture(
            #"{"result":"OK","user_code":"AB-123","verification_uri":"https://simkl.com/pin","expires_in":600,"interval":7}"#
        ), now: now)
        XCTAssertEqual(pin.code, "AB-123")
        XCTAssertEqual(pin.page.absoluteString, "https://simkl.com/pin")
        XCTAssertEqual(pin.interval, 7)
        XCTAssertEqual(pin.expiresAt, now.addingTimeInterval(600))
    }

    func testSimklDesktopPairingDisallowsNonSimklVerificationPages() {
        XCTAssertThrowsError(try SimklClient.PairingCode(response: fixture(
            #"{"result":"OK","user_code":"ABC","verification_url":"https://simkl.com.example.invalid/pin"}"#
        )))
    }

    func testSimklDesktopPairingPollDistinguishesWaitingApprovalExpiryAndFailure() throws {
        XCTAssertNil(try SimklClient.PairingCode.token(in: fixture(#"{"result":"KO"}"#)))
        XCTAssertEqual(try SimklClient.PairingCode.token(in: fixture(#"{"result":"OK","access_token":"fixture-token"}"#)), "fixture-token")
        XCTAssertThrowsError(try SimklClient.PairingCode.token(in: fixture(#"{"result":"KO","device_code":"expired"}"#)))
        XCTAssertThrowsError(try SimklClient.PairingCode.token(in: fixture(#"{"result":"OK"}"#)))
        XCTAssertThrowsError(try SimklClient.PairingCode.token(in: fixture("unavailable", status: 503)))
    }

    @MainActor func testTrackerResumeRestoresLocalDurationAndAppliesRemotePercent() {
        let record = TrackingProgressRecord(contentId: "tt1234567", contentType: "movie", videoId: "tt1234567",
                                            progressPercent: 46, title: "A film")
        let local = WatchHistoryEntry(id: record.contentId, itemID: record.contentId, mediaType: "movie",
                                      title: record.contentId, positionSeconds: 50, durationSeconds: 2_000)
        let row = TrackingSyncService.resumeEntry(record, existing: local)
        XCTAssertEqual(row.title, "A film")
        XCTAssertEqual(row.positionSeconds, 920)
        XCTAssertEqual(row.durationSeconds, 2_000)
        let firstImport = TrackingSyncService.resumeEntry(record, existing: nil)
        XCTAssertEqual(firstImport.title, "A film")
        XCTAssertEqual(firstImport.percent, 46)
        XCTAssertEqual(firstImport.durationSeconds, 0)
    }

    @MainActor func testPollingWaitsBetweenAttemptsAndRejectsApprovalAfterSwitch() async throws {
        let start = Date(timeIntervalSince1970: 100)
        let code = try SimklClient.PairingCode(response: fixture(
            #"{"result":"OK","user_code":"ABC","verification_url":"https://simkl.com/pin","interval":3}"#
        ), now: start)
        var now = start
        var polls = 0
        let token = try await code.awaitApproval(checkOwner: {}, poll: {
            polls += 1
            return self.fixture(polls == 1 ? #"{"result":"KO"}"# : #"{"result":"OK","access_token":"fixture"}"#)
        }, now: { now }, wait: { now.addTimeInterval($0) })
        XCTAssertEqual(token, "fixture")
        XCTAssertEqual(now.timeIntervalSince(start), 6)

        var owner = true
        do {
            _ = try await code.awaitApproval(checkOwner: {
                if !owner { throw CancellationError() }
            }, poll: {
                owner = false
                return self.fixture(#"{"result":"OK","access_token":"old-profile"}"#)
            }, now: { now }, wait: { now.addTimeInterval($0) })
            XCTFail("An approval delivered after a profile switch must be discarded")
        } catch is CancellationError {}
    }

    func testNewestWinsPreservesLocalOnTieOrOlderRemote() {
        let local = Date(timeIntervalSince1970: 100)
        XCTAssertFalse(TrackingConflictPolicy.newest.accepts(remote: local, local: local))
        XCTAssertFalse(TrackingConflictPolicy.newest.accepts(remote: local.addingTimeInterval(-1), local: local))
        XCTAssertTrue(TrackingConflictPolicy.newest.accepts(remote: local.addingTimeInterval(1), local: local))
    }

    func testExplicitConflictChoicesOverrideTimestamps() {
        let old = Date(timeIntervalSince1970: 100), new = Date(timeIntervalSince1970: 200)
        XCTAssertFalse(TrackingConflictPolicy.local.accepts(remote: new, local: old))
        XCTAssertTrue(TrackingConflictPolicy.remote.accepts(remote: old, local: new))
    }

    @MainActor func testRemoteIdentityDoesNotExposeCredentials() {
        let state = TrackerAuthState(token: TrackerToken(accessToken: "private-token"))
        let profile = UUID()
        let identity = RemoteLibraryStore.identity(source: .trakt, profileID: profile, state: state)
        XCTAssertFalse(identity.contains("private-token"))
        XCTAssertNotEqual(identity, RemoteLibraryStore.identity(source: .trakt, profileID: UUID(), state: state))
        XCTAssertNotEqual(identity, RemoteLibraryStore.identity(source: .trakt, profileID: profile, state: nil))
    }
}
