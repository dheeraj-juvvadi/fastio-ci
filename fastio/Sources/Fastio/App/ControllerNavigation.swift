import AppKit
import GameController

enum PadAction: Equatable {
    case up, down, left, right, activate, back, previousFocus, nextFocus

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
        repeatTask?.cancel()
        controller.extendedGamepad?.valueChangedHandler = nil
        controller.microGamepad?.valueChangedHandler = nil
    }

    func reset() {
        repeatTask?.cancel()
        repeatDirection = nil
        stickDirection = nil
        held = Set(snapshot())
    }

    static func direction(x: Float, y: Float, previous: PadAction?) -> PadAction? {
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
        } else if let pad = controller.microGamepad {
            if let direction = Self.direction(x: pad.dpad.xAxis.value, y: pad.dpad.yAxis.value,
                                              previous: nil) { actions.append(direction) }
            if pad.buttonA.isPressed { actions.append(.activate) }
            if pad.buttonX.isPressed { actions.append(.back) }
        }
        return actions
    }

    func changed() {
        let actions = snapshot()
        let previous = held
        held = Set(actions)
        if let repeatDirection, !held.contains(repeatDirection) || !canSend() {
            repeatTask?.cancel()
            self.repeatDirection = nil
        }
        guard canSend() else { return }
        for action in actions where !previous.contains(action) {
            if action.isDirection { startRepeat(action) }
            send(action, false)
        }
    }

    private func startRepeat(_ direction: PadAction) {
        repeatTask?.cancel()
        repeatDirection = direction
        repeatTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(320))
                while let self, self.canSend(), self.repeatDirection == direction {
                    self.send(direction, true)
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

    func start() {
        guard !started else { return }
        started = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(connected), name: .GCControllerDidConnect, object: nil)
        center.addObserver(self, selector: #selector(disconnected), name: .GCControllerDidDisconnect, object: nil)
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                     NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            center.addObserver(self, selector: #selector(resetBindings), name: name, object: nil)
        }
        GCController.controllers().forEach(attach)
    }

    @objc private func connected(_ note: Notification) {
        if let controller = note.object as? GCController { attach(controller) }
    }

    @objc private func disconnected(_ note: Notification) {
        guard let controller = note.object as? GCController else { return }
        bindings.removeValue(forKey: ObjectIdentifier(controller))?.disconnect()
    }

    @objc private func resetBindings(_ note: Notification) {
        for binding in bindings.values { binding.reset() }
    }

    private func attach(_ controller: GCController) {
        let id = ObjectIdentifier(controller)
        guard bindings[id] == nil else { return }
        bindings[id] = PadBinding(controller, canSend: { NSApp.isActive && NSApp.keyWindow?.isVisible == true },
                                  send: Self.send)
    }

    private static func send(_ action: PadAction, repeating: Bool) {
        guard NSApp.isActive, let window = NSApp.keyWindow, window.isVisible else { return }
        guard let key = action.key(for: window.firstResponder) else { return }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard NSApp.isActive, NSApp.keyWindow === window,
                  let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: key.flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: key.text, charactersIgnoringModifiers: key.text,
                    isARepeat: repeating && type == .keyDown, keyCode: key.code) else { return }
            NSApp.sendEvent(event)
        }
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
        }
    }
}
