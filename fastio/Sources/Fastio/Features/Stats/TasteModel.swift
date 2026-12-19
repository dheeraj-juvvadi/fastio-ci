import FastioRecs
import Foundation
import Observation

@MainActor @Observable
final class TasteModel {
    typealias Action = TasteControls.Action
    typealias Loader = @Sendable () async throws -> TasteReport

    private struct Change {
        let entry: TasteEntry
        let previous: Action
    }

    enum Issue { case notReady, wrongProfile, loadFailed, saveFailed }

    private(set) var mode: TasteMode
    private(set) var report: TasteReport?
    private(set) var year = 0
    private(set) var choices: [TasteTarget: Action] = [:]
    private(set) var issue: Issue?
    private(set) var status: String?
    private(set) var saving = false
    private var years = [Int: TasteYear]()
    private var undoStack = [Change]()
    private var selections = [Int: Int]()
    private let loader: Loader
    private let permitted: () -> Bool
    private let didChange: () -> Void
    @ObservationIgnored private var read: Task<Void, Never>?
    @ObservationIgnored private var write: Task<Void, Never>?

    init(initial: TasteMode, loader: @escaping Loader, permitted: @escaping () -> Bool,
         didChange: @escaping () -> Void) {
        mode = initial
        self.loader = loader
        self.permitted = permitted
        self.didChange = didChange
    }

    var annual: TasteYear? { years[year] }
    var canUndo: Bool { !undoStack.isEmpty && !saving }
    var eras: [TasteInterval] { mode == .wrapped ? annual?.eras ?? [] : report?.eras ?? [] }

    var people: [TasteEntry] {
        guard let report else { return [] }
        if mode == .wrapped { return annual?.people ?? [] }
        // A user can pin a person in an earlier Wrapped outside today's ranking.
        var rows = report.people
        var seen = Set(rows.map(\.id))
        for key in years.keys.sorted() {
            for person in years[key]?.people ?? [] where choices[person.id] != nil && seen.insert(person.id).inserted {
                rows.append(person)
            }
        }
        return rows
    }

    private var eraKey: Int { mode == .overview ? 0 : year }

    var selected: Int {
        let rows = eras
        if let index = selections[eraKey], rows.indices.contains(index) { return index }
        if mode == .wrapped {
            return rows.indices.max { rows[$0].watches < rows[$1].watches } ?? 0
        }
        return rows.lastIndex(where: \.current) ?? max(rows.count - 1, 0)
    }

    func select(_ index: Int) {
        guard eras.indices.contains(index) else { return }
        selections[eraKey] = index
    }

    func switchMode(_ value: TasteMode) {
        guard mode != value else { return }
        mode = value
        read?.cancel()
        read = nil
        if issue != .saveFailed { issue = nil }
        load()
    }

    func adjacentYear(_ direction: Int) -> Int? {
        guard let list = report?.years, let index = list.firstIndex(of: year),
              list.indices.contains(index + direction) else { return nil }
        return list[index + direction]
    }

    @discardableResult
    func moveYear(_ direction: Int) -> Task<Void, Never>? {
        guard mode == .wrapped, let next = adjacentYear(direction) else { return nil }
        read?.cancel()
        read = nil
        year = next
        return load()
    }

    @discardableResult
    func load() -> Task<Void, Never>? {
        guard permitted(), read == nil else { return read }
        if issue != .saveFailed { issue = nil }
        if let report {
            guard mode == .wrapped, annual == nil else { return nil }
            let requested = year
            read = Task { [weak self] in
                do {
                    let value = try await report.yearData(requested)
                    guard let self, !Task.isCancelled, permitted(), year == requested else { return }
                    years[requested] = value
                    read = nil
                } catch { self?.failed(error) }
            }
        } else {
            let loader = self.loader
            read = Task { [weak self] in
                do {
                    let value = try await loader()
                    guard let self, !Task.isCancelled, permitted() else { return }
                    report = value
                    choices = value.choices
                    year = value.latest.year
                    years[year] = value.latest
                    read = nil
                } catch { self?.failed(error) }
            }
        }
        return read
    }

    private func failed(_ error: Error) {
        guard !Task.isCancelled, permitted() else { return }
        read = nil
        switch error {
        case TasteReport.Problem.notReady: issue = .notReady
        case TasteReport.Problem.wrongProfile: issue = .wrongProfile
        default: issue = .loadFailed
        }
    }

    /// The shell retains hidden tabs. Release the profile snapshot and any
    /// uncommitted work when leaving Stats, even without a view disappearance.
    func stop() {
        read?.cancel()
        read = nil
        write?.cancel()
        write = nil
        report = nil
        years = [:]
        selections = [:]
        choices = [:]
        undoStack = []
        saving = false
        status = nil
        issue = nil
    }

    @discardableResult
    func toggle(_ entry: TasteEntry, _ action: Action) -> Task<Void, Never>? {
        let next: Action = choices[entry.id] == action ? .clear : action
        return apply(entry, next, undo: false)
    }

    @discardableResult
    func undo() -> Task<Void, Never>? {
        guard let change = undoStack.last else { return nil }
        return apply(change.entry, change.previous, undo: true)
    }

    private func apply(_ entry: TasteEntry, _ action: Action, undo: Bool) -> Task<Void, Never>? {
        guard !saving, permitted(), let report else { return nil }
        let previous = choices[entry.id] ?? .clear
        guard previous != action else { return nil }
        saving = true
        issue = nil
        write = Task { [weak self] in
            guard let self, !Task.isCancelled, permitted() else { return }
            do {
                try await report.save(entry.id, action)
                guard !Task.isCancelled, permitted() else { return }
                if undo { _ = undoStack.popLast() }
                else { undoStack.append(Change(entry: entry, previous: previous)) }
                choices[entry.id] = action == .clear ? nil : action
                let state = action == .pin ? "pinned" : action == .mute ? "muted" : "back to default"
                status = "\(entry.name) is \(state) in For You."
                didChange()
            } catch {
                guard !Task.isCancelled, permitted() else { return }
                issue = .saveFailed
            }
            saving = false
            write = nil
        }
        return write
    }
}
