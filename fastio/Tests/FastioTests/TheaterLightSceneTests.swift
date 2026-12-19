import Foundation
import Testing
@testable import Fastio

/// Synthetic snapshots only. No transport, credentials or device dependencies.
struct TheaterLightSceneTests {
    private typealias Scene = TheaterLightScene
    private let owner = Scene.Playback(sessionID: UUID(), profileID: UUID(), pairedBridgeID: UUID())
    private let room = UUID()
    private let left = UUID()
    private let right = UUID()

    private func selection(ceiling: Double = 18) -> Scene.Selection {
        .init(enabled: true, profileID: owner.profileID, bridgeID: owner.pairedBridgeID,
              roomID: room, lightIDs: [left, right], ceilingPercent: ceiling)
    }

    private func sample(_ light: UUID, _ level: Double?, on: Bool = true,
                        roomID: UUID? = nil, bridgeID: UUID? = nil, revision: UUID? = UUID()) -> Scene.Sample {
        .init(bridgeID: bridgeID ?? owner.pairedBridgeID, roomID: roomID ?? room,
              lightID: light, isOn: on, brightnessPercent: level, revision: revision)
    }

    private func make() throws -> Scene {
        try #require(Scene(selection: selection(), playback: owner))
    }

    @Test func noImplicitPairingConsentOrWildcard() {
        let off = Scene.Selection(profileID: owner.profileID, bridgeID: owner.pairedBridgeID,
                                  roomID: room, lightIDs: [left], ceilingPercent: 18)
        let empty = Scene.Selection(enabled: true, profileID: owner.profileID, bridgeID: owner.pairedBridgeID,
                                    roomID: room, lightIDs: [], ceilingPercent: 18)
        let otherProfile = Scene.Playback(sessionID: owner.sessionID, profileID: UUID(),
                                          pairedBridgeID: owner.pairedBridgeID)
        let otherBridge = Scene.Playback(sessionID: owner.sessionID, profileID: owner.profileID,
                                         pairedBridgeID: UUID())
        #expect(Scene(selection: off, playback: owner) == nil)
        #expect(Scene(selection: empty, playback: owner) == nil)
        #expect(Scene(selection: selection(), playback: nil) == nil)
        #expect(Scene(selection: selection(), playback: otherProfile) == nil)
        #expect(Scene(selection: selection(), playback: otherBridge) == nil)
        for value in [Double.nan, .infinity, -.infinity, 0, -1, 100.1] {
            #expect(Scene(selection: selection(ceiling: value), playback: owner) == nil)
        }
    }

    @Test func onlySelectedLightsOnThePairedBridgeInTheApprovedRoom() throws {
        var scene = try make()
        let stranger = sample(UUID(), 81)
        let moved = sample(right, 70, roomID: UUID())
        let otherBridge = sample(left, 39, bridgeID: UUID())
        let first = sample(left, 62.5)
        let requests = [stranger, moved, otherBridge, first, first].compactMap { scene.dim($0, during: owner) }
        #expect(requests == [Scene.Adjustment(expected: first, brightnessPercent: 18)])
    }

    @Test func neverBrightenWakeOrRetryUnavailableLights() throws {
        let ineligible = [sample(left, 59, on: false), sample(left, nil), sample(left, 0),
                          sample(left, 8), sample(left, 18), sample(left, .nan),
                          sample(left, .infinity), sample(left, 101), sample(left, 50, revision: nil)]
        for current in ineligible {
            var scene = try make()
            let dim = scene.dim(current, during: owner)
            let later = scene.dim(sample(left, 92), during: owner)
            #expect(dim == nil)
            #expect(later == nil)
        }
    }

    @Test func partialSuccessRestoresOnlyTheConfirmedLampExactlyOnce() throws {
        var scene = try make()
        let leftBefore = sample(left, 61.75)
        let leftAfter = sample(left, 18)
        let rightAfter = sample(right, 18)
        _ = scene.dim(leftBefore, during: owner)
        _ = scene.dim(sample(right, 43), during: owner)
        scene.confirm(leftAfter, during: owner)
        let current = [rightAfter, leftAfter]
        let restore = scene.finish(sessionID: owner.sessionID, access: owner, current: current)
        #expect(restore == [Scene.Adjustment(expected: leftAfter, brightnessPercent: 61.75)])
        scene.confirm(rightAfter, during: owner)
        let late = scene.finish(sessionID: owner.sessionID, access: owner, current: current)
        let repeated = scene.dim(leftBefore, during: owner)
        #expect(late.isEmpty)
        #expect(repeated == nil)
    }

