import AppKit
import Foundation
import SwiftUI

/// What the OSC script hands over when a dock button opens a menu: where the
/// button sits (fractions of the view, top-left origin), where the panel's
/// bottom-right corner goes, and the menu contents.
struct PlayerMenuPayload: Decodable, Equatable {
    struct Entry: Decodable, Equatable {
        let id: String?
        let name: String
        let meta: String?
        let selected: Bool
    }

    /// A number in JSON; mpv may write whole numbers as 3.000000.
    let session: Double
    let kind: String
    let origin: [Double]
    let right: Double
    let bottom: Double
    var subs: [Entry]
    var audio: [Entry]
    var speeds: [Entry]
    var scale: Double
    var boxed: Bool
    var delay: Double
    // Optional to tolerate an older OSC resource without two-track support.
    var primaryHidden: Bool?
    var secondaryHidden: Bool?
    var secondaryID: String?
    var secondaryDelay: Double?
    var secondaryPosition: Double?
    var audioDelay: Double?
    var audioChannels: String?
    /// A direct menu shortcut may request a tab without changing the stored default.
    var requestedTab: String?

    var stereoDownmix: Bool {
        audioChannels == "stereo" || audioChannels == FastioAudioLayout.stereo.allowedLayouts
    }

    /// The OSC appends the codec to the track detail, followed only by the
    /// optional External tag. A title containing "ASS" is not a codec.
    var usesASS: Bool {
        guard let meta = subs.first(where: { $0.selected && $0.id != "no" })?.meta else { return false }
        let codec = meta.split(separator: "·").reversed()
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .first { $0 != "external" }
        return codec == "ass" || codec == "ssa"
    }

    static func decode(_ text: String) -> PlayerMenuPayload? {
        guard !text.isEmpty, let data = text.data(using: .utf8) else { return nil }
        guard let menu = try? JSONDecoder().decode(Self.self, from: data),
              Int(exactly: menu.session) != nil, menu.session >= 0 else { return nil }
        return menu
    }
}

/// Width is a profile setting, not a field in the OSC's track refreshes.
/// Keep the saved width when the outline is switched off.
enum PlayerSubtitleOutline {
    static let range = 0.0...4.0
    static let step = 0.5

    static func width(_ value: Double) -> Double {
        let finite = value.isFinite ? value : SubtitleStyle().outlineWidth
        return min(range.upperBound, max(range.lowerBound, finite))
    }

    static func applying(to playback: PlaybackSettings, ass: Bool, width: Double? = nil,
                         enabled: Bool? = nil) -> PlaybackSettings? {
        var style = ass ? playback.effectiveASSStyle : playback.subtitleStyle
        guard !ass || style.customizeASS else { return nil }
        if let width {
            guard style.outlineEnabled, width.isFinite else { return nil }
            let next = (Self.width(width) / step).rounded() * step
            guard next != style.outlineWidth else { return nil }
            style.outlineWidth = next
        } else if let enabled, enabled != style.outlineEnabled {
            style.outlineEnabled = enabled
        } else {
            return nil
        }
        var updated = playback
        if ass {
            updated.assSubtitleStyle = style
        } else {
            // Match the Settings editor's copy-on-first-edit migration.
            if updated.assSubtitleStyle == nil { updated.assSubtitleStyle = playback.subtitleStyle }
            updated.subtitleStyle = style
        }
        return updated
    }
}

enum PlayerMenuTab: String {
    case sub, secondary, audio, speed
}

/// Drives the native player menu. `expanded` is the animated state: false is
/// the shape sitting exactly on the button, true is the full panel.
@MainActor
final class PlayerMenuModel: ObservableObject {
    @Published private(set) var payload: PlayerMenuPayload?
    @Published private(set) var tab: PlayerMenuTab = .sub
    @Published private(set) var showsAllTracks = false
    @Published private(set) var expanded = false
    @Published private(set) var contentVisible = false
    private var entrance: Task<Void, Never>?
    private var dismissAfterPick: Task<Void, Never>?
    private(set) var closedSession: Double = -1
    private var preferredTab = PlayerMenuTab.sub
    private var previousChannels: String?
    private let defaults: UserDefaults?
    private let playback: @MainActor () -> PlaybackSettings
    private let savePlayback: @MainActor (PlaybackSettings) -> Void
    private let activeProfile: @MainActor () -> UUID?
    private var menuProfile: UUID?
    private weak var desktop: NuvioPlaybackModel?
    private var preferenceKey: String?
    private var lastPicks: [PlayerMenuTab: PlayerMenuPayload.Entry] = [:]

