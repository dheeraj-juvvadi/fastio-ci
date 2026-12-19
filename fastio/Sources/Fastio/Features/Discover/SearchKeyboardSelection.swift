import Foundation

/// Keyboard highlight over the search field's flattened targets
/// (recent queries when the field is empty, result items otherwise).
struct SearchKeyboardSelection: Equatable {
    private(set) var index: Int?

    var hasSelection: Bool { index != nil }

    mutating func move(by delta: Int, count: Int) {
        guard count > 0 else {
            index = nil
            return
        }
        guard let current = index else {
            index = delta >= 0 ? 0 : count - 1
            return
        }
        index = min(max(current + delta, 0), count - 1)
    }

    mutating func clear() {
        index = nil
    }

    /// The stored index clamped to a target list that changed asynchronously.
    func resolvedIndex(count: Int) -> Int? {
        guard count > 0, let index else { return nil }
        return min(max(index, 0), count - 1)
    }
}