    @Test func restoreUsesEachLampsOwnSnapshotRegardlessOfReadOrder() throws {
        var scene = try make()
        let leftAfter = sample(left, 18)
        let rightAfter = sample(right, 18)
        _ = scene.dim(sample(left, 33.5), during: owner)
        _ = scene.dim(sample(right, 97), during: owner)
        scene.confirm(rightAfter, during: owner)
        scene.confirm(leftAfter, during: owner)
        let restore = scene.finish(sessionID: owner.sessionID, access: owner,
                                   current: [rightAfter, sample(UUID(), 18), leftAfter])
        #expect(restore == [
            Scene.Adjustment(expected: rightAfter, brightnessPercent: 97),
            Scene.Adjustment(expected: leftAfter, brightnessPercent: 33.5)
        ])
    }

    @Test func manualChangeEvenBackToTheSameBrightnessWins() throws {
        var scene = try make()
        let leftAfter = sample(left, 18)
        let rightAfter = sample(right, 18)
        _ = scene.dim(sample(left, 29), during: owner)
        _ = scene.dim(sample(right, 86), during: owner)
        scene.confirm(leftAfter, during: owner)
        scene.confirm(rightAfter, during: owner)
        let freshRead = [sample(left, 18), rightAfter]
        let restore = scene.finish(sessionID: owner.sessionID, access: owner, current: freshRead)
        #expect(restore == [Scene.Adjustment(expected: rightAfter, brightnessPercent: 86)])
    }

    @Test func relinquishDuringWriteOrAfterAcknowledgementIsPermanent() throws {
        var scene = try make()
        let first = sample(left, 18)
        let second = sample(right, 18)
        _ = scene.dim(sample(left, 93), during: owner)
        _ = scene.dim(sample(right, 36), during: owner)
        scene.relinquish(lightID: left, during: owner)
        scene.confirm(first, during: owner)
        scene.confirm(second, during: owner)
        scene.relinquish(lightID: right, during: owner)
        let restore = scene.finish(sessionID: owner.sessionID, access: owner, current: [first, second])
        #expect(restore.isEmpty)
    }

    @Test func inconsistentConfirmationCannotClaimALamp() throws {
        let original = sample(left, 66)
        for readback in [sample(left, 19), sample(left, 18, on: false),
                         sample(left, 18, roomID: UUID()), sample(left, 18, revision: nil),
                         sample(left, 18, revision: original.revision)] {
            var scene = try make()
            _ = scene.dim(original, during: owner)
            scene.confirm(readback, during: owner)
            let restore = scene.finish(sessionID: owner.sessionID, access: owner, current: [readback])
            #expect(restore.isEmpty)
        }
    }

    @Test func ambiguousStaleMovedOrMissingObservationsCannotRestore() throws {
        let applied = sample(left, 18)
        let current: [[Scene.Sample]] = [
            [], [applied, applied], [applied, sample(left, 62)], [sample(left, 36)],
            [sample(left, 18, on: false, revision: applied.revision)],
            [sample(left, 18, roomID: UUID(), revision: applied.revision)],
            [sample(left, 18, bridgeID: UUID(), revision: applied.revision)],
            [sample(left, nil)], [sample(left, 18, revision: nil)]
        ]
        for observed in current {
            var scene = try make()
            _ = scene.dim(sample(left, 45), during: owner)
            scene.confirm(applied, during: owner)
            let restore = scene.finish(sessionID: owner.sessionID, access: owner, current: observed)
            #expect(restore.isEmpty)
        }
    }

    @Test func changingProfileOrPairingPreventsRestorationEvenWithTheSameSessionID() throws {
        let otherProfile = Scene.Playback(sessionID: owner.sessionID, profileID: UUID(),
                                          pairedBridgeID: owner.pairedBridgeID)
        let otherBridge = Scene.Playback(sessionID: owner.sessionID, profileID: owner.profileID,
                                         pairedBridgeID: UUID())
        for replacement in [otherProfile, otherBridge] {
            var scene = try make()
            let applied = sample(left, 18)
            _ = scene.dim(sample(left, 47), during: owner)
            scene.confirm(applied, during: owner)
            let restore = scene.finish(sessionID: owner.sessionID, access: replacement, current: [applied])
            let stale = scene.finish(sessionID: owner.sessionID, access: owner, current: [applied])
            #expect(restore.isEmpty)
            #expect(stale.isEmpty)
        }
    }

    @Test func staleSessionCannotChangeStateAndRevocationEndsTheScene() throws {
        var scene = try make()
        let other = Scene.Playback(sessionID: UUID(), profileID: owner.profileID,
                                   pairedBridgeID: owner.pairedBridgeID)
        let previous = sample(left, 46)
        let applied = sample(left, 18)
        let stale = scene.dim(previous, during: other)
        let allowed = scene.dim(previous, during: owner)
        #expect(stale == nil)
        #expect(allowed != nil)
        scene.confirm(applied, during: owner)
        scene.relinquish(lightID: left, during: other)
        let foreignStop = scene.finish(sessionID: other.sessionID, access: other, current: [applied])
        #expect(foreignStop.isEmpty)
        let restore = scene.finish(sessionID: owner.sessionID, access: owner, current: [applied])
        #expect(restore == [Scene.Adjustment(expected: applied, brightnessPercent: 46)])

        var revoked = try make()
        _ = revoked.dim(previous, during: owner)
        revoked.confirm(applied, during: owner)
        let denied = revoked.finish(sessionID: owner.sessionID, access: nil, current: [applied])
        let retries = revoked.finish(sessionID: owner.sessionID, access: owner, current: [applied])
        #expect(denied.isEmpty)
        #expect(retries.isEmpty)
    }
}