    init(defaults: UserDefaults? = .standard,
         playback: @escaping @MainActor () -> PlaybackSettings = { PlaybackStore.shared.settings },
         savePlayback: @escaping @MainActor (PlaybackSettings) -> Void = { Settings.shared.playback = $0 },
         activeProfile: @escaping @MainActor () -> UUID? = { Settings.shared.activeProfileID }) {
        self.defaults = defaults
        self.playback = playback
        self.savePlayback = savePlayback
        self.activeProfile = activeProfile
    }

    /// mpv property writes, including "the menu is gone" for the script.
    var setProperty: (String, String) -> Void = { _, _ in }

    var captions: PlayerCaptionChoices?

    var isPresented: Bool { payload.map { $0.session != closedSession } ?? false }

    private var activePayload: PlayerMenuPayload? {
        guard isPresented, menuProfile == activeProfile(), desktop?.current != false else { return nil }
        return payload
    }

    private var menuAction: NuvioPlayerAction {
        switch tab {
        case .audio: .audio
        case .speed: .speed
        case .sub, .secondary: .subtitles
        }
    }

    func buttonFrame(in size: CGSize) -> CGRect? {
        guard let desktop, !desktop.stopped else { return nil }
        let frames = desktop.transport(NuvioPlayerMetrics(size)).frames
        return frames[menuAction] ?? frames[.more]
    }

    private var menuAnimation: Animation {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? .easeOut(duration: 0.16)
            : .spring(response: 0.28, dampingFraction: 1)
    }

