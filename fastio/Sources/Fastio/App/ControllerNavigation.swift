import AppKit
import GameController
import AVFAudio
import Observation

enum PadAction: Hashable, Sendable {
    case up, down, left, right, activate, back, previousFocus, nextFocus
    case secondary, search, navigation, view, pageUp, pageDown

    var isDirection: Bool { [.up, .down, .left, .right].contains(self) }
}

/// One binding per device so a held button on one pad can't mask another pad.
@MainActor
final class PadBinding {
    let controller: GCController
    private let send: (PadAction, Bool) -> Void
    private let canSend: () -> Bool
    private var held = Set<PadAction>()
    private var repeatTask: Task<Void, Never>?
    private var repeatDirection: PadAction?
    private var stickDirection: PadAction?
    private var waitForCenter = false
    private var waitForDirectionCenter = false
    private var connected = true
    private var delivering = false
    private var generation: UInt = 0
    private(set) var scrollVector = NuvioStickVector.zero
    var scrollChanged: (() -> Void)?

    init(_ controller: GCController, canSend: @escaping () -> Bool, send: @escaping (PadAction, Bool) -> Void) {
        self.controller = controller
        self.canSend = canSend
        self.send = send
        controller.handlerQueue = .main
        reset()
        if let pad = controller.extendedGamepad {
            pad.valueChangedHandler = { [weak self] _, _ in MainActor.assumeIsolated { self?.changed() } }
        } else if let pad = controller.microGamepad {
            pad.valueChangedHandler = { [weak self] _, _ in MainActor.assumeIsolated { self?.changed() } }
        }
    }

    func disconnect() {
        connected = false
        reset()
        scrollChanged = nil
        controller.extendedGamepad?.valueChangedHandler = nil
        controller.microGamepad?.valueChangedHandler = nil
    }

    func reset() {
        generation &+= 1
        stopRepeat()
        stickDirection = nil
        held = Set(snapshot())
        waitForDirectionCenter = !directionCentered
        waitForCenter = currentScrollVector != .zero
        scrollVector = .zero
    }

    /// A physical mouse or keyboard event takes over immediately. Suppress
    /// the held direction until it returns to neutral, just as on focus loss.
    func interruptHeldInput() {
        if repeatDirection != nil || scrollVector != .zero { reset() }
    }

    private func stopRepeat() {
        repeatTask?.cancel()
        repeatTask = nil
        repeatDirection = nil
    }

    // Test both controls independently. Changing the dominant axis of a
    // held stick in a newly focused window is still part of the old press.
    private var directionCentered: Bool {
        func centered(_ pad: GCControllerDirectionPad) -> Bool {
            abs(pad.xAxis.value) < 0.32 && abs(pad.yAxis.value) < 0.32
        }
        if let pad = controller.extendedGamepad {
            return centered(pad.dpad) && centered(pad.leftThumbstick)
        }
        if let pad = controller.microGamepad { return centered(pad.dpad) }
        return true
    }

    private var currentScrollVector: NuvioStickVector {
        guard let stick = controller.extendedGamepad?.rightThumbstick else { return .zero }
        return NuvioStickVector(x: stick.xAxis.value, y: stick.yAxis.value)
    }

    private func updateStick(_ eligible: Bool) {
        let value = currentScrollVector
        if !eligible { waitForCenter = value != .zero }
        if value == .zero { waitForCenter = false }
        let next: NuvioStickVector = eligible && !waitForCenter ? value : .zero
        if next != scrollVector {
            scrollVector = next
            scrollChanged?()
        }
    }

    static func direction(x: Float, y: Float, previous: PadAction?) -> PadAction? {
        guard x.isFinite, y.isFinite else { return nil }
        let candidate: PadAction = abs(x) > abs(y) ? (x < 0 ? .left : .right) : (y < 0 ? .down : .up)
        let threshold: Float = previous == candidate ? 0.32 : 0.5
        return max(abs(x), abs(y)) >= threshold ? candidate : nil
    }

