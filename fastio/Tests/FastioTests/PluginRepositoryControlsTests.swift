import AppKit
import CryptoKit
import XCTest
@testable import Fastio

@MainActor
final class PluginRepositoryControlsTests: XCTestCase {
    private func repo(_ name: String) throws -> PluginRepositoryEntry {
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data("""
        {"name":"\(name)","version":"1","scrapers":[
        {"id":"film","name":"Film","version":"1","filename":"f.js","supportedTypes":["movie"]},
        {"id":"tv","name":"Series","version":"1","filename":"s.js","supportedTypes":["tv"]},
        {"id":"disabled","name":"Retired","version":"1","filename":"d.js","enabled":false},
        {"id":"ios","name":"Mobile","version":"1","filename":"i.js","supportedPlatforms":["ios"]}]}
        """.utf8))
        return PluginRepositoryEntry(address: "https://fixture.test/\(name)/manifest.json", manifest: manifest)
    }

    func testCopyPreservesExactInstalledManifestURLIncludingConfiguration() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let address = "https://fixture.test/custom.json?config=A%2FB&language=en"
        XCTAssertTrue(PluginsSettingsScreen.copyManifestURL(address, to: board))
        XCTAssertEqual(board.string(forType: .string), address)
    }

    func testLegacyRecordMigratesWithoutLosingIdentityOrProviderSettings() throws {
        var initial = try repo("A")
        initial.scraperSettings = ["film": ["quality": .text("1080p")]]
        let data = try JSONEncoder().encode(initial)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["enabled", "updatedAt", "disabledScraperIDs"] { old[key] = nil }
        let restored = try JSONDecoder().decode(PluginRepositoryEntry.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(restored.id, initial.id)
        XCTAssertTrue(restored.enabled)
        XCTAssertEqual(restored.disabledScraperIDs, [])
        XCTAssertEqual(restored.toggleableIDs, ["film", "tv"])
        XCTAssertEqual(restored.scraperSettings?["film"]?["quality"], .text("1080p"))
    }

    func testReorderAndBulkPersistOnceAndDriveActualSourceOrdering() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("plugins.json")
        let a = try repo("A")
        var b = try repo("B")
        b.disabledScraperIDs = ["ios", "retained-unknown"]
        for entry in [a, b] {
            for id in ["film", "tv"] {
                let hash = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
                let script = "module.exports.getStreams = () => [{url:'https://media.invalid/\(entry.id)/\(id)'}]"
                try Data(script.utf8).write(to: dir.appendingPathComponent("plugin-\(entry.id)-\(hash).js"))
            }
        }
        try JSONEncoder().encode([a,b]).write(to: file)
        let profile = UUID(), scope = PluginStore.Scope(viewer: profile, owner: profile)
        let store = PluginStore(currentScope: { scope }, fileFor: { _ in file })
        store.move(b.id, by: -1, in: scope)
        store.reload()
        XCTAssertEqual(store.sources(type: "movie").map(\.repository.id), [b.id, a.id])
        var rows: [ScoredStream] = []
        let failures = await PluginStreamSources.load(
            item: MediaItem(id: "tmdb:603", type: .movie, name: "Fixture"), video: nil, store: store,
            onStreams: { rows.append(contentsOf: $0) })
        XCTAssertTrue(failures.isEmpty)
        let groups = StreamSelectionProjection.groups(rows.reversed(), selection: StreamSelectionSettings())
        XCTAssertEqual(groups.map(\.id), [b.id.uuidString, a.id.uuidString])
        store.setAllProviders(false, repositoryID: b.id, in: scope)
        XCTAssertEqual(store.sources(type: "series").map(\.repository.id), [a.id])
        store.reload()
        XCTAssertEqual(store.repositories[0].disabledScraperIDs, ["film", "tv", "ios", "retained-unknown"])
        store.setAllProviders(true, repositoryID: b.id, in: scope)
        XCTAssertEqual(store.sources(type: "series").map(\.repository.id), [b.id, a.id])
        XCTAssertEqual(store.repositories[0].disabledScraperIDs, ["ios", "retained-unknown"])
        store.setEnabled(false, repositoryID: b.id, in: scope)
        store.setAllProviders(false, repositoryID: b.id, in: scope)
        XCTAssertEqual(store.repositories[0].disabledScraperIDs, ["ios", "retained-unknown"])
    }

    func testStaleViewerCannotMutateEvenWhenBothProfilesBorrowSameOwner() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("plugins.json")
        let entries = [try repo("A"), try repo("B")]
        try JSONEncoder().encode(entries).write(to: file)
        let primary = UUID()
        let original = PluginStore.Scope(viewer: primary, owner: primary)
        var live = original
        let store = PluginStore(currentScope: { live }, fileFor: { _ in file })
        live = PluginStore.Scope(viewer: UUID(), owner: primary)
        store.move(entries[1].id, by: -1, in: original)
        store.setAllProviders(false, repositoryID: entries[0].id, in: original)
        store.reload()
        XCTAssertTrue(store.usesPrimary)
        XCTAssertEqual(store.repositories.map(\.id), entries.map(\.id))
        XCTAssertTrue(store.repositories[0].disabledScraperIDs.isEmpty)
        store.setAllProviders(false, repositoryID: entries[0].id, in: live)
        XCTAssertEqual(PluginStore.loadRepositories(from: file)[0].disabledScraperIDs, ["film", "tv"])
    }

    func testIndependentProfileKeepsItsOwnOrderAndEnabledProviders() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let primary = UUID(), secondary = UUID()
        let file: (UUID?) -> URL = { directory.appendingPathComponent(($0?.uuidString ?? "guest") + ".json") }
        let entries = [try repo("A"), try repo("B")]
        for id in [primary, secondary] {
            try JSONEncoder().encode(entries).write(to: file(id))
        }
        var live = PluginStore.Scope(viewer: primary, owner: primary)
        let store = PluginStore(currentScope: { live }, fileFor: file)
        store.move(entries[1].id, by: -1, in: live)
        store.setAllProviders(false, repositoryID: entries[1].id, in: live)
        live = .init(viewer: secondary, owner: secondary)
        store.reload()
        XCTAssertEqual(store.repositories.map(\.id), entries.map(\.id))
        XCTAssertTrue(store.repositories[1].disabledScraperIDs.isEmpty)
        live = .init(viewer: primary, owner: primary)
        store.reload()
        XCTAssertEqual(store.repositories.first?.id, entries[1].id)
        XCTAssertEqual(store.repositories[0].disabledScraperIDs, ["film", "tv"])
    }

    func testFailedWriteLeavesVisibleAndDurableOrderUntouched() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let good = dir.appendingPathComponent("plugins.json")
        let entries = [try repo("A"), try repo("B")]
        try JSONEncoder().encode(entries).write(to: good)
        let profile = UUID(), scope = PluginStore.Scope(viewer: profile, owner: profile)
        var destination = good
        let store = PluginStore(currentScope: { scope }, fileFor: { _ in destination })
        destination = good.appendingPathComponent("impossible-child.json")
        store.move(entries[1].id, by: -1, in: scope)
        XCTAssertNotNil(store.error)
        XCTAssertEqual(store.repositories.map(\.id), entries.map(\.id))
        XCTAssertEqual(PluginStore.loadRepositories(from: good).map(\.id), entries.map(\.id))
    }
}
