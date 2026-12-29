import Foundation

/// Applies language-smart track choices once mpv knows a file's tracks, and
/// remembers the user's own mid-show changes per show/season.
///
/// One instance per playback session. Pure decisions live in
/// `TrackSelectionState` so they can be tested without mpv; this class only
/// owns its IPC connection. It observes `track-list`, `aid` and `sid` and does
/// no work between mpv events (no timers, no polling).
@MainActor
final class TrackAutoSelector {
    /// What the session needs to know, captured once at attach.
    struct Plan: Equatable, Sendable {
        var preferences: TrackLanguagePreferences
        /// Where user changes are remembered; nil means this session never reads or writes memory.
        var memory: MemoryKey?
    }
    struct MemoryKey: Equatable, Sendable {
        var itemID: String
        var season: Int?
        var profileID: UUID
    }

    private var ipc: MpvIPC?
    private var generation = UUID()
    private var state: TrackSelectionState?
    private var key: MemoryKey?
    private let memory: TrackChoiceMemory
    private let activeProfile: @MainActor () -> UUID?
    /// A deliberate audio or subtitle change by the viewer: never our own
    /// writes, mpv's initial pick, or a new file's tracks after a source switch.
    var onUserChange: (@MainActor (MpvTrack.Kind) -> Void)?

    /// True while attached and observing: the owner then takes deliberate
    /// changes from `onUserChange` instead of raw aid/sid values.
    var classifiesChanges: Bool { ipc != nil && state != nil }

    init(memory: TrackChoiceMemory = .shared,
         activeProfile: @escaping @MainActor () -> UUID? = { Settings.shared.activeProfileID }) {
        self.memory = memory
        self.activeProfile = activeProfile
    }

    /// Series only, only with a profile, and only while the profile allows it.
    nonisolated static func plan(identity: PlaybackIdentity, profileID: UUID?, settings: PlaybackSettings,
                                 device: [String] = Locale.preferredLanguages) -> Plan {
        let preferences = TrackLanguagePreferences(settings, device: device, original: identity.originalLanguage)
        guard identity.mediaType == .series, settings.rememberTrackChoices, let profileID else {
            return Plan(preferences: preferences, memory: nil)
        }
        return Plan(preferences: preferences,
                    memory: MemoryKey(itemID: identity.itemID, season: identity.season, profileID: profileID))
    }

    /// Maps one mpv IPC callback to a selector event; everything else is ignored
    /// before it reaches the main actor.
    nonisolated static func event(name: String, value: Any?) -> TrackSelectionState.Event? {
        switch name {
        case "track-list": return .tracks(MpvTrack.list(from: value))
        case "aid": return .audio(TrackSelectionState.propertyValue(value))
        case "sid": return .subtitle(TrackSelectionState.propertyValue(value))
        // A new file (quick-start switch) brings new track ids.
        case "end-file": return .fileEnded
        default: return nil
        }
    }

