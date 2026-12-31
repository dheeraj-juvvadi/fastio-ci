import Foundation
import Combine
import Dispatch

@MainActor
final class SearchHistoryStore: ObservableObject {
    static let shared = SearchHistoryStore()
    static let maxRecentSearches = 10
    @Published private(set) var recent: [String] = []
    @Published private(set) var canUndoClear = false
    @Published var enabled = true {
        didSet { if !loading { defaults.set(enabled, forKey: enabledKey) } }
    }
    private struct Snapshot: Sendable {
        let generation: UInt64
        let recent: [String]
    }

    private let directory: URL
    private let defaults: UserDefaults
    private let migrateLegacy: Bool
    private let write: @Sendable (URL, [String]) throws -> Void
    private let writeQueue = DispatchQueue(label: "com.fastio.search-history.save", qos: .utility)
    private var generation: UInt64 = 0
    private var pending: [URL: Snapshot] = [:]
    private var saveTask: Task<Void, Never>?
    private var profileID: UUID?
    private var subscription: AnyCancellable?
    private var removed: [String] = []
    private var loading = false
    private var enabledKey: String { "fastio.searchHistory.enabled.\(profileID?.uuidString ?? "guest")" }
    private var fileURL: URL { ProfileLibraryStorage.file("search-history", profileID: profileID, in: directory) }
    var visible: [String] { enabled ? recent : [] }

    private convenience init() {
        self.init(profileID: Settings.shared.activeProfileID, directory: StoreLocation.directory,
                  defaults: .standard, migrateLegacy: true)
        subscription = Settings.shared.$activeProfileID.dropFirst().removeDuplicates().sink { [weak self] id in
            self?.syncProfile(id)
        }
    }

    init(profileID: UUID?, directory: URL, defaults: UserDefaults, migrateLegacy: Bool = false,
         write: @escaping @Sendable (URL, [String]) throws -> Void = { url, values in
             try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
             try JSONEncoder().encode(values).write(to: url, options: .atomic)
         }) {
        self.directory = directory
        self.defaults = defaults
        self.migrateLegacy = migrateLegacy
        self.write = write
        syncProfile(profileID)
    }

    func syncProfile(_ id: UUID?) {
        generation &+= 1
        profileID = id
        loading = true
        enabled = defaults.object(forKey: enabledKey) as? Bool ?? true
        loading = false
        recent = []; removed = []; canUndoClear = false
        let url = fileURL
        // A quick A → B → A switch must see even a pending clear, before the file catches up.
        if let snapshot = pending[url] {
            recent = snapshot.recent
            return
        }
        if migrateLegacy {
            ProfileLibraryStorage.prepare(url, legacyName: "search-history",
                                          migrateLegacy: ProfileLibraryStorage.mayMigrate(to: id))
        }
        if let data = try? Data(contentsOf: url),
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
        generation &+= 1
        pending[fileURL] = Snapshot(generation: generation, recent: recent)
        guard saveTask == nil else { return }
        // Coalesce edits in this actor turn, then keep only the latest per file during I/O.
        saveTask = Task { await drainSaves() }
    }

    private func drainSaves() async {
        defer { saveTask = nil }
        while let (url, snapshot) = pending.first {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                writeQueue.async { [write] in
                    defer { done.resume() }
                    do { try write(url, snapshot.recent) }
                    catch { print(LogRedaction.redact("[fastio] Search history could not be saved.")) }
                }
            }
            // Only retire the exact snapshot written. A newer edit may now own the same URL.
            if pending[url]?.generation == snapshot.generation { pending[url] = nil }
        }
    }

    func flushForTests() async { await saveTask?.value }
}
