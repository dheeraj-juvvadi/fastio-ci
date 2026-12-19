import AppKit
import Foundation

enum PlayerShortcutAction: String, CaseIterable, Identifiable, Sendable {
    case pause, seekBack, seekForward, volumeUp, volumeDown, mute, captions, fullscreen, frameBack, frameForward, normalSpeed
    var id: Self { self }
    var label: String {
        switch self {
        case .pause: "Play or pause"
        case .seekBack: "Seek backward"
        case .seekForward: "Seek forward"
        case .volumeUp: "Raise volume"
        case .volumeDown: "Lower volume"
        case .mute: "Mute or unmute"
        case .captions: "Toggle subtitles"
        case .fullscreen: "Toggle full screen"
        case .frameBack: "Previous frame"
        case .frameForward: "Next frame"
        case .normalSpeed: "Reset playback speed"
        }
    }
    var initial: String? {
        switch self {
        case .pause: "SPACE"
        case .seekBack: "LEFT"
        case .seekForward: "RIGHT"
        case .volumeUp: "UP"
        case .volumeDown: "DOWN"
        case .mute: "m"
        case .captions: "c"
        case .fullscreen: "f"
        case .frameBack: ","
        case .frameForward: "."
        case .normalSpeed: nil
        }
    }
}

struct PlayerShortcuts: Codable, Hashable, Sendable {
    struct Slot: Equatable, Identifiable {
        let action: PlayerShortcutAction
        let index: Int
        var id: String { action.rawValue + String(index) }
    }
    enum EditError: Error, Equatable { case reserved, occupied(Slot) }
    private var overrides: [String: [String?]] = [:]

    func keys(_ action: PlayerShortcutAction) -> [String?] {
        overrides[action.rawValue] ?? [action.initial, nil]
    }

    func holder(_ chord: String) -> Slot? {
        for action in PlayerShortcutAction.allCases {
            if let index = keys(action).firstIndex(of: chord) { return Slot(action: action, index: index) }
        }
        return nil
    }

    mutating func set(_ chord: String?, at slot: Slot, replacing: Bool = false) throws {
        guard (0..<2).contains(slot.index) else { throw EditError.reserved }
        if let chord {
            guard Self.valid(chord) else { throw EditError.reserved }
            if let old = holder(chord), old != slot {
                guard replacing else { throw EditError.occupied(old) }
                update(nil, at: old)
            }
        }
        update(chord, at: slot)
    }

    mutating func reset(_ action: PlayerShortcutAction, replacing: Bool = false) throws {
        var updated = self
        try updated.set(nil, at: .init(action: action, index: 1))
        try updated.set(action.initial, at: .init(action: action, index: 0), replacing: replacing)
        self = updated
    }

    private mutating func update(_ key: String?, at slot: Slot) {
        var pair = keys(slot.action)
        pair[slot.index] = key
        overrides[slot.action.rawValue] = pair == [slot.action.initial, nil] ? nil : pair
    }

    init() {}
    init(from decoder: Decoder) throws {
        let stored = try decoder.singleValueContainer().decode([String: [String?]].self)
        var seen = Set<String>()
        for action in PlayerShortcutAction.allCases {
            let pair = stored[action.rawValue] ?? [action.initial, nil]
            guard pair.count == 2, pair.compactMap({ $0 }).allSatisfy({ Self.valid($0) && seen.insert($0).inserted }) else {
                self = Self()
                return
            }
            if stored[action.rawValue] != nil { overrides[action.rawValue] = pair }
        }
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(overrides)
    }

    private static let named = ["SPACE","LEFT","RIGHT","UP","DOWN"]
    static func valid(_ chord: String) -> Bool {
        let bits = chord.components(separatedBy: "+")
        guard let key = bits.last else { return false }
        let mods = Array(bits.dropLast())
        guard mods == ["Ctrl","Alt","Shift"].filter(mods.contains),
              !(mods.contains("Ctrl") && mods.contains("Alt")),
              !(mods.contains("Ctrl") && (key == "SPACE" || ["LEFT","RIGHT","UP","DOWN"].contains(key) || ["0","-","="].contains(key))) else { return false }
        let ascii = key.count == 1 && key.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) }
        if key.count == 1 && key.first?.isNumber == true && mods.contains("Shift") { return false }
        let punctuation = [",",".","/","-","=","[","]"].contains(key)
        return named.contains(key) || ascii || (punctuation && !mods.contains("Shift"))
    }

    static func chord(for event: NSEvent) -> String? {
        let flags = event.modifierFlags.intersection([.command,.control,.option,.shift])
        guard !flags.contains(.command) else { return nil }
        let key: String
        switch event.keyCode {
        case 49: key = "SPACE"
        case 123: key = "LEFT"
        case 124: key = "RIGHT"
        case 125: key = "DOWN"
        case 126: key = "UP"
        case 36, 48, 51, 53, 76, 103, 117: return nil
        default:
            guard let text = event.characters(byApplyingModifiers: []), text.count == 1 else { return nil }
            key = text.lowercased()
        }
        var parts: [String] = []
        if flags.contains(.control) { parts.append("Ctrl") }
        if flags.contains(.option) { parts.append("Alt") }
        if flags.contains(.shift) { parts.append("Shift") }
        let chord = (parts + [key]).joined(separator: "+")
        return valid(chord) ? chord : nil
    }

    // mpv represents a shifted letter by its uppercase character.
    static func mpvKey(_ chord: String) -> String {
        var parts = chord.components(separatedBy: "+")
        if let key = parts.last, key.utf8.count == 1, key.first?.isLetter == true, parts.contains("Shift") {
            parts.removeAll { $0 == "Shift" }; parts[parts.count - 1] = key.uppercased()
        }
        return parts.joined(separator: "+")
    }

    static func display(_ chord: String?) -> String {
        guard let chord else { return "Set key" }
        let symbols = ["Ctrl":"⌃","Alt":"⌥","Shift":"⇧","LEFT":"←","RIGHT":"→","UP":"↑","DOWN":"↓","SPACE":"Space"]
        return chord.components(separatedBy: "+").map { symbols[$0] ?? $0.uppercased() }.joined()
    }

    var payload: String {
        PlayerShortcutAction.allCases.map { action in
            action.rawValue + "=" + keys(action).compactMap { $0.map(Self.mpvKey) }.joined(separator: "|")
        }.joined(separator: "\n")
    }
}