    /// A new payload opens the menu; one for the open session refreshes it; an
    /// empty one (the script closed the menu) collapses it.
    func receive(_ text: String) {
        let owner = NuvioPlaybackModel.takeMenuOwner()
        guard let next = PlayerMenuPayload.decode(text) else {
            if payload != nil, !text.isEmpty { return }
            if payload != nil { close(notify: false) }
            return
        }
        // The script's serial increases for each opening. A delayed refresh
        // may not revive a closed menu or replace a newer one.
        guard next.session > closedSession, next.session >= (payload?.session ?? 0) else { return }
        if let current = payload, current.session == next.session {
            if current != next { payload = next }
            if tab == .secondary, next.secondaryID == nil { switchTab(.sub) }
            return
        }
        let replacing = isPresented && expanded && contentVisible
        entrance?.cancel()
        dismissAfterPick?.cancel()
        captions?.cancelSelection()
        desktop = owner
        menuProfile = activeProfile()
        // Only remember a tab name. Track identity and language preference
        // belong to TrackAutoSelector and remain scoped to the current show.
        if next.kind == "tracks", defaults != nil, let profile = menuProfile {
            let key = "fastio.player.trackTab.\(profile.uuidString)"
            if preferenceKey != key {
                preferenceKey = key
                preferredTab = defaults?.string(forKey: key) == "audio" ? .audio : .sub
                lastPicks = [:]
            }
        }
        let requested = next.requestedTab.flatMap(PlayerMenuTab.init(rawValue:))
        let direct = requested == .audio || requested == .sub ? requested : nil
        let initial = next.kind == "tracks" ? (direct ?? preferredTab) : PlayerMenuTab(rawValue: next.kind) ?? .sub
        if tab != initial { tab = initial }
        desktop?.menuAction = menuAction
        if showsAllTracks { showsAllTracks = false }
        payload = next
        guard !replacing else { return }
        // One frame later, so the shape is first drawn on the button and
        // the spring has somewhere to grow from.
        entrance = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            guard let self, self.payload?.session == next.session, self.closedSession != next.session else { return }
            withAnimation(self.menuAnimation) { self.expanded = true }
            withAnimation(.easeOut(duration: 0.18)) { self.contentVisible = true }
        }
    }

    /// Collapse back into the button, then go away.
    func close(notify: Bool = true) {
        guard let session = payload?.session, closedSession != session else { return }
        entrance?.cancel()
        entrance = nil
        dismissAfterPick?.cancel()
        captions?.cancelSelection()
        closedSession = session
        desktop?.menuAction = nil
        if notify { setProperty("user-data/fastio-menu-closed", String(Int(session))) }
        withAnimation(.easeIn(duration: 0.08)) { contentVisible = false }
        withAnimation(menuAnimation) {
            expanded = false
        } completion: { [weak self] in
            guard let self, self.closedSession == session, self.payload?.session == session else { return }
            self.payload = nil
        }
    }

    /// Only switch between the three menu buttons. An outside click anywhere
    /// else dismisses the menu without accidentally activating playback.
    func tapOutside(at point: CGPoint) {
        guard isPresented else { return }
        let buttons: [NuvioPlayerAction] = [.audio, .subtitles, .speed]
        guard let desktop, desktop.current,
              let action = buttons.first(where: { desktop.hitAreas[$0]?.contains(point) == true }),
              action != menuAction else { close(); return }
        if action == .speed || tab == .speed {
            desktop.press(action)
        } else {
            switchTab(action == .audio ? .audio : .sub)
        }
    }

    func switchTab(_ next: PlayerMenuTab) {
        guard let current = activePayload,
              current.kind != "speed", next != .speed,
              next != .secondary || current.secondaryID != nil,
              tab != next || showsAllTracks else { return }
        dismissAfterPick?.cancel()
        captions?.cancelSelection()
        if (next == .audio || next == .sub), next != preferredTab {
            preferredTab = next
            if current.kind == "tracks", let preferenceKey { defaults?.set(next.rawValue, forKey: preferenceKey) }
        }
        withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : menuAnimation) {
            if tab != next { tab = next }
            desktop?.menuAction = menuAction
            if showsAllTracks { showsAllTracks = false }
        }
    }

    func showAllTracks(_ all: Bool) {
        guard activePayload != nil, showsAllTracks != all, tab == .audio || tab == .sub else { return }
        dismissAfterPick?.cancel()
        withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : menuAnimation) {
            showsAllTracks = all
        }
    }

    // MARK: Actions

    /// Pick a track or speed; the check moves first, then the menu folds away.
    func select(_ entry: PlayerMenuPayload.Entry) {
        guard let id = entry.id, var current = activePayload,
              entries.contains(where: { $0.id == id && $0.name == entry.name }) else { return }
        dismissAfterPick?.cancel()
        if tab == .sub, captions?.handle(id) == true { return }
        captions?.cancelSelection()
        switch tab {
        case .secondary:
            guard current.secondaryID != nil, current.subs.contains(where: {
                $0.id == id && (id == "no" || !$0.selected)
            }) else { return }
            setProperty("secondary-sid", id)
            if id != "no", current.secondaryHidden == true { setProperty("secondary-sub-visibility", "yes"); current.secondaryHidden = false }
            current.secondaryID = id
        case .sub:
            guard current.subs.contains(where: { $0.id == id }),
                  id == "no" || id != current.secondaryID else { return }
            setProperty("sid", id)
            if id != "no", current.primaryHidden == true { setProperty("sub-visibility", "yes"); current.primaryHidden = false }
            current.subs = current.subs.map { .init(id: $0.id, name: $0.name, meta: $0.meta, selected: $0.id == id) }
        case .audio:
            guard current.audio.contains(where: { $0.id == id }) else { return }
            setProperty("aid", id)
            current.audio = current.audio.map { .init(id: $0.id, name: $0.name, meta: $0.meta, selected: $0.id == id) }
        case .speed:
            guard current.speeds.contains(where: { $0.id == id }) else { return }
            setProperty("speed", id)
            current.speeds = current.speeds.map { .init(id: $0.id, name: $0.name, meta: $0.meta, selected: $0.id == id) }
        }
        if (tab == .sub || tab == .audio), id != "no" { lastPicks[tab] = entry }
        if payload != current { withAnimation(.easeOut(duration: 0.15)) { payload = current } }
        let session = current.session
        dismissAfterPick = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            guard let self, self.payload?.session == session else { return }
            self.close()
        }
    }

    func setScale(_ scale: Double) {
        guard let current = activePayload, tab == .sub, (0.5...2).contains(scale), scale != current.scale else { return }
        dismissAfterPick?.cancel()
        setProperty("sub-scale", String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), scale))
        payload?.scale = scale
    }

    func setBoxed(_ boxed: Bool) {
        guard let current = activePayload, tab == .sub, boxed != current.boxed else { return }
        dismissAfterPick?.cancel()
        setProperty("sub-border-style", boxed ? "background-box" : "outline-and-shadow")
        if boxed {
            // A box needs a visible background; use the saved opacity if any.
            let saved = subtitleStyle.backgroundOpacity
            let alpha = Int((min(1, max(0.35, saved > 0.05 ? saved : 0.7)) * 255).rounded())
            setProperty("sub-back-color", String(format: "#%02X000000", alpha))
        }
        payload?.boxed = boxed
    }

    private var subtitleStyle: SubtitleStyle {
        let value = playback()
        return payload?.usesASS == true ? value.effectiveASSStyle : value.subtitleStyle
    }

    var supportsOutline: Bool {
        tab == .sub && menuProfile != nil && menuProfile == activeProfile()
            && (payload?.usesASS != true || subtitleStyle.customizeASS)
    }

    var canEditOutline: Bool { activePayload != nil && supportsOutline }

    var outlineEnabled: Bool { subtitleStyle.outlineEnabled }
    var outlineWidth: Double { PlayerSubtitleOutline.width(subtitleStyle.outlineWidth) }

    func setOutlineEnabled(_ enabled: Bool) { editOutline(enabled: enabled) }
    func setOutlineWidth(_ value: Double) { editOutline(width: value) }

    func nudgeOutlineWidth(_ delta: Double) {
        guard delta.isFinite, delta != 0 else { return }
        setOutlineWidth(outlineWidth + delta)
    }

    private func editOutline(width: Double? = nil, enabled: Bool? = nil) {
        guard canEditOutline, let current = payload,
              let updated = PlayerSubtitleOutline.applying(to: playback(), ass: current.usesASS,
                                                           width: width, enabled: enabled) else { return }
        dismissAfterPick?.cancel()
        objectWillChange.send()
        savePlayback(updated)
        // ASS re-applies its entire profile immediately. Carry the live scale
        // and timing even when a preceding edit has not reached the store.
        if let player = desktop?.player {
            var live = updated
            if current.usesASS {
                live.assSubtitleStyle?.fontSize = Int((min(2, max(0.5, current.scale)) * 100).rounded())
                live.assSubtitleStyle?.delaySeconds = current.delay
            }
            player.scriptMessage("fastio-sub-profiles", SubtitleRendering.profiles(live))
        }
        let style = current.usesASS ? updated.effectiveASSStyle : updated.subtitleStyle
        let shadow = SubtitleRendering.shadow(for: style)
        let size = shadow?.outlineSize ?? (style.outlineEnabled ? style.outlineWidth : 0)
        setProperty("sub-border-size", String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"),
                                             PlayerSubtitleOutline.width(size)))
        // A softened drop shadow uses a transparent guard when width is zero.
        if let shadow {
            setProperty("sub-border-color", shadow.outlineColor)
            setProperty("sub-back-color", shadow.color)
        }
    }

    func setStereoDownmix(_ enabled: Bool) {
        guard let current = activePayload, tab == .audio,
              current.stereoDownmix != enabled else { return }
        dismissAfterPick?.cancel()
        if enabled { previousChannels = current.audioChannels }
        let next = enabled ? FastioAudioLayout.stereo.allowedLayouts : previousChannels ?? "auto-safe"
        setProperty("audio-channels", next)
        payload?.audioChannels = next
    }

    func nudgeDelay(_ step: Double) {
        guard let current = activePayload, step.isFinite, tab != .speed else { return }
        dismissAfterPick?.cancel()
        if tab == .audio {
            let next = (max(-5, min(5, (current.audioDelay ?? 0) + step)) * 1000).rounded() / 1000
            guard next != (current.audioDelay ?? 0) else { return }
            setProperty("audio-delay", String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), next))
            payload?.audioDelay = next
        } else if tab == .secondary {
            guard let delay = payload?.secondaryDelay, payload?.secondaryID != "no" else { return }
            let next = (max(-600, min(600, delay + step)) * 10).rounded() / 10
            guard next != delay else { return }
            setProperty("secondary-sub-delay", String(format: "%.1f", next))
            payload?.secondaryDelay = next
        } else {
            let next = (max(-600, min(600, (payload?.delay ?? 0) + step)) * 10).rounded() / 10
            guard next != current.delay else { return }
            setProperty("sub-delay", String(format: "%.1f", next))
            payload?.delay = next
        }
    }

    func setSecondaryPosition(_ percent: Double) {
        guard let current = activePayload, tab == .secondary,
              current.secondaryPosition != nil, current.secondaryID != "no", percent.isFinite else { return }
        let next = min(100, max(0, percent)).rounded()
        guard next != current.secondaryPosition else { return }
        dismissAfterPick?.cancel()
        setProperty("secondary-sub-pos", String(Int(next)))
        payload?.secondaryPosition = next
    }

    var entries: [PlayerMenuPayload.Entry] {
        guard let payload else { return [] }
        switch tab {
        case .sub:
            return payload.subs.filter { $0.id == "no" || $0.id != payload.secondaryID }.map {
                guard $0.selected, $0.id != "no", payload.primaryHidden == true else { return $0 }
                return .init(id: $0.id, name: $0.name, meta: "Hidden", selected: true)
            } + (captions?.entries ?? [])
        case .secondary:
            return payload.subs.filter { $0.id == "no" || !$0.selected }.map { entry in
                .init(id: entry.id, name: entry.name, meta: entry.id != "no" && entry.id == payload.secondaryID && payload.secondaryHidden == true ? "Hidden" : entry.meta, selected: entry.id == payload.secondaryID)
            }
        case .audio: return payload.audio
        case .speed: return payload.speeds
        }
    }

    enum Row: Equatable {
        case entry(PlayerMenuPayload.Entry, lastUsed: Bool)
        case more(Int)
        case second(String)
        case back(String)

        var selected: Bool {
            if case let .entry(entry, _) = self { return entry.selected }
            return false
        }
    }

    /// Keep Off and the active choice reachable in the compact list. Actions
    /// such as Find addon subtitles stay available even when tracks collapse.
    var rows: [Row] {
        let all = entries
        let last = lastPicks[tab]
        func row(_ entry: PlayerMenuPayload.Entry) -> Row {
            .entry(entry, lastUsed: last?.id == entry.id && last?.name == entry.name)
        }
        if tab == .speed { return all.map(row) }
        if tab == .secondary { return [.back("Second subtitles")] + all.map(row) }
        var tracks: [PlayerMenuPayload.Entry] = []
        var actions: [Row] = []
        for entry in all {
            if entry.id == nil || entry.id?.hasPrefix("find-") == true {
                actions.append(row(entry))
            } else {
                tracks.append(entry)
            }
        }
        if showsAllTracks {
            return [.back(tab == .audio ? "All audio tracks" : "All subtitles")] + tracks.map(row) + actions
        }
        var result: [Row] = []
        if let off = tracks.firstIndex(where: { $0.id == "no" }) { result.append(row(tracks.remove(at: off))) }
        if let last, let index = tracks.firstIndex(where: { $0.id == last.id && $0.name == last.name }) {
            tracks.insert(tracks.remove(at: index), at: 0)
        }
        var shown = Array(tracks.prefix(3))
        if let active = tracks.dropFirst(3).first(where: \.selected) { shown[2] = active }
        result += shown.map(row)
        if tracks.count > shown.count { result.append(.more(tracks.count - shown.count)) }
        if tab == .sub, let second = payload?.secondaryID {
            let name = payload?.subs.first { $0.id == second && second != "no" }?.name
            result.append(.second(name ?? "Off"))
        }
        return result + actions
    }
}
