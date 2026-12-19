import XCTest
@testable import Fastio

private actor EpisodeAutomationFacts {
    private var entries: [String: CachedEntry] = [:]
    private(set) var reads = 0
    private var nextRead: (@Sendable () async -> Void)?
    func beforeNextRead(_ action: @escaping @Sendable () async -> Void) { nextRead = action }
    func write(_ value: CachedEntry?, for hash: String) { entries[hash] = value }
    func read(_ hash: String) async -> CachedEntry? {
        reads += 1
        let action = nextRead
        nextRead = nil
        await action?()
        return entries[hash]
    }
}

final class EpisodeAutomationStoreTests: XCTestCase {
    private typealias F = EpisodeAutomationFixture
    private var directory: URL!
    private var facts: EpisodeAutomationFacts!
    private var store: EpisodeAutomationStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("fastio-episodes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let evidence = EpisodeAutomationFacts()
        facts = evidence
        store = EpisodeAutomationStore(directory: directory, lookup: { await evidence.read($0) })
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func enable() async throws {
        var prefs = EpisodeAutomationPreferences()
        prefs.betterCopies = true
        try await store.save(prefs, replacing: .init(), profile: F.profile)
        await facts.write(F.evidence(), for: F.candidateHash)
    }

    @discardableResult
    private func receive(_ rows: [ScoredStream] = [F.row()], verified: [String: Bool] = [F.candidateHash: true],
                         scope: EpisodeAutomationScope = F.scope()) async -> Bool {
        await store.observe(key: F.key, rows: rows, verified: verified, scope: scope, now: F.now)
    }

    private func copies(scope: EpisodeAutomationScope = F.scope(),
                        downloads: [DownloadItem] = [F.download()]) async -> [EpisodeAutomationCopy] {
        await store.copies(scope: scope, downloads: downloads, now: F.now)
    }

    func testNewProfileDoesNoLookupsAndCreatesNoFile() async throws {
        let changed = await receive()
        let reads = await facts.reads
        let values = await copies()
        XCTAssertFalse(changed)
        XCTAssertEqual(reads, 0)
        XCTAssertTrue(values.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testRulesSurviveRelaunchOnlyForTheirProfileWithoutSourceOrTitleData() async throws {
        var expected = EpisodeAutomationPreferences()
        expected.betterCopies = true
        expected.follow(F.showID, season: 2)
        try await store.save(expected, replacing: .init(), profile: F.profile)
        await facts.write(F.evidence(), for: F.candidateHash)
        await receive()
        let other = UUID()
        let reloaded = EpisodeAutomationStore(directory: directory, lookup: { _ in nil })
        let same = try await reloaded.preferences(F.profile)
        let different = try await reloaded.preferences(other)
        let after = await reloaded.copies(scope: F.scope(), downloads: [F.download()], now: F.now)
        XCTAssertEqual(same, expected)
        XCTAssertEqual(different, EpisodeAutomationPreferences())
        XCTAssertTrue(after.isEmpty)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        let data = try Data(contentsOf: XCTUnwrap(files.first))
        let raw = String(decoding: data, as: UTF8.self)
        for privateValue in [F.showID, F.candidateHash, F.name, "Harbour", "synthetic", "https://"] {
            XCTAssertFalse(raw.contains(privateValue))
        }
    }

    func testCorruptRulesArePreservedAndDisableObservation() async throws {
        let file = directory.appendingPathComponent("episode-plans-\(F.profile.uuidString).json")
        let broken = Data("invalid-json".utf8)
        try broken.write(to: file)
        do {
            _ = try await store.preferences(F.profile)
            XCTFail("A broken profile must not silently reset.")
        } catch {}
        let changed = await receive()
        XCTAssertFalse(changed)
        XCTAssertEqual(try Data(contentsOf: file), broken)
    }

    func testStaleEditsAndLateWritesAfterProfileDeletionAreRejected() async throws {
        try await enable()
        await receive()
        let latest = try await store.preferences(F.profile)
        do {
            try await store.save(.init(), replacing: .init(), profile: F.profile)
            XCTFail("A stale observer must not replace newer preferences.")
        } catch { XCTAssertEqual(error as? EpisodeAutomationError, .stale) }
        await store.profileRemoved(F.profile)
        do {
            try await store.save(.init(), replacing: latest, profile: F.profile)
            XCTFail("A late write must not recreate a deleted profile.")
        } catch { XCTAssertEqual(error as? EpisodeAutomationError, .stale) }
        let result = await copies()
        XCTAssertTrue(result.isEmpty)
        let oldFile = directory.appendingPathComponent("episode-plans-\(F.profile.uuidString).json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path))
    }

    func testCurrentProviderProofAndFreshCacheAreBothRequired() async throws {
        try await enable()
        await receive(verified: [:])
        let unverified = await copies()
        XCTAssertTrue(unverified.isEmpty)
        await receive(verified: [F.candidateHash: false])
        let negative = await copies()
        XCTAssertTrue(negative.isEmpty)
        let reads = await facts.reads
        XCTAssertEqual(reads, 0)
        await receive()
        let valid = await copies()
        XCTAssertEqual(valid.count, 1)
        await facts.write(nil, for: F.candidateHash)
        let cleared = await copies()
        XCTAssertTrue(cleared.isEmpty)
        await facts.write(F.evidence("0"), for: F.candidateHash)
        let withdrawn = await copies()
        XCTAssertTrue(withdrawn.isEmpty)
    }

    func testConflictingEvidenceForOneHashWithdrawsIt() async throws {
        try await enable()
        await receive([F.row(), F.row(filename: "Harbour.S02E03.2160p.mkv")])
        let conflict = await copies()
        XCTAssertTrue(conflict.isEmpty)
        await receive([F.row(), F.row(bytes: 3000)])
        let sizes = await copies()
        XCTAssertTrue(sizes.isEmpty)
        await receive([F.row(), F.row()])
        let same = await copies()
        XCTAssertEqual(same.count, 1)
        await receive([])
        let absent = await copies()
        XCTAssertTrue(absent.isEmpty)
    }

    func testAccountProfileGenerationOrFilterChangeInvalidatesSuggestions() async throws {
        try await enable()
        await receive()
        var restricted = StreamSelectionSettings()
        restricted.excludedAddonIDs = [F.addon]
        for scope in [F.scope(profile: UUID()), F.scope(generation: 8), F.scope(account: "other"),
                      F.scope(account: nil), F.scope(selection: restricted)] {
            let result = await copies(scope: scope)
            XCTAssertTrue(result.isEmpty)
        }
        let current = await copies()
        XCTAssertEqual(current.count, 1)
    }

    func testOptingOutClearsPendingEvidenceEvenAfterReenabling() async throws {
        try await enable()
        await receive()
        let on = try await store.preferences(F.profile)
        try await store.save(.init(), replacing: on, profile: F.profile)
        let disabled = await copies()
        XCTAssertTrue(disabled.isEmpty)
        try await store.save(on, replacing: .init(), profile: F.profile)
        let reenabled = await copies()
        XCTAssertTrue(reenabled.isEmpty)
    }

    func testUserReviewRechecksTheOriginalProviderEvidenceAndPriority() async throws {
        try await enable()
        await receive()
        let saved = F.download()
        let proposed = await copies(downloads: [saved])
        let copy = try XCTUnwrap(proposed.first)
        let board = F.board([F.cloud()])
        let ready = await store.review(copy, scope: F.scope(), board: board, downloads: [saved],
                                       activeID: nil, playing: false, now: F.now)
        let file = try XCTUnwrap(EpisodeAutomationQueue.ownedFile(copy, board: board, now: F.now))
        XCTAssertEqual(ready, .ready(file))
        let occupied = await store.review(copy, scope: F.scope(), board: board, downloads: [saved],
                                          activeID: UUID(), playing: false, now: F.now)
        XCTAssertEqual(occupied, .held(.local))
        let absent = await store.review(copy, scope: F.scope(), board: F.board(), downloads: [saved],
                                        activeID: nil, playing: false, now: F.now)
        XCTAssertEqual(absent, .held(.absent))
        let replaced = await store.review(copy, scope: F.scope(), board: board, downloads: [F.download()],
                                          activeID: nil, playing: false, now: F.now)
        XCTAssertEqual(replaced, .stale)
        await facts.write(nil, for: F.candidateHash)
        let stale = await store.review(copy, scope: F.scope(), board: board, downloads: [saved],
                                       activeID: nil, playing: false, now: F.now)
        XCTAssertEqual(stale, .stale)
    }

    func testOlderCacheLookupCannotOverwriteNewerSettledDiscovery() async throws {
        try await enable()
        let memory = try XCTUnwrap(store)
        await facts.beforeNextRead {
            _ = await memory.observe(key: F.key, rows: [], verified: [:], scope: F.scope(), now: F.now)
        }
        let published = await receive()
        let result = await copies()
        XCTAssertFalse(published)
        XCTAssertTrue(result.isEmpty)
    }

    func testOptOutDuringFinalEvidenceReadInvalidatesApproval() async throws {
        try await enable()
        await receive()
        let saved = F.download()
        let pending = await copies(downloads: [saved])
        let choice = try XCTUnwrap(pending.first)
        let memory = try XCTUnwrap(store)
        let on = try await memory.preferences(F.profile)
        await facts.beforeNextRead {
            try? await memory.save(.init(), replacing: on, profile: F.profile)
        }
        let review = await memory.review(choice, scope: F.scope(), board: F.board([F.cloud()]),
                                         downloads: [saved], activeID: nil, playing: false, now: F.now)
        XCTAssertEqual(review, .stale)
        let after = try await memory.preferences(F.profile)
        XCTAssertFalse(after.betterCopies)
    }
}
