import Foundation

/// Offline policy only. Nothing here pairs, stores credentials or sends a
/// command. IDs and observation revisions belong to the app. A future
/// verified adapter must check each expectation again at dispatch.
struct TheaterLightScene {
    struct Selection {
        var enabled = false
        let profileID: UUID
        let bridgeID: UUID
        let roomID: UUID
        /// A room choice freezes its explicitly approved members. Empty is never "all".
        let lightIDs: Set<UUID>
        let ceilingPercent: Double
    }

    /// Supplied only for a playing session with a verified local pairing.
    struct Playback: Equatable {
        let sessionID: UUID
        let profileID: UUID
        let pairedBridgeID: UUID
    }

    struct Sample: Equatable {
        let bridgeID: UUID
        let roomID: UUID
        let lightID: UUID
        let isOn: Bool
        /// Missing for unsupported, unreachable or unreadable lights.
        let brightnessPercent: Double?
        /// Keep the same revision across unchanged reads. Rotate on any
        /// change, including colour, power and changes back to a prior value.
        /// Missing continuity must be reported as nil.
        let revision: UUID?
    }

    /// An edit affects brightness alone, never power or colour.
    struct Adjustment: Equatable {
        let expected: Sample
        let brightnessPercent: Double
    }

    private enum State {
        case selected
        case pending(revision: UUID, brightness: Double)
        case owned(restore: Adjustment)
    }

    private let owner: Playback
    private let roomID: UUID
    private let ceiling: Double
    private var lights: [UUID: State]

    init?(selection: Selection, playback: Playback?) {
        guard selection.enabled, let playback,
              selection.profileID == playback.profileID,
              selection.bridgeID == playback.pairedBridgeID,
              !selection.lightIDs.isEmpty, selection.ceilingPercent.isFinite,
              (1.0...100.0).contains(selection.ceilingPercent) else { return nil }
        owner = playback
        roomID = selection.roomID
        ceiling = selection.ceilingPercent
        lights = Dictionary(uniqueKeysWithValues: selection.lightIDs.map { ($0, State.selected) })
    }

    /// One attempt per selected lamp. An initially dark lamp must stay under
    /// the viewer's control even if they turn it on while the film is playing.
    mutating func dim(_ current: Sample, during playback: Playback) -> Adjustment? {
        guard owner == playback, current.bridgeID == owner.pairedBridgeID,
              case .selected? = lights[current.lightID] else { return nil }
        lights[current.lightID] = nil
        guard current.roomID == roomID, current.isOn, let revision = current.revision,
              let value = current.brightnessPercent, value.isFinite, value > ceiling, value <= 100 else { return nil }
        lights[current.lightID] = .pending(revision: revision, brightness: value)
        return Adjustment(expected: current, brightnessPercent: ceiling)
    }

    /// Call only after a write is positively attributed to this session and
    /// read back. A timeout, partial result or ambiguous acknowledgement
    /// never grants restoration rights.
    mutating func confirm(_ applied: Sample, during playback: Playback) {
        guard owner == playback, applied.bridgeID == owner.pairedBridgeID,
              case let .pending(previousRevision, original)? = lights[applied.lightID] else { return }
        lights[applied.lightID] = nil
        guard applied.roomID == roomID, applied.isOn, applied.brightnessPercent == ceiling,
              let revision = applied.revision, revision != previousRevision else { return }
        lights[applied.lightID] = .owned(restore: Adjustment(expected: applied, brightnessPercent: original))
    }

    /// Also use for an observation gap, failed write or manual change while
    /// an acknowledgement is in flight. A late reply cannot reclaim the lamp.
    mutating func relinquish(lightID: UUID, during playback: Playback) {
        guard playback == owner else { return }
        lights[lightID] = nil
    }

    /// Restore once from fresh, unambiguous observations. Missing lights,
    /// changed state, lost access and stale sessions all produce no write.
    mutating func finish(sessionID: UUID, access: Playback?, current: [Sample]) -> [Adjustment] {
        guard sessionID == owner.sessionID else { return [] }
        defer { lights.removeAll() }
        guard access == owner, !lights.isEmpty else { return [] }
        var counts: [UUID: Int] = [:]
        for sample in current where sample.bridgeID == owner.pairedBridgeID {
            counts[sample.lightID, default: 0] += 1
        }
        return current.compactMap { sample in
            guard counts[sample.lightID] == 1,
                  case let .owned(restore)? = lights[sample.lightID],
                  sample == restore.expected else { return nil }
            return restore
        }
    }
}