    private func snapshot() -> [PadAction] {
        var actions: [PadAction] = []
        if let pad = controller.extendedGamepad {
            stickDirection = Self.direction(x: pad.leftThumbstick.xAxis.value,
                                            y: pad.leftThumbstick.yAxis.value, previous: stickDirection)
            if let direction = Self.direction(x: pad.dpad.xAxis.value, y: pad.dpad.yAxis.value,
                                              previous: nil) ?? stickDirection { actions.append(direction) }
            if pad.buttonA.isPressed { actions.append(.activate) }
            if pad.buttonB.isPressed { actions.append(.back) }
            if pad.leftShoulder.isPressed { actions.append(.previousFocus) }
            if pad.rightShoulder.isPressed { actions.append(.nextFocus) }
            if pad.leftTrigger.isPressed { actions.append(.pageUp) }
            if pad.rightTrigger.isPressed { actions.append(.pageDown) }
            if pad.buttonX.isPressed { actions.append(.secondary) }
            if pad.buttonY.isPressed { actions.append(.search) }
            if pad.buttonMenu.isPressed { actions.append(.navigation) }
            if pad.buttonOptions?.isPressed == true { actions.append(.view) }
        } else if let pad = controller.microGamepad {
            if let direction = Self.direction(x: pad.dpad.xAxis.value, y: pad.dpad.yAxis.value,
                                              previous: nil) { actions.append(direction) }
            if pad.buttonA.isPressed { actions.append(.activate) }
            if pad.buttonX.isPressed { actions.append(.back) }
        }
        return actions
    }

    func changed() {
        guard connected else { return }
        let current = generation
        let eligible = canSend()
        let actions = snapshot()
        let previous = held
        held = Set(actions)
        if !eligible || waitForDirectionCenter { waitForDirectionCenter = !directionCentered }
        if let repeatDirection, !eligible || !held.contains(repeatDirection) { stopRepeat() }
        updateStick(eligible)
        // A synchronous responder callback can release a control. Record
        // that edge above, but never dispatch another key from inside send.
        guard eligible, !delivering else { return }
        for action in actions where !previous.contains(action) {
            guard generation == current, connected, canSend() else { return }
            guard held.contains(action) else { continue }
            if action.isDirection {
                guard !waitForDirectionCenter else { continue }
                startRepeat(action)
            }
            deliver(action, repeating: false)
        }
    }

    private func deliver(_ action: PadAction, repeating: Bool) {
        guard !delivering else { return }
        delivering = true
        defer { delivering = false }
        send(action, repeating)
    }

    private func startRepeat(_ direction: PadAction) {
        stopRepeat()
        repeatDirection = direction
        repeatTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(320))
                while let self, !Task.isCancelled, self.connected,
                      self.repeatDirection == direction, self.held.contains(direction) {
                    guard self.canSend() else { self.reset(); return }
                    self.deliver(direction, repeating: true)
                    try await Task.sleep(for: .milliseconds(105))
                }
            } catch {}
        }
    }
}

/// Delivers ordinary key events only inside Fastio. Existing SwiftUI focus,
/// sheets and player bindings remain responsible for acting on the input.
@MainActor
final class ControllerNavigation: NSObject {
    static let shared = ControllerNavigation()
    private var bindings: [ObjectIdentifier: PadBinding] = [:]
    private var started = false
    private var eventMonitor: Any?
    private var scrolling: Task<Void, Never>?
    private var scrollVector = NuvioStickVector.zero
    private static var sendingPadEvent = false

    /// Resolve again at each dispatch, including repeat ticks and key-up.
    /// A window can remain visible after its app or Space loses focus.
    private static var inputWindow: NSWindow? {
        guard let app = NSApp, app.isActive, !app.isHidden,
              let window = app.keyWindow, window.isKeyWindow, window.isVisible,
              !window.isMiniaturized, window.isOnActiveSpace, window.occlusionState.contains(.visible),
              window.attachedSheet == nil, app.modalWindow == nil || app.modalWindow === window,
              AppearanceStore.shared.settings.controllerInputEnabled else { return nil }
        return window
    }

