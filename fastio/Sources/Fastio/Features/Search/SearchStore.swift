import Foundation
import Combine

@MainActor
final class SearchHistoryStore: ObservableObject {
    static let shared = SearchHistoryStore()
    static let maxRecentSearches = 10
    @Published private(set) var recent: [String] = []
    @Published private(set) var canUndoClear = false
    @Published var enabled = true {
        didSet { if !loading { UserDefaults.standard.set(enabled, forKey: enabledKey) } }
    }
    private var profileID: UUID?
    private var subscription: AnyCancellable?
    private var removed: [String] = []
    private var loading = false
    private var enabledKey: String { "fastio.searchHistory.enabled.\(profileID?.uuidString ?? "guest")" }
    private var fileURL: URL { ProfileLibraryStorage.file("search-history", profileID: profileID) }
    var visible: [String] { enabled ? recent : [] }

    private init() {
        syncProfile(Settings.shared.activeProfileID)
        subscription = Settings.shared.$activeProfileID.dropFirst().removeDuplicates().sink { [weak self] id in
            self?.syncProfile(id)
        }
    }

    private func syncProfile(_ id: UUID?) {
        profileID = id
        loading = true
        enabled = UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
        loading = false
        recent = []; removed = []; canUndoClear = false
        ProfileLibraryStorage.prepare(fileURL, legacyName: "search-history",
                                      migrateLegacy: ProfileLibraryStorage.mayMigrate(to: id))
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            recent = normalized(decoded)
        }
    }

    func record(_ query: String) {
        guard enabled else { return }
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        recent = normalized([value] + recent)
        save()
    }

    func remove(_ query: String) {
        recent.removeAll { $0 == query }
        save()
    }

    func clear() {
        guard !recent.isEmpty else { return }
        removed = recent
        recent = []
        canUndoClear = true
        save()
    }

    func undoClear() {
        guard canUndoClear else { return }
        recent = normalized(recent + removed)
        removed = []; canUndoClear = false
        save()
    }

    private func normalized(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return Array(values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }.prefix(Self.maxRecentSearches))
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(recent).write(to: fileURL, options: .atomic)
        } catch {
            print(LogRedaction.redact("[fastio] Search history could not be saved."))
        }
    }
}