    func attach(plan: Plan, socketPath: String) {
        detach()
        let generation = self.generation
        state = TrackSelectionState(preferences: plan.preferences, remembering: plan.memory != nil)
        key = plan.memory
        if let key = plan.memory {
            let memory = self.memory
            Task { [weak self] in
                let remembered = await memory.remembered(itemID: key.itemID, season: key.season, profileID: key.profileID)
                guard let self, self.generation == generation else { return }
                // A profile switch while loading: never apply another profile's choices.
                self.run { $0.loaded(self.activeProfile() == key.profileID ? remembered : nil) }
            }
        } else {
            run { $0.loaded(nil) }
        }
        let connection = MpvIPC(path: socketPath)
        connection.onReady = { [weak connection] in
            for (index, property) in ["track-list", "aid", "sid"].enumerated() {
                connection?.command(["observe_property", 8_100 + index, property])
            }
        }
        connection.onEvent = { [weak self] name, value in
            guard let event = TrackAutoSelector.event(name: name, value: value) else { return }
            Task { @MainActor in
                guard let self, self.generation == generation else { return }
                self.run { $0.receive(event) }
                if let kind = self.state?.userChange { self.onUserChange?(kind) }
            }
        }
        connection.onClose = { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == generation else { return }
                self.detach()
            }
        }
        ipc = connection
        connection.start(deadline: Date().addingTimeInterval(5))
    }

    var availableTracks: [MpvTrack] {
        (state?.tracks ?? []).filter { $0.kind == .audio || $0.kind == .sub }
    }

    func choose(_ kind: MpvTrack.Kind, id: Int) -> Bool {
        guard let ipc, kind != .video,
              (kind == .sub && id == 0) || (id > 0 && availableTracks.contains { $0.id == id && $0.kind == kind })
        else { return false }
        ipc.command(["set_property", kind == .audio ? "aid" : "sid", id == 0 ? "no" : String(id)])
        return true
    }

    func detach() {
        generation = UUID()
        ipc?.close()
        ipc = nil
        state = nil
        key = nil
    }

    private func run(_ step: (inout TrackSelectionState) -> [TrackSelectionState.Action]) {
        guard var current = state else { return }
        let actions = step(&current)
        state = current
        for action in actions {
            switch action {
            case .set(let name, let value):
                ipc?.command(["set_property", name, value])
            case .remember(let change):
                // Only the profile that started this session may be written to.
                guard let key, activeProfile() == key.profileID else { continue }
                let memory = self.memory
                Task(priority: .utility) {
                    await memory.record(change, itemID: key.itemID, season: key.season, profileID: key.profileID)
                }
            }
        }
    }
}

/// The selector's decisions as a value type: events in, mpv writes and memory records out.
struct TrackSelectionState: Sendable {
    enum Event: Equatable, Sendable {
        case tracks([MpvTrack])
        case audio(String)
        case subtitle(String)
        case fileEnded
    }
    enum Action: Equatable, Sendable {
        case set(String, String)
        case remember(TrackChange)
    }

    let preferences: TrackLanguagePreferences
    let remembering: Bool
    /// Remembered choices, updated by the user's changes in this session
    /// (also when not remembering, so a source switch keeps them).
    private(set) var remembered: RememberedTracks?
    private var memoryReady = false
    private(set) var tracks: [MpvTrack] = []
    private var current: (aid: String?, sid: String?) = (nil, nil)
    /// Values we wrote and are waiting for mpv to echo; changes before the echo are not the user's.
    private var pending: (aid: String?, sid: String?) = (nil, nil)
    private(set) var applied = false
    /// What the viewer deliberately changed in the latest event (nil: nothing,
    /// or only our own write, mpv's initial pick or a new file's tracks).
    private(set) var userChange: MpvTrack.Kind?
    /// Subtitles could still improve: nothing suitable existed yet, or the remembered track is absent.
    private var subtitleMissing = false
    private var userChoseSubtitle = false
    /// A user pick whose track mpv reported before the new track list (a just-added
    /// caption): resolved when the list catches up.
    private var unresolved: (aid: String?, sid: String?) = (nil, nil)

    init(preferences: TrackLanguagePreferences, remembering: Bool) {
        self.preferences = preferences
        self.remembering = remembering
    }