    func start() {
        guard !started else { return }
        started = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(connected), name: .GCControllerDidConnect, object: nil)
        center.addObserver(self, selector: #selector(disconnected), name: .GCControllerDidDisconnect, object: nil)
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                     NSApplication.didHideNotification, NSWindow.didBecomeKeyNotification,
                     NSWindow.didResignKeyNotification, NSWindow.didChangeOcclusionStateNotification] {
            center.addObserver(self, selector: #selector(resetBindings), name: name, object: nil)
        }
        GCController.controllers().forEach(attach)
        // Local to the app. A secondary click or Shift-F10 is consumed only
        // by an active visible card in this key window. Text editors keep
        // native input behaviour and no typed characters are inspected.
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .mouseMoved, .scrollWheel, .leftMouseDragged]
        ) { [weak self] event in
            let handled = MainActor.assumeIsolated { () -> Bool in
                if event.type == .scrollWheel || event.type == .leftMouseDragged || event.type == .keyDown {
                    NuvioHoverPresenter.dismiss(in: event.window)
                }
                if !Self.sendingPadEvent {
                    self?.interruptHeldInput()
                    NuvioInputState.shared.endControllerInput()
                }
                if NuvioOptionAnchor.handle(event) {
                    if !Self.sendingPadEvent && event.type == .keyDown { Self.feedback(.select) }
                    return true
                }
                guard !Self.sendingPadEvent else { return false }
                if event.type != .keyDown {
                    NuvioInputState.shared.setKeyboard(false)
                } else if NSApp.isActive, let window = NSApp.keyWindow,
                          window === event.window, window.isVisible,
                          (window.firstResponder as? NSTextView)?.isEditable != true,
                          !event.modifierFlags.contains(.command), !event.modifierFlags.contains(.control),
                          let sound = NavigationCue.key(event.keyCode) {
                    Self.feedback(sound)
                }
                return false
            }
            return handled ? nil : event
        }
    }

    static func navigationShortcut() {
        if !sendingPadEvent { feedback(.navigate) }
    }

    private static func feedback(_ cue: NavigationCue) {
        let appearance = AppearanceStore.shared.settings
        guard appearance.interfaceTheme == .nuvio else { return }
        NuvioInputState.shared.setKeyboard(true)
        guard appearance.controllerNavigationSounds else { return }
        Task { await NavigationAudio.shared.play(cue) }
    }

    @objc private func connected(_ note: Notification) {
        if let controller = note.object as? GCController { attach(controller) }
    }

    @objc private func disconnected(_ note: Notification) {
        guard let controller = note.object as? GCController else { return }
        bindings.removeValue(forKey: ObjectIdentifier(controller))?.disconnect()
        updateScroll()
        if bindings.isEmpty { NuvioInputState.shared.endControllerInput(clearFocus: true) }
    }

    @objc private func resetBindings(_ note: Notification) {
        if note.name == NSWindow.didChangeOcclusionStateNotification {
            guard let window = note.object as? NSWindow, window === NSApp.keyWindow,
                  !window.occlusionState.contains(.visible) else { return }
        }
        if note.name == NSApplication.didResignActiveNotification || note.name == NSApplication.didHideNotification {
            NuvioInputState.shared.endControllerInput(clearFocus: true)
        }
        for binding in bindings.values { binding.reset() }
        updateScroll()
    }

    private func interruptHeldInput() {
        guard !bindings.isEmpty else { return }
        for binding in bindings.values { binding.interruptHeldInput() }
        if scrollVector != .zero { updateScroll() }
    }

    private func updateScroll() {
        scrollVector = NuvioStickVector.strongest(bindings.values.lazy.map { $0.scrollVector })
        guard scrollVector != .zero else {
            scrolling?.cancel()
            scrolling = nil
            return
        }
        guard scrolling == nil else { return }
        scrolling = Task { [weak self] in
            while let self, !Task.isCancelled {
                guard let window = Self.inputWindow, AppearanceStore.shared.settings.interfaceTheme == .nuvio,
                      NuvioStickAnchor.scroll(self.scrollVector, in: window) else {
                    self.scrolling = nil
                    return
                }
                NuvioInputState.shared.beginControllerInput()
                do { try await Task.sleep(for: .milliseconds(8)) } catch { return }
            }
        }
    }

    private func attach(_ controller: GCController) {
        let id = ObjectIdentifier(controller)
        guard bindings[id] == nil else { return }
        bindings[id] = PadBinding(controller, canSend: { Self.inputWindow != nil }, send: Self.send)
        bindings[id]?.scrollChanged = { [weak self] in self?.updateScroll() }
    }

    private static func send(_ action: PadAction, repeating: Bool) {
        guard !sendingPadEvent, let window = inputWindow else { return }
        sendingPadEvent = true
        defer { sendingPadEvent = false }
        let desktop = AppearanceStore.shared.settings.interfaceTheme == .nuvio
        if desktop { NuvioInputState.shared.beginControllerInput() }
        let responder = window.firstResponder
        let player = responder is EmbeddedPlayerView || EmbeddedPlayerPresenter.shared.overlay?.window === window
        if !player, action.isDirection, needsFocus(responder, in: window) {
            // Seed one native focus target. Sending the same arrow again here
            // could recursively re-enter focus traversal or skip the first item.
            if action == .left || action == .up { window.selectPreviousKeyView(nil) }
            else { window.selectNextKeyView(nil) }
            guard inputWindow === window, needsFocus(window.firstResponder, in: window) else { return }
            // An empty AppKit key loop can still have a SwiftUI key handler.
            // Allow the original event through once if traversal found none.
        }
        if desktop, player, NuvioPlayerPadCommand.handles(action) {
            guard (responder as? NSTextView)?.isEditable != true, let sample = PlayerBridge.shared.playbackControlSample,
                  let command = NuvioPlayerPadCommand(action, sample: sample) else { return }
            if command.send(session: sample.sessionID) { feedback(.select) }
            return
        }
        guard let key = desktop && !player ? action.desktopKey(for: responder) : action.key(for: responder) else { return }
        if let sound = NavigationCue.key(key.code) { feedback(sound) }
        else if desktop { feedback(.select) }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard inputWindow === window,
                  let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: key.flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: key.text, charactersIgnoringModifiers: key.text,
                    isARepeat: repeating && type == .keyDown, keyCode: key.code) else { return }
            NSApp.sendEvent(event)
        }
    }

    private static func needsFocus(_ responder: NSResponder?, in window: NSWindow) -> Bool {
        guard let responder, responder !== window else { return true }
        guard let view = responder as? NSView else { return false }
        return view.window !== window || view.isHiddenOrHasHiddenAncestor
    }
}

