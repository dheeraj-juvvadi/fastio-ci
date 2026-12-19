import Foundation

/// Launch-only decisions. A selection never activates a protected profile directly,
/// including the last used profile or an edit request.
struct ProfilePickerState {
    enum Item: Hashable {
        case profile(UUID)
        case add
    }

    enum Action: Equatable {
        case enter(Profile)
        case edit(Profile)
        case create
    }

    struct Challenge: Identifiable {
        let id = UUID()
        let profile: Profile
        let editing: Bool

        func matches(_ current: Profile) -> Bool {
            // A failed attempt can advance the deadline without changing the target.
            var original = profile
            original.pinLockedUntil = current.pinLockedUntil
            return original == current && current.isLocked
        }
    }

    var selection: Item?
    var editing = false
    private(set) var challenge: Challenge?

    static func items(_ profiles: [Profile]) -> [Item] {
        profiles.map { .profile($0.id) } + (profiles.count < Profile.maxProfiles ? [.add] : [])
    }

    static func digits(_ text: String) -> String {
        String(text.lazy.filter(\.isNumber).prefix(4))
    }

    static func shortcut(_ characters: String, profiles: [Profile]) -> Item? {
        guard characters.count == 1, let number = Int(characters),
              (1...Profile.maxProfiles).contains(number), profiles.indices.contains(number - 1) else { return nil }
        return .profile(profiles[number - 1].id)
    }

    mutating func reconcile(_ profiles: [Profile], active: UUID?) {
        if let challenge, !profiles.contains(where: challenge.matches) { self.challenge = nil }
        let items = Self.items(profiles)
        if let selection, items.contains(selection) { return }
        selection = active.map(Item.profile).flatMap { items.contains($0) ? $0 : nil } ?? items.first
    }

    mutating func choose(_ item: Item, in profiles: [Profile]) -> Action? {
        guard challenge == nil, Self.items(profiles).contains(item) else { return nil }
        selection = item
        guard case .profile(let id) = item else { return .create }
        guard let profile = profiles.first(where: { $0.id == id }) else { return nil }
        if profile.isLocked {
            challenge = Challenge(profile: profile, editing: editing)
            return nil
        }
        return editing ? .edit(profile) : .enter(profile)
    }

    mutating func cancelPIN() { challenge = nil }

    /// Called only after ProfileChoice.verify. A late response cannot complete a
    /// newer challenge, even if the same profile was picked again.
    mutating func complete(_ attempt: UUID, accepted: Bool, in profiles: [Profile], now: Date = Date()) -> Action? {
        guard accepted, let challenge, challenge.id == attempt,
              let live = profiles.first(where: challenge.matches),
              (live.pinLockedUntil ?? .distantPast) <= now else { return nil }
        self.challenge = nil
        return challenge.editing ? .edit(live) : .enter(live)
    }
}

struct ProfilePickerLayout {
    enum Direction { case left, right, up, down }

    let count: Int
    let columns: Int
    let pitch: CGFloat
    let diameter: CGFloat
    let compact: Bool
    let top: CGFloat
    var cellWidth: CGFloat { max(1, pitch - 12) }
    var rows: Int { (count + columns - 1) / columns }

    init(width: CGFloat, height: CGFloat, count: Int) {
        self.count = max(0, count)
        let available = max(1, width - (width < 600 ? 32 : 64))
        let capacity = min(count, max(1, Int(available / 144)))
        // Keep five or six items balanced when a single row no longer fits.
        columns = max(1, capacity < count ? min(3, capacity) : capacity)
        pitch = min(216, floor(available / CGFloat(columns)))
        compact = width < 600 || height < 550 || pitch < 172
        diameter = max(1, min(compact ? 96 : 120, pitch - 28))
        let rowCount = (max(0, count) + columns - 1) / columns
        let rowHeight = diameter + (compact ? 84 : 96)
        let occupied = CGFloat(rowCount) * rowHeight + CGFloat(max(0, rowCount - 1)) * 28
        top = max(16, min(height * 250 / 900, (height - occupied - 104) / 2))
    }

    func rowCount(at row: Int) -> Int { min(columns, max(0, count - row * columns)) }

    func centerX(at index: Int) -> CGFloat {
        let rowLength = rowCount(at: index / columns)
        return (CGFloat(index % columns) - CGFloat(rowLength - 1) / 2) * pitch
    }

    func move(from index: Int, toward direction: Direction) -> Int? {
        guard (0..<count).contains(index) else { return nil }
        let column = index % columns
        let row = index / columns
        switch direction {
        case .left: return column == 0 ? index : index - 1
        case .right: return column + 1 >= rowCount(at: row) ? index : index + 1
        case .up, .down:
            let next = row + (direction == .up ? -1 : 1)
            guard (0..<rows).contains(next) else { return index }
            let range = (next * columns)..<(next * columns + rowCount(at: next))
            return range.min { abs(centerX(at: $0) - centerX(at: index)) < abs(centerX(at: $1) - centerX(at: index)) }
        }
    }
}
