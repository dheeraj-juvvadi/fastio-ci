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

    var stereoDownmix: Bool {
        audioChannels == "stereo" || audioChannels == FastioAudioLayout.stereo.allowedLayouts
    }

    static func decode(_ text: String) -> PlayerMenuPayload? {
        guard !text.isEmpty, let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(PlayerMenuPayload.self, from: data)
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
    private var dismissAfterPick: Task<Void, Never>?
    private(set) var closedSession: Double = -1
    private var preferredTab = PlayerMenuTab.sub
    private var previousChannels: String?
    private let defaults: UserDefaults?
    private var preferenceKey: String?
    private var lastPicks: [PlayerMenuTab: PlayerMenuPayload.Entry] = [:]

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
    }

    /// mpv property writes, including "the menu is gone" for the script.
    var setProperty: (String, String) -> Void = { _, _ in }

    var captions: PlayerCaptionChoices?

    var isPresented: Bool { payload != nil }

    private var menuAnimation: Animation {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? .easeOut(duration: 0.16)
            : .spring(response: 0.28, dampingFraction: 1)
    }

    /// A new payload opens the menu; one for the open session refreshes it; an
    /// empty one (the script closed the menu) collapses it.
    func receive(_ text: String) {
        guard let next = PlayerMenuPayload.decode(text) else {
            if payload != nil, !text.isEmpty { return }
            if payload != nil { close(notify: false) }
            return
        }
        guard next.session != closedSession else { return }
        if let current = payload, current.session == next.session {
            if current != next { payload = next }
            if tab == .secondary, next.secondaryID == nil { switchTab(.sub) }
            return
        }
        dismissAfterPick?.cancel()
        // Only remember a tab name. Track identity and language preference
        // belong to TrackAutoSelector and remain scoped to the current show.
        if next.kind == "tracks", defaults != nil, let profile = Settings.shared.activeProfileID {
            let key = "fastio.player.trackTab.\(profile.uuidString)"
            if preferenceKey != key {
                preferenceKey = key
                preferredTab = defaults?.string(forKey: key) == "audio" ? .audio : .sub
                lastPicks = [:]
            }
        }
        let initial = next.kind == "tracks" ? preferredTab : PlayerMenuTab(rawValue: next.kind) ?? .sub
        if tab != initial { tab = initial }
        if showsAllTracks { showsAllTracks = false }
        if expanded { expanded = false }
        if contentVisible { contentVisible = false }
        payload = next
        // One frame later, so the shape is first drawn on the button and
        // the spring has somewhere to grow from.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(16))
            guard let self, self.payload?.session == next.session, self.closedSession != next.session else { return }
            withAnimation(self.menuAnimation) { self.expanded = true }
            withAnimation(.easeOut(duration: 0.18)) { self.contentVisible = true }
        }
    }

    /// Collapse back into the button, then go away.
    func close(notify: Bool = true) {
        guard let session = payload?.session, closedSession != session else { return }
        dismissAfterPick?.cancel()
        captions?.cancelSelection()
        closedSession = session
        if notify { setProperty("user-data/fastio-menu-closed", String(Int(session))) }
        withAnimation(.easeIn(duration: 0.08)) { contentVisible = false }
        withAnimation(menuAnimation) {
            expanded = false
        } completion: { [weak self] in
            guard let self, self.closedSession == session, self.payload?.session == session else { return }
            self.payload = nil
        }
    }

    func switchTab(_ next: PlayerMenuTab) {
        guard let current = payload, current.session != closedSession,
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
            if showsAllTracks { showsAllTracks = false }
        }
    }

    func showAllTracks(_ all: Bool) {
        guard let current = payload, current.session != closedSession,
              showsAllTracks != all, tab == .audio || tab == .sub else { return }
        dismissAfterPick?.cancel()
        withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : menuAnimation) {
            showsAllTracks = all
        }
    }

    // MARK: Actions

    /// Pick a track or speed; the check moves first, then the menu folds away.
    func select(_ entry: PlayerMenuPayload.Entry) {
        guard let id = entry.id, var current = payload, current.session != closedSession else { return }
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
        guard let current = payload, current.session != closedSession, scale != current.scale, scale.isFinite else { return }
        setProperty("sub-scale", String(format: "%.2f", scale))
        payload?.scale = scale
    }

    func setBoxed(_ boxed: Bool) {
        guard let current = payload, current.session != closedSession, boxed != current.boxed else { return }
        setProperty("sub-border-style", boxed ? "background-box" : "outline-and-shadow")
        if boxed {
            // A box needs a visible background; use the saved opacity if any.
            let saved = Settings.shared.playback.subtitleStyle.backgroundOpacity
            let alpha = Int((min(1, max(0.35, saved > 0.05 ? saved : 0.7)) * 255).rounded())
            setProperty("sub-back-color", String(format: "#%02X000000", alpha))
        }
        payload?.boxed = boxed
    }

    func setStereoDownmix(_ enabled: Bool) {
        guard let current = payload, current.session != closedSession, tab == .audio,
              current.stereoDownmix != enabled else { return }
        if enabled { previousChannels = current.audioChannels }
        let next = enabled ? FastioAudioLayout.stereo.allowedLayouts : previousChannels ?? "auto-safe"
        setProperty("audio-channels", next)
        payload?.audioChannels = next
    }

    func nudgeDelay(_ step: Double) {
        guard let current = payload, current.session != closedSession, step.isFinite, tab != .speed else { return }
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
        guard let current = payload, current.session != closedSession, tab == .secondary,
              current.secondaryPosition != nil, current.secondaryID != "no", percent.isFinite else { return }
        let next = min(100, max(0, percent)).rounded()
        guard next != current.secondaryPosition else { return }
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