extension PadAction {
    @MainActor
    func key(for responder: NSResponder?) -> (code: UInt16, text: String, flags: NSEvent.ModifierFlags)? {
        if isDirection, (responder as? NSTextView)?.isEditable == true { return nil }
        let arrows: NSEvent.ModifierFlags = [.function, .numericPad]
        switch self {
        case .up: return (126, "\u{F700}", arrows)
        case .down: return (125, "\u{F701}", arrows)
        case .left: return (123, "\u{F702}", arrows)
        case .right: return (124, "\u{F703}", arrows)
        case .activate:
            if responder is EmbeddedPlayerView || responder is NSButton { return (49, " ", []) }
            return (36, "\r", [])
        case .back: return (53, "\u{1b}", [])
        case .previousFocus: return (48, "\t", .shift)
        case .nextFocus: return (48, "\t", [])
        case .secondary, .search, .navigation, .view, .pageUp, .pageDown: return nil
        }
    }

    @MainActor
    func desktopKey(for responder: NSResponder?) -> (code: UInt16, text: String, flags: NSEvent.ModifierFlags)? {
        let editing = (responder as? NSTextView)?.isEditable == true
        switch self {
        case .previousFocus: return (48, "\t", [.control, .shift])
        case .nextFocus: return (48, "\t", .control)
        case .search: return (40, "k", .command)
        case .navigation, .view: return (11, "b", .command)
        case .secondary: return editing ? nil : (109, "\u{F70D}", [.shift, .function])
        case .pageUp: return editing ? nil : (116, "\u{F72C}", .function)
        case .pageDown: return editing ? nil : (121, "\u{F72D}", .function)
        default: return key(for: responder)
        }
    }
}

/// Desktop PlayerScreenContent.kt maps bumpers and triggers to 10-second
/// seeks. Resolve against one immutable session sample and reject a stale key
/// at the bridge, including when a replacement starts during a menu action.
enum NuvioPlayerPadCommand: Equatable {
    case seek(Double), audio, subtitles, episodes, sources

    static func handles(_ action: PadAction) -> Bool {
        switch action {
        case .previousFocus, .nextFocus, .pageUp, .pageDown, .secondary, .search, .navigation, .view: true
        default: false
        }
    }

