import AppKit
import SwiftUI

struct PlayerShortcutsEditor: View {
    let profileID: UUID?
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = PlaybackStore.shared
    @State private var recording: PlayerShortcuts.Slot?
    @State private var resetConflict: PlayerShortcutAction?
    @State private var confirmReset = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Player shortcuts").font(FFont.page).accessibilityAddTraits(.isHeader)
                Spacer()
                Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close player shortcuts") { dismiss() }
            }
            HStack(spacing: 10) {
                Text("Action").frame(maxWidth: .infinity, alignment: .leading)
                Text("Primary").frame(width: 77)
                Text("Alternate").frame(width: 77)
                Color.clear.frame(width: 22, height: 1)
            }.font(FFont.caption.weight(.semibold)).foregroundStyle(Theme.ink2)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(PlayerShortcutAction.allCases) { action in
                        HStack(spacing: 10) {
                            Text(action.label).font(FFont.body.weight(.medium))
                            Spacer()
                            keyButton(action, 0)
                            keyButton(action, 1)
                            let customized = store.settings.playerShortcuts.keys(action) != [action.initial, nil]
                            Button { reset(action, replacing: false) } label: { Image(systemName: "arrow.counterclockwise") }
                                .buttonStyle(.plain).frame(width: 22)
                                .help("Restore default").accessibilityLabel("Restore default for " + action.label)
                                .disabled(!customized).opacity(customized ? 1 : 0).accessibilityHidden(!customized)
                        }.padding(.vertical, 7)
                        Divider()
                    }
                }
            }
            HStack {
                Button("Reset all shortcuts…") { confirmReset = true }
                Spacer()
                PillButton(title: "Done", height: 32) { dismiss() }
            }
        }
        .padding(24).frame(minWidth: 520, idealWidth: 540, minHeight: 420, idealHeight: 550)
        .background(Theme.canvas).foregroundStyle(Theme.ink)
        .sheet(item: $recording) { slot in PlayerShortcutCapture(slot: slot, profileID: profileID) }
        .alert("Reset this profile’s shortcuts?", isPresented: $confirmReset) {
            Button("Cancel", role: .cancel) {}
            Button("Reset all") { if Settings.shared.activeProfileID == profileID { Settings.shared.playback.playerShortcuts = PlayerShortcuts() } }
        }
        .alert("Reassign the default key?", isPresented: Binding(get: { resetConflict != nil }, set: { if !$0 { resetConflict = nil } })) {
            if let action = resetConflict { Button("Reassign and reset") { reset(action, replacing: true) } }
            Button("Cancel", role: .cancel) { resetConflict = nil }
        } message: { Text("Another action currently uses this key.") }
    }

    private func keyButton(_ action: PlayerShortcutAction, _ index: Int) -> some View {
        let key = store.settings.playerShortcuts.keys(action)[index]
        return Button { recording = .init(action: action, index: index) } label: {
            Text(key.map { PlayerShortcuts.display($0) } ?? "Set key")
                .font(FFont.caption.weight(.semibold)).foregroundStyle(key == nil ? Theme.ink2 : Theme.ink)
                .frame(width: 77, height: 30)
                .background(Theme.ink.opacity(key == nil ? 0.035 : 0.10), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.ink.opacity(0.13)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(action.label + (index == 0 ? ", primary shortcut" : ", alternate shortcut"))
        .accessibilityValue(key.map { PlayerShortcuts.display($0) } ?? "Unassigned")
    }

    private func reset(_ action: PlayerShortcutAction, replacing: Bool) {
        guard Settings.shared.activeProfileID == profileID else { dismiss(); return }
        var map = store.settings.playerShortcuts
        do {
            try map.reset(action, replacing: replacing)
            Settings.shared.playback.playerShortcuts = map
            resetConflict = nil
        } catch { resetConflict = action }
    }
}

private struct PlayerShortcutCapture: View {
    let slot: PlayerShortcuts.Slot
    let profileID: UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var candidate: String?
    @State private var problem: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(slot.action.label).font(FFont.page)
            Text(candidate.map { "Reassign " + PlayerShortcuts.display($0) + "?" } ?? "Press the new shortcut. Escape cancels.")
                .font(FFont.body)
            if let problem { Text(problem).font(FFont.caption).foregroundStyle(Theme.ink2) }
            KeyCaptureResponder(paused: candidate != nil, capture: { event in
                guard let chord = PlayerShortcuts.chord(for: event) else {
                    problem = "Choose a letter, number, arrow, Space or punctuation key. System and navigation keys stay reserved."
                    return
                }
                apply(chord, replace: false)
            }, cancel: { dismiss() })
            .frame(maxWidth: .infinity, minHeight: 32)
            HStack {
                Button("Clear shortcut") { apply(nil, replace: false) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if let candidate {
                    PillButton(title: "Reassign", height: 32, isOn: true) { apply(candidate, replace: true) }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24).frame(width: 420).background(Theme.canvas).foregroundStyle(Theme.ink)
    }

    private func apply(_ key: String?, replace: Bool) {
        guard Settings.shared.activeProfileID == profileID else { dismiss(); return }
        var map = Settings.shared.playback.playerShortcuts
        do {
            try map.set(key, at: slot, replacing: replace)
            Settings.shared.playback.playerShortcuts = map
            dismiss()
        } catch PlayerShortcuts.EditError.occupied(let other) {
            candidate = key
            problem = "Currently assigned to “" + other.action.label + "”."
        } catch { problem = "This key is reserved." }
    }
}

private struct KeyCaptureResponder: NSViewRepresentable {
    let paused: Bool
    let capture: (NSEvent) -> Void
    let cancel: () -> Void
    func makeNSView(context: Context) -> Recorder { Recorder() }
    func updateNSView(_ view: Recorder, context: Context) {
        view.capture = capture; view.cancel = cancel; view.paused = paused
    }
    final class Recorder: NSButton {
        override init(frame: NSRect) {
            super.init(frame: frame)
            title = "Record shortcut"
            bezelStyle = .rounded
            target = self
            action = #selector(focusRecorder)
            setAccessibilityLabel("Record shortcut keys")
        }
        required init?(coder: NSCoder) { super.init(coder: coder) }
        @objc private func focusRecorder() { window?.makeFirstResponder(self) }
        var capture: ((NSEvent) -> Void)?
        var cancel: (() -> Void)?
        var paused = false
        override var acceptsFirstResponder: Bool { true }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in guard let self else { return }; window?.makeFirstResponder(self) }
        }
        override func keyDown(with event: NSEvent) {
            let flags = event.modifierFlags.intersection([.command,.option,.control,.shift])
            if flags.contains(.command) || (flags.contains(.control) && flags.contains(.option)) {
                super.keyDown(with: event)
            } else if event.keyCode == 48 {
                if flags == .shift { window?.selectPreviousKeyView(self) } else { window?.selectNextKeyView(self) }
            } else if event.keyCode == 53 { cancel?() }
            else if !paused && !event.isARepeat { capture?(event) }
            else { super.keyDown(with: event) }
        }
    }
}
