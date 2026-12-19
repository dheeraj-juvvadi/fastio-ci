import Combine
import SwiftUI

/// An edit captures one property, so undo cannot overwrite an unrelated preference.
@MainActor
struct SettingsLedgerEdit {
    let restore: () -> Void

    static func apply<Value: Equatable>(_ value: Value, to binding: Binding<Value>) -> Self? {
        let previous = binding.wrappedValue
        guard previous != value else { return nil }
        binding.wrappedValue = value
        return capturing(previous, in: binding)
    }

    static func capturing<Value: Equatable>(_ previous: Value, in binding: Binding<Value>) -> Self? {
        let applied = binding.wrappedValue
        guard applied != previous else { return nil }
        return Self {
            guard binding.wrappedValue == applied else { return }
            binding.wrappedValue = previous
        }
    }
}

@MainActor @Observable
final class SettingsLedgerHistory {
    private(set) var revision = 0
    private(set) var scopeRevision = 0
    private var entries: [(String, [SettingsLedgerEdit])] = []
    @ObservationIgnored private var profileChanges: AnyCancellable?

    init(activeProfile: Published<UUID?>.Publisher? = nil) {
        if let activeProfile { observeProfile(activeProfile) }
    }

    // Subscribe once for the mounted ledger. SwiftUI also initializes
    // temporary State values when the containing shell updates.
    func observeProfile(_ activeProfile: Published<UUID?>.Publisher) {
        guard profileChanges == nil else { return }
        profileChanges = activeProfile.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.clear()
        }
    }

    var lastAction: String? { entries.last?.0 }

    func record(_ label: String, edits: [SettingsLedgerEdit]) {
        guard !edits.isEmpty else { return }
        entries.append((label, edits))
        if entries.count > 40 { entries.removeFirst() }
        revision += 1
    }

    func undo() {
        guard let (_, edits) = entries.popLast() else { return }
        edits.reversed().forEach { $0.restore() }
        revision += 1
    }

    func clear() {
        scopeRevision += 1
        entries.removeAll()
        revision += 1
    }

    func reset(_ fields: [SettingsLedgerField], label: String) {
        record(label, edits: fields.compactMap { $0.reset() })
    }
}

/// SwiftUI reports pointer tracking through onEditingChanged. Writes outside
/// that interval (keyboard and accessibility adjustments) are individual edits.
@MainActor
final class SettingsLedgerSliderEdit {
    private var gesture: (initialValue: Double, scopeRevision: Int)?

    func set(_ value: Double, in binding: Binding<Double>, title: String, history: SettingsLedgerHistory?) {
        if let gesture {
            guard gesture.scopeRevision == history?.scopeRevision else { return }
            binding.wrappedValue = value
        } else if let history {
            if let edit = SettingsLedgerEdit.apply(value, to: binding) {
                history.record(title, edits: [edit])
            }
        } else {
            binding.wrappedValue = value
        }
    }

    func editingChanged(_ editing: Bool, binding: Binding<Double>, title: String, history: SettingsLedgerHistory?) {
        if editing {
            if let history, gesture == nil {
                gesture = (binding.wrappedValue, history.scopeRevision)
            }
        } else if let gesture {
            self.gesture = nil
            guard let history, gesture.scopeRevision == history.scopeRevision,
                  let edit = SettingsLedgerEdit.capturing(gesture.initialValue, in: binding) else { return }
            history.record(title, edits: [edit])
        }
    }
}

struct SettingsLedgerSlider: View {
    let title: String
    let value: Binding<Double>
    let range: ClosedRange<Double>
    let step: Double
    let history: SettingsLedgerHistory?
    @State private var edit = SettingsLedgerSliderEdit()

    var body: some View {
        Slider(value: Binding(
            get: { min(range.upperBound, max(range.lowerBound, value.wrappedValue)) },
            set: { edit.set($0, in: value, title: title, history: history) }
        ), in: range, step: step) {
            Text(title)
        } onEditingChanged: {
            edit.editingChanged($0, binding: value, title: title, history: history)
        }
        .labelsHidden()
        .tint(.white)
    }
}

@MainActor
struct SettingsLedgerField: Identifiable {
    let chapter: SettingsChapter
    let title: String
    let isChanged: () -> Bool
    let current: () -> String
    // Only reset help needs a formatted default. Counting changed fields on
    // first presentation should not format every number and language label.
    private let defaultLabel: () -> String
    var defaultValue: String { defaultLabel() }
    let reset: () -> SettingsLedgerEdit?
    var control: ((SettingsLedgerHistory) -> AnyView)?
    var proposal: ((String) -> SettingsLedgerProposal?)?
    var isAvailable: () -> Bool = { true }

    init<Value: Equatable>(chapter: SettingsChapter, title: String, binding: Binding<Value>,
                          defaultValue: Value, format: @escaping (Value) -> String) {
        self.chapter = chapter
        self.title = title
        self.isChanged = { binding.wrappedValue != defaultValue }
        self.current = { format(binding.wrappedValue) }
        self.defaultLabel = { format(defaultValue) }
        self.reset = { SettingsLedgerEdit.apply(defaultValue, to: binding) }
    }

    nonisolated var id: String { "\(chapter.title)/\(title)" }
    func matches(_ query: String) -> Bool {
        query.isEmpty || title.localizedCaseInsensitiveContains(query) || chapter.title.localizedCaseInsensitiveContains(query)
    }
}

@MainActor
struct SettingsLedgerProposal {
    let value: String
    let number: Double
    let apply: (SettingsLedgerHistory) -> Void
}