    static func propertyValue(_ value: Any?) -> String {
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "auto" : "no" }
            return String(number.intValue)
        }
        return (value as? String) ?? "no"
    }

    mutating func loaded(_ remembered: RememberedTracks?) -> [Action] {
        userChange = nil
        // Nothing is chosen before this (apply waits for memory), so the store is the whole truth.
        self.remembered = remembered
        memoryReady = true
        return applyIfReady()
    }

    mutating func receive(_ event: Event) -> [Action] {
        userChange = nil
        switch event {
        case .fileEnded:
            // Keep mpv's last values and the choices made so far; wait for the
            // next file's track list before choosing again.
            guard applied else { return [] }
            applied = false
            tracks = []
            pending = (nil, nil)
            unresolved = (nil, nil)
            subtitleMissing = false
            userChoseSubtitle = false
            return []
        case .tracks(let list):
            let previous = tracks
            tracks = list
            if !applied { return applyIfReady() }
            if unresolved.aid != nil || unresolved.sid != nil { return resolveUserChoices() }
            // A subtitle that arrives later (addon/external) can satisfy preferences
            // or a remembered choice we couldn't meet at load, as long as the user hasn't picked one.
            if subtitleMissing, !userChoseSubtitle, list.filter({ $0.kind == .sub }) != previous.filter({ $0.kind == .sub }) {
                return applySubtitle()
            }
            return []
        case .audio(let value):
            let previous = current.aid
            current.aid = value
            if !applied { return applyIfReady() }
            if pending.aid != nil { if value == pending.aid { pending.aid = nil }; return [] }
            unresolved.aid = nil
            guard value != previous else { return [] }
            if value != "auto" { userChange = .audio }
            guard value != "no", value != "auto" else { return [] }
            guard let track = track(value, .audio) else { unresolved.aid = value; return [] }
            return choose(.audio(TrackDescriptor(track)))
        case .subtitle(let value):
            let previous = current.sid
            current.sid = value
            if !applied { return applyIfReady() }
            if pending.sid != nil { if value == pending.sid { pending.sid = nil }; return [] }
            guard value != previous else { return [] }
            if value != "auto" { userChange = .sub }
            userChoseSubtitle = true
            subtitleMissing = false
            unresolved.sid = nil
            if value == "no" { return choose(.subtitlesOff) }
            guard let track = track(value, .sub) else {
                if Int(value) != nil { unresolved.sid = value }
                return []
            }
            return chooseSubtitle(track)
        }
    }

    private mutating func chooseSubtitle(_ track: MpvTrack) -> [Action] {
        let descriptor = TrackDescriptor(track)
        // A dropped file with no language can't be found again in the next episode.
        guard descriptor.language != nil else { return [] }
        return choose(.subtitle(descriptor))
    }

    private mutating func resolveUserChoices() -> [Action] {
        var actions: [Action] = []
        if let value = unresolved.aid, let track = track(value, .audio) {
            unresolved.aid = nil
            actions += choose(.audio(TrackDescriptor(track)))
        }
        if let value = unresolved.sid, let track = track(value, .sub) {
            unresolved.sid = nil
            actions += chooseSubtitle(track)
        }
        return actions
    }

    /// Records a user change in the session, and in memory when remembering.
    private mutating func choose(_ change: TrackChange) -> [Action] {
        let next = change.applied(to: remembered ?? RememberedTracks())
        guard next != remembered else { return [] }
        remembered = next
        return remembering ? [.remember(change)] : []
    }

    private func track(_ value: String, _ kind: MpvTrack.Kind) -> MpvTrack? {
        guard let id = Int(value) else { return nil }
        return tracks.first { $0.id == id && $0.kind == kind }
    }

    private mutating func applyIfReady() -> [Action] {
        // Wait for mpv's own aid/sid too: writing a value mpv already has produces
        // no echo, and an unanswered write would hide the user's next change.
        guard !applied, memoryReady, current.aid != nil, current.sid != nil,
              tracks.contains(where: { $0.kind == .audio || $0.kind == .sub }) else { return [] }
        applied = true
        let pick = TrackLanguageMatcher.pick(tracks, preferences: preferences, remembered: remembered)
        var actions: [Action] = []
        if let audio = pick.audio { actions += write("aid", String(audio)) }
        subtitleMissing = pick.subtitleMissing
        actions += write("sid", Self.value(pick.subtitle))
        return actions
    }

    private mutating func applySubtitle() -> [Action] {
        let audioLanguage = current.aid.flatMap { track($0, .audio) }.flatMap { TrackTraits($0).language }
        let (subtitle, missing) = TrackLanguageMatcher.pickSubtitle(tracks, preferences: preferences,
                                                                    remembered: remembered, audioLanguage: audioLanguage)
        subtitleMissing = missing
        return write("sid", Self.value(subtitle))
    }

    private static func value(_ pick: TrackLanguageMatcher.SubtitlePick) -> String {
        switch pick { case .off: return "no"; case .track(let id): return String(id) }
    }

    /// Writes only when mpv's value differs, and remembers what echo to expect.
    private mutating func write(_ name: String, _ value: String) -> [Action] {
        let currentValue = name == "aid" ? current.aid : current.sid
        guard currentValue != value else { return [] }
        if name == "aid" { pending.aid = value } else { pending.sid = value }
        return [.set(name, value)]
    }
}
