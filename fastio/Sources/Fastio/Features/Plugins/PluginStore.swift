import Foundation
import Combine
import CryptoKit

@MainActor final class PluginStore: ObservableObject {
    static let shared = PluginStore()
    @Published private(set) var repositories: [PluginRepositoryEntry] = []
    @Published private(set) var error: String?
    @Published private(set) var busy = false
    struct Scope: Equatable {
        let viewer: UUID?
        let owner: UUID?
        var usesPrimary: Bool { viewer != owner }
    }

    @Published private(set) var scope: Scope
    var usesPrimary: Bool { scope.usesPrimary }
    private let currentScope: () -> Scope
    private let fileFor: (UUID?) -> URL
    private var subscription: AnyCancellable?
    private var installID: UUID?
    private var file: URL { fileFor(scope.owner) }

    private convenience init() {
        self.init(currentScope: {
            let viewer = Settings.shared.activeProfileID
            return Scope(viewer: viewer, owner: Self.resolvedProfileID(viewer))
        }, fileFor: { ProfileLibraryStorage.file("plugins", profileID: $0) })
        subscription = Settings.shared.$activeProfileID.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reload() }
    }

    init(currentScope: @escaping () -> Scope, fileFor: @escaping (UUID?) -> URL) {
        self.currentScope = currentScope
        self.fileFor = fileFor
        scope = currentScope()
        repositories = Self.loadRepositories(from: fileFor(scope.owner))
    }

    /// Re-read after a profile switch or a change to primary-profile sharing.
    func reload() {
        installID = nil
        scope = currentScope()
        repositories = Self.loadRepositories(from: file)
        error = nil
        busy = false
    }

    func isCurrent(_ expected: Scope) -> Bool {
        expected == scope && expected == currentScope()
    }

    static func loadRepositories(from file: URL) -> [PluginRepositoryEntry] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        guard let decoded = try? JSONDecoder().decode([PluginRepositoryEntry].self, from: data) else {
            UnreadableFile.preserve(file)
            return []
        }
        return decoded
    }

    private static func resolvedProfileID(_ id: UUID?) -> UUID? {
        guard let id,
              let profile = Settings.shared.profiles.first(where: { $0.id == id }),
              profile.usesPrimaryPlugins,
              let primary = Settings.shared.profiles.first,
              primary.id != id else { return id }
        return primary.id
    }

    func install(_ address: String, replacing id: UUID? = nil, in expected: Scope) async -> Bool {
        guard !busy, isCurrent(expected) else { return false }
        busy = true; error = nil
        let operation = UUID()
        installID = operation
        defer { if installID == operation { busy = false; installID = nil } }
        do {
            let (normalized, manifest, code) = try await PluginRepositoryClient.fetch(address)
            guard isCurrent(expected), installID == operation, !Task.isCancelled else { return false }
            guard !repositories.contains(where: { $0.address == normalized && $0.id != id }) else {
                throw SourceServiceError.unsupported("This repository is already installed. Use Update to refresh it.")
            }
            var entry = PluginRepositoryEntry(address: normalized, manifest: manifest)
            if let old = repositories.first(where: { $0.id == id }) {
                entry.id = old.id; entry.enabled = old.enabled; entry.disabledScraperIDs = old.disabledScraperIDs
                entry.scraperSettings = old.scraperSettings
            }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            for (scraperID, text) in code { try text.write(to: codeFile(entry.id, scraperID), atomically: true, encoding: .utf8) }
            let old = repositories
            if let index = repositories.firstIndex(where: { $0.id == id }) { repositories[index] = entry }
            else { repositories.append(entry) }
            do { try persist() } catch { repositories = old; throw error }
            return true
        } catch {
            guard isCurrent(expected), installID == operation, !Task.isCancelled else { return false }
            self.error = LogRedaction.redact((error as? SourceServiceError)?.errorDescription ?? "Could not install this repository. Check its manifest and retry.")
            return false
        }
    }

    func setEnabled(_ enabled: Bool, repositoryID: UUID, scraperID: String? = nil, in expected: Scope) {
        guard isCurrent(expected), let index = repositories.firstIndex(where: { $0.id == repositoryID }) else { return }
        var next = repositories
        if let scraperID {
            guard next[index].enabled, next[index].toggleableIDs.contains(scraperID) else { return }
            if enabled { next[index].disabledScraperIDs.remove(scraperID) }
            else { next[index].disabledScraperIDs.insert(scraperID) }
        } else { next[index].enabled = enabled }
        save(next)
    }

    func setAllProviders(_ enabled: Bool, repositoryID: UUID, in expected: Scope) {
        guard isCurrent(expected), let index = repositories.firstIndex(where: { $0.id == repositoryID }),
              repositories[index].enabled else { return }
        var next = repositories
        let ids = next[index].toggleableIDs
        guard !ids.isEmpty else { return }
        if enabled { next[index].disabledScraperIDs.subtract(ids) }
        else { next[index].disabledScraperIDs.formUnion(ids) }
        save(next)
    }

    func move(_ id: UUID, by offset: Int, in expected: Scope) {
        guard isCurrent(expected), let index = repositories.firstIndex(where: { $0.id == id }),
              (offset == -1 || offset == 1), repositories.indices.contains(index + offset) else { return }
        var next = repositories
        next.swapAt(index, index + offset)
        save(next)
    }

    func remove(_ id: UUID, in expected: Scope) {
        guard isCurrent(expected) else { return }
        save(repositories.filter { $0.id != id })
    }

    func offersStreams(type: String, repositoryID: UUID? = nil, scraperID: String? = nil) -> Bool {
        if !isCurrent(scope) { reload() }
        return repositories.contains { repository in
            repository.enabled && (repositoryID == nil || repository.id == repositoryID)
                && availableScrapers(repository, type: type).contains { scraperID == nil || $0.id == scraperID }
        }
    }

    private func availableScrapers(_ repository: PluginRepositoryEntry, type: String) -> [PluginManifestScraper] {
        let kind = type == "series" ? "tv" : type
        return repository.manifest.scrapers.filter { scraper in
            scraper.availableOnMac && scraper.enabled != false && !repository.disabledScraperIDs.contains(scraper.id)
                && (scraper.supportedTypes ?? ["movie", "tv"]).contains(kind)
        }
    }

    func sources(type: String) -> [PluginExecutionSource] {
        if !isCurrent(scope) { reload() }
        return repositories.filter(\.enabled).flatMap { repository in
            availableScrapers(repository, type: type).compactMap { scraper in
                guard let code = try? String(contentsOf: codeFile(repository.id, scraper.id), encoding: .utf8) else { return nil }
                return PluginExecutionSource(repository: repository, scraper: scraper, code: code)
            }
        }
    }

    func testSource(repository: PluginRepositoryEntry, scraper: PluginManifestScraper, in expected: Scope) throws -> PluginExecutionSource {
        guard isCurrent(expected), repositories.contains(where: { $0.id == repository.id }),
              scraper.availableOnMac, scraper.enabled != false else {
            throw SourceServiceError.unsupported("This provider is unavailable.")
        }
        let code = try String(contentsOf: codeFile(repository.id, scraper.id), encoding: .utf8)
        return PluginExecutionSource(repository: repository, scraper: scraper, code: code)
    }

    func saveSettings(_ values: [String: PluginSettingValue], scraperID: String, repositoryID: UUID,
                      in expected: Scope) throws {
        guard isCurrent(expected),
              let index = repositories.firstIndex(where: { $0.id == repositoryID }),
              repositories[index].manifest.scrapers.contains(where: { $0.id == scraperID }) else {
            throw SourceServiceError.unsupported("The profile or provider has changed. Reopen its settings.")
        }
        let old = repositories[index].scraperSettings
        var updated = old ?? [:]
        updated[scraperID] = values
        repositories[index].scraperSettings = updated
        do { try persist() } catch { repositories[index].scraperSettings = old; throw error }
    }

    private func codeFile(_ repository: UUID, _ scraper: String) -> URL {
        let hash = SHA256.hash(data: Data(scraper.utf8)).map { String(format: "%02x", $0) }.joined()
        return file.deletingLastPathComponent().appendingPathComponent("plugin-\(repository)-\(hash).js")
    }
    private func save(_ next: [PluginRepositoryEntry]) {
        do {
            try persist(next)
            repositories = next
            error = nil
        } catch { self.error = "Could not save plugin preferences." }
    }
    private func persist(_ entries: [PluginRepositoryEntry]? = nil) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(entries ?? repositories).write(to: file, options: .atomic)
    }
}