    init?(_ action: PadAction, sample: PlaybackControlSample) {
        guard sample.ready else { return nil }
        switch action {
        case .previousFocus, .nextFocus, .pageUp, .pageDown:
            guard sample.position.isFinite, sample.duration.isFinite, sample.duration > 0 else { return nil }
            let backwards = action == .previousFocus || action == .pageUp
            self = .seek(min(sample.duration, max(0, sample.position + (backwards ? -10 : 10))))
        case .secondary: self = .audio
        case .search: self = .subtitles
        case .navigation: self = .episodes
        case .view: self = .sources
        default: return nil
        }
    }

    @MainActor
    func send(session: UUID) -> Bool {
        let player = PlayerBridge.shared
        switch self {
        case .seek(let position): return player.applyPlaybackControl(.init(position: position), sessionID: session)
        case .audio: return player.openPlaybackMenu(.audio, sessionID: session)
        case .subtitles: return player.openPlaybackMenu(.subtitles, sessionID: session)
        case .episodes: return player.openPlaybackMenu(.episodes, sessionID: session)
        case .sources: return player.openPlaybackMenu(.sources, sessionID: session)
        }
    }
}

@MainActor
protocol NuvioFocusedCell: AnyObject {
    func showKeyboardRing(_ enabled: Bool)
}

@MainActor
@Observable
final class NuvioInputState {
    static let shared = NuvioInputState()
    private(set) var keyboard = false
    private(set) var controller = false
    private(set) var nativeOptions = false

    func beginControllerInput() {
        if !controller { controller = true }
        setKeyboard(true)
    }

    func endControllerInput(clearFocus: Bool = false) {
        guard controller else { return }
        controller = false
        if clearFocus { setKeyboard(false) }
    }

    // SwiftUI observes the keyboard flag only at a hover or focus target.
    // A shelf's single focused AppKit cell uses this weak equivalent.
    @ObservationIgnored private weak var focused: (any NuvioFocusedCell)?
    @ObservationIgnored private var updatingRing = false

    func focus(_ cell: any NuvioFocusedCell) {
        guard !updatingRing, focused !== cell else { return }
        let previous = focused
        focused = cell
        if !nativeOptions { nativeOptions = true }
        updateRing(previous: previous)
    }

    func blur(_ cell: any NuvioFocusedCell) {
        if focused === cell {
            focused = nil
            if nativeOptions { nativeOptions = false }
        }
    }

    func setKeyboard(_ next: Bool) {
        guard keyboard != next else { return }
        keyboard = next
        updateRing()
    }

    private func updateRing(previous: (any NuvioFocusedCell)? = nil) {
        guard !updatingRing else { return }
        updatingRing = true
        defer { updatingRing = false }
        previous?.showKeyboardRing(false)
        focused?.showKeyboardRing(keyboard)
    }
}

enum NavigationCue: String, Sendable {
    case navigate, select, back

    static func key(_ code: UInt16) -> Self? {
        switch code {
        case 48, 123...126: .navigate
        case 36, 49, 76: .select
        case 53: .back
        default: nil
        }
    }
}

/// DesktopControllerSound.kt (Nuvio Desktop, originally NuvioDeck, GPL-3.0).
/// Load on first use away from the main actor. Playing a cue never delays
/// dispatch to the active responder and never changes the Mac's output volume.
private actor NavigationAudio {
    static let shared = NavigationAudio()
    private var lastNavigation: ContinuousClock.Instant?
    private var players: [NavigationCue: AVAudioPlayer] = [:]

    func play(_ cue: NavigationCue) {
        if cue == .navigate {
            let now = ContinuousClock.now
            if let lastNavigation, now - lastNavigation < .milliseconds(60) { return }
            lastNavigation = now
        }
        if players[cue] == nil {
            guard let url = FontRegistrar.bundledResourceURL(cue.rawValue, ext: "wav"),
                  let player = try? AVAudioPlayer(contentsOf: url) else { return }
            player.volume = 0.17782794 // Desktop gain of -15 dB
            players[cue] = player
        }
        guard let player = players[cue] else { return }
        if player.isPlaying { player.stop() }
        player.currentTime = 0
        player.play()
    }
}
