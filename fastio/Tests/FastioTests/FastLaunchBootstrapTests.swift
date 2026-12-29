import Dispatch
import Foundation
import XCTest
import os
@testable import Fastio

/// No singleton redirects, live accounts, network transports, or system index.
@MainActor
final class FastLaunchBootstrapTests: XCTestCase {
    @MainActor private final class Stores {
        let library = LibraryStore()
        let collections = CollectionStore()
        let display = LibraryDisplaySettings()
        let watched = WatchedStore()

        func bind(_ batch: ProfileLibraryBootstrap?) {
            library.bind(batch)
            collections.bind(batch)
            display.bind(batch)
            watched.bind(batch)
        }

        func hydrate(_ batch: ProfileLibraryBootstrap) {
            library.hydrate(batch)
            collections.hydrate(batch)
            display.hydrate(batch)
            watched.hydrate(batch)
        }

        var ready: [Bool] {
            [library.isHydrated, collections.isHydrated, display.isHydrated, watched.isHydrated]
        }

        var files: [URL] {
            [library.currentFile, collections.currentFile, display.currentFile, watched.currentFile]
        }
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fastio-launch-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func write<T: Encodable>(_ value: T, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(value).write(to: file)
    }

    private func seed(_ root: URL, profile: UUID?, tag: String) throws {
        func file(_ name: String) -> URL { ProfileLibraryStorage.file(name, profileID: profile, in: root) }
        try write([LibraryItem(id: tag, type: "movie", name: tag)], to: file("library"))
        try write([UserCollection(id: tag, title: tag)], to: file("collections"))
        try write(LibraryDisplaySettings.Stored(layoutMode: "vertical", sortOption: "titleDesc"), to: file("library-display"))
        try write([WatchedItem(id: tag, itemID: tag, type: "movie", name: tag)], to: file("watched"))
    }

    func testOneOwnerDecisionAndFourOffMainReadsOnlyAtResolvedPaths() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = UUID()
        try seed(root, profile: profile, tag: "selected")
        let names = ["library", "collections", "library-display", "watched"]
        let invalid = Data("invalid legacy bytes".utf8)
        for name in names { try invalid.write(to: root.appendingPathComponent("\(name).json")) }
        let reads = OSAllocatedUnfairLock(initialState: [URL]())
        let touchedMain = OSAllocatedUnfairLock(initialState: false)
        let stores = Stores()
        XCTAssertEqual(stores.ready, [false, false, false, false])
        let batch = ProfileLibraryBootstrap(profileID: profile, directory: root, pending: stores.library.pending) { url in
            reads.withLock { $0.append(url) }
            if Thread.isMainThread { touchedMain.withLock { $0 = true } }
            return try Data(contentsOf: url)
        }
        stores.bind(batch)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            batch.whenReady { finished in
                MainActor.preconditionIsolated()
                stores.hydrate(finished)
                done.resume()
            }
            XCTAssertEqual(stores.ready, [false, false, false, false])
        }
        stores.hydrate(batch)
        let expected = names.map { ProfileLibraryStorage.file($0, profileID: profile, in: root) }
        XCTAssertEqual(stores.files, expected)
        XCTAssertEqual(reads.withLock { $0 }, [root.appendingPathComponent("legacy-library-owner.json")] + expected)
        XCTAssertFalse(touchedMain.withLock { $0 })
        XCTAssertEqual(stores.ready, [true, true, true, true])
        XCTAssertEqual(stores.library.items.map(\.id), ["selected"])
        XCTAssertEqual(stores.collections.collections.map(\.id), ["selected"])
        XCTAssertEqual(stores.display.layoutMode, .vertical)
        XCTAssertEqual(stores.display.sortOption, .titleDesc)
        XCTAssertEqual(stores.watched.items.map(\.itemID), ["selected"])
        for name in names {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("\(name).json")), invalid)
        }
    }

    func testOnlyFirstProfileCanInheritLegacyAndExistingDestinationAlwaysWins() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = UUID(), second = UUID()
        let stores = Stores()
        try seed(root, profile: nil, tag: "legacy")
        try write([LibraryItem(id: "local", type: "movie", name: "Local")],
                  to: ProfileLibraryStorage.file("library", profileID: first, in: root))
        // Submit both before waiting. The storage queue must decide ownership in order.
        let a = ProfileLibraryBootstrap(profileID: first, directory: root, pending: stores.library.pending)
        let b = ProfileLibraryBootstrap(profileID: second, directory: root, pending: stores.library.pending)
        stores.bind(a)
        stores.hydrate(a)
        XCTAssertEqual(stores.library.items.map(\.id), ["local"])
        XCTAssertEqual(stores.collections.collections.map(\.id), ["legacy"])
        XCTAssertEqual(stores.display.sortOption, .titleDesc)
        XCTAssertEqual(stores.watched.items.map(\.id), ["legacy"])
        stores.bind(b)
        stores.hydrate(b)
        XCTAssertEqual(stores.ready, [true, true, true, true])
        XCTAssertTrue(stores.library.items.isEmpty && stores.collections.collections.isEmpty && stores.watched.items.isEmpty)
        XCTAssertEqual(stores.display.sortOption, .default)
        XCTAssertTrue(stores.files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        let owner = root.appendingPathComponent("legacy-library-owner.json")
        XCTAssertEqual(try JSONDecoder().decode(UUID.self, from: Data(contentsOf: owner)), first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("collections.json").path))
    }

    func testUnreadableOwnershipMarkerNeverClaimsAnotherProfilesLegacyFiles() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try seed(root, profile: nil, tag: "private")
        let marker = root.appendingPathComponent("legacy-library-owner.json")
        let bytes = Data("truncated".utf8)
        try bytes.write(to: marker)
        let stores = Stores()
        let load = ProfileLibraryBootstrap(profileID: UUID(), directory: root, pending: stores.library.pending)
        stores.bind(load)
        stores.hydrate(load)
        XCTAssertTrue(stores.library.items.isEmpty && stores.collections.collections.isEmpty && stores.watched.items.isEmpty)
        XCTAssertEqual(stores.display.layoutMode, .horizontal)
        XCTAssertEqual(try Data(contentsOf: marker), bytes)
    }

    func testLaunchPlaceholdersAndFailedReadsCannotReplaceValidFilesEvenOnFlush() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = UUID()
        try seed(root, profile: profile, tag: "precious")
        let stores = Stores()
        let load = ProfileLibraryBootstrap(profileID: profile, directory: root, pending: stores.library.pending) { url in
            if url.lastPathComponent == "legacy-library-owner.json" { return try Data(contentsOf: url) }
            throw CocoaError(.fileReadNoPermission)
        }
        stores.bind(load)
        let original = try stores.files.map { try Data(contentsOf: $0) }
        stores.library.flushSaves()
        XCTAssertEqual(try stores.files.map { try Data(contentsOf: $0) }, original)
        stores.hydrate(load)
        XCTAssertEqual(stores.ready, [false, false, false, false])
        stores.library.save(MediaItem(id: "extra", type: .movie, name: "Extra"), notifyAddons: false)
        stores.library.remove(id: "precious", notifyAddons: false)
        XCTAssertEqual(stores.library.importMissing([LibraryItem(id: "x", type: "movie", name: "X")]), 0)
        stores.collections.create(title: "Do not replace")
        XCTAssertThrowsError(try stores.collections.importDefinitions(Data("[]".utf8), expectedFile: stores.collections.currentFile))
        stores.display.setSortOption(.addedAsc)
        stores.watched.clear()
        stores.library.flushSaves()
        XCTAssertTrue(stores.library.items.isEmpty)
        XCTAssertNotNil(stores.collections.persistenceError)
        XCTAssertEqual(try stores.files.map { try Data(contentsOf: $0) }, original)
    }

    func testEarlyEditJoinsOneReadAndLateCompletionDoesNotRevertIt() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        try seed(root, profile: id, tag: "old")
        let stores = Stores()
        let count = OSAllocatedUnfairLock(initialState: 0)
        let batch = ProfileLibraryBootstrap(profileID: id, directory: root, pending: stores.library.pending) { file in
            if file.lastPathComponent == "library.json" { count.withLock { $0 += 1 } }
            return try Data(contentsOf: file)
        }
        stores.bind(batch)
        stores.library.save(MediaItem(id: "new", type: .movie, name: "New"), notifyAddons: false)
        stores.collections.create(title: "New collection")
        stores.display.toggleLayoutMode()
        stores.watched.clear()
        stores.hydrate(batch)
        stores.library.flushSaves()
        XCTAssertEqual(count.withLock { $0 }, 1)
        XCTAssertEqual(stores.library.items.map(\.id), ["old", "new"])
        XCTAssertEqual(stores.collections.collections.map(\.title), ["old", "New collection"])
        XCTAssertEqual(stores.display.layoutMode, .horizontal)
        XCTAssertEqual(stores.display.sortOption, .titleDesc)
        XCTAssertTrue(stores.watched.items.isEmpty)
        let reopened = Stores()
        let next = ProfileLibraryBootstrap(profileID: id, directory: root, pending: reopened.library.pending)
        reopened.bind(next)
        reopened.hydrate(next)
        XCTAssertEqual(Set(reopened.library.items.map(\.id)), ["old", "new"])
        XCTAssertEqual(reopened.collections.collections.map(\.title), ["old", "New collection"])
        XCTAssertEqual(reopened.display.layoutMode, .horizontal)
        XCTAssertEqual(reopened.display.sortOption, .titleDesc)
        XCTAssertTrue(reopened.watched.items.isEmpty)
    }

    func testSwitchAwayAndBackRejectsStaleBatchAndUsesQueuedEmptySave() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = UUID(), second = UUID()
        try seed(root, profile: first, tag: "on-disk")
        try seed(root, profile: second, tag: "second")
        let stores = Stores()
        let a = ProfileLibraryBootstrap(profileID: first, directory: root, pending: stores.library.pending)
        stores.bind(a)
        let b = ProfileLibraryBootstrap(profileID: second, directory: root, pending: stores.library.pending)
        stores.bind(b)
        stores.hydrate(a)
        XCTAssertEqual(stores.ready, [false, false, false, false])
        let file = a.file("library")
        let queued = stores.library.pending.enqueue([], at: file)
        let latest = ProfileLibraryBootstrap(profileID: first, directory: root, pending: stores.library.pending)
        stores.library.pending.finish(queued, at: file)
        stores.bind(latest)
        stores.hydrate(b)
        stores.hydrate(a)
        XCTAssertEqual(stores.ready, [false, false, false, false])
        stores.hydrate(latest)
        XCTAssertEqual(stores.ready, [true, true, true, true])
        XCTAssertTrue(stores.library.items.isEmpty, "A pending [] is an edit, distinct from an unhydrated placeholder")
        XCTAssertEqual(stores.collections.collections.map(\.id), ["on-disk"])
        XCTAssertEqual(stores.watched.items.map(\.id), ["on-disk"])
        stores.bind(nil)
        stores.hydrate(latest)
        XCTAssertEqual(stores.ready, [false, false, false, false])
        XCTAssertTrue(stores.collections.collections.isEmpty && stores.watched.items.isEmpty)
    }

    func testMalformedDocumentsRescuedByteForByteBeforeNewEdits() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = UUID()
        let payload = Data(#"[{"truncated":"#.utf8)
        try seed(root, profile: profile, tag: "old")
        for name in ["library", "collections", "library-display", "watched"] {
            try payload.write(to: ProfileLibraryStorage.file(name, profileID: profile, in: root))
        }
        let stores = Stores()
        let batch = ProfileLibraryBootstrap(profileID: profile, directory: root, pending: stores.library.pending)
        stores.bind(batch)
        stores.hydrate(batch)
        XCTAssertEqual(stores.ready, [true, true, true, true])
        for file in stores.files {
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            let backups = UnreadableFile.backups(for: file)
            XCTAssertEqual(backups.count, 1)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(backups.first)), payload)
        }
        stores.library.save(MediaItem(id: "after", type: .movie, name: "After"), notifyAddons: false)
        stores.library.flushSaves()
        XCTAssertTrue(FileManager.default.fileExists(atPath: stores.library.currentFile.path))
        let backup = try XCTUnwrap(UnreadableFile.backups(for: stores.library.currentFile).first)
        XCTAssertEqual(try Data(contentsOf: backup), payload)
    }

    func testRootAndHistoryDistinguishMissingFromReadFailure() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("settings.json")
        XCTAssertNotNil(Settings.readDocument(at: file))
        let profile = Profile(name: "Keep")
        try write(AppData(profiles: [profile], activeProfileID: profile.id), to: file)
        let bytes = try Data(contentsOf: file)
        XCTAssertNil(Settings.readDocument(at: file) { _ in throw CocoaError(.fileReadNoPermission) })
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(Settings.readDocument(at: file)?.profiles.map(\.id), [profile.id])
        let history = root.appendingPathComponent("history.json")
        XCTAssertEqual(Settings.readHistory(at: history), [])
        // A directory in place of a regular file must not enable an empty write.
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: false)
        XCTAssertNil(Settings.readHistory(at: history))
        XCTAssertTrue(FileManager.default.fileExists(atPath: history.path))
    }

    func testOptionalServicesStartOnceAfterAppearanceReturns() async {
        let starts = OSAllocatedUnfairLock(initialState: 0)
        let services = InteractiveLaunchServices { starts.withLock { $0 += 1 } }
        services.routeMounted()
        services.routeMounted()
        XCTAssertFalse(services.started)
        XCTAssertEqual(starts.withLock { $0 }, 0)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
        services.routeMounted()
        XCTAssertTrue(services.started)
        XCTAssertEqual(starts.withLock { $0 }, 1)
    }

    func testSpotlightReadsStateOnFirstOperationEvenWhenThatOperationIsClear() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("spotlight.json")
        let backend = LaunchIndexRecorder()
        let lazy = SpotlightIndexStore(backend: backend, stateURL: url)
        let lazyClear = SpotlightIndexStore(backend: backend, stateURL: url)
        let loaded = await lazy.hasLoadedState
        XCTAssertFalse(loaded)
        let record = SpotlightRecord(identifier: "id", title: "Title", detail: "Library", keywords: [])
        // State created after actor construction must still suppress the upsert.
        let writer = SpotlightIndexStore(backend: backend, stateURL: url)
        await writer.apply([record], domain: "p")
        let plan = await lazy.apply([record], domain: "p")
        XCTAssertTrue(plan.isEmpty)
        let calls = await lazy.callCount
        XCTAssertEqual(calls, 0)
        await lazyClear.clear()
        await lazyClear.clear()
        let events = await backend.events
        XCTAssertEqual(events, [.index(["Title"]), .wipe])
    }

    func testSpotlightCoalescesRevisionsBeforeTakingAnImmutableNextUpSnapshot() async {
        let backend = LaunchIndexRecorder()
        let store = SpotlightIndexStore(backend: backend, stateURL: nil)
        let indexer = SpotlightIndexer(store: store)
        let profile = UUID()
        var preferences = HomePreferences()
        preferences.seriesMetadata["tt1"] = MediaItem(id: "tt1", type: .series, name: "Next episode",
            videos: [Video(id: "tt1:1:1", season: 1, episode: 1), Video(id: "tt1:1:2", season: 1, episode: 2)])
        let completed = WatchHistoryEntry(id: "tt1:1:1", itemID: "tt1", mediaType: "series", title: "Old",
                                          season: 1, episode: 1, watched: true)
        var library = [LibraryItem(id: "tt2", type: "movie", name: "Snapshot")]
        var projections = 0
        let revisions = (0..<100).map { _ in indexer.invalidate() }
        let before = await store.hasLoadedState
        XCTAssertFalse(before)
        for revision in revisions + Array(revisions.suffix(1)) {
            indexer.submit(revision) {
                projections += 1
                return .index(SpotlightSnapshot(profile: profile, account: "account", history: [completed],
                                                preferences: preferences, library: library, libraryRevision: 1))
            }
        }
        library[0].name = "Edited later"
        await indexer.flush()
        XCTAssertEqual(projections, 1)
        let events = await backend.events
        let details = await backend.details
        XCTAssertEqual(events, [.index(["Next episode", "Snapshot"])])
        XCTAssertEqual(details.first, "Continue watching · Season 1, episode 2")
        let stale = indexer.invalidate()
        indexer.ownerChanged()
        indexer.submit(stale) {
            XCTFail("An obsolete revision must not capture the next owner's arrays")
            return .waiting
        }
        await indexer.flush()
        let after = await backend.events
        XCTAssertEqual(after, [.index(["Next episode", "Snapshot"]), .wipe])
    }

    func testSpotlightNeverDeletesOnPendingHydrationAndWipesWhenOnlyAccountChanges() async {
        let backend = LaunchIndexRecorder()
        let store = SpotlightIndexStore(backend: backend, stateURL: nil)
        let indexer = SpotlightIndexer(store: store)
        let record = SpotlightRecord(identifier: "same", title: "Movie", detail: "", keywords: [])
        await store.apply([record], domain: "profile", account: "first")
        indexer.submit(indexer.invalidate()) { .waiting }
        await indexer.flush()
        let before = await backend.events
        XCTAssertEqual(before, [.index(["Movie"])])
        await store.apply([record], domain: "profile", account: "second")
        let after = await backend.events
        XCTAssertEqual(after, [.index(["Movie"]), .wipe, .index(["Movie"])])
    }

    func testAccountWipeFollowsAnAlreadyInFlightSpotlightWrite() async {
        let backend = LaunchIndexRecorder()
        await backend.holdNextWrite()
        let indexer = SpotlightIndexer(store: SpotlightIndexStore(backend: backend, stateURL: nil))
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            await backend.releaseWrite()
        }
        defer { watchdog.cancel() }
        indexer.submit(indexer.invalidate()) {
            .index(SpotlightSnapshot(profile: UUID(), account: "old", history: [], preferences: HomePreferences(),
                                     library: [LibraryItem(id: "tt1", type: "movie", name: "Old")], libraryRevision: 1))
        }
        let writing = await backend.awaitWrite()
        XCTAssertTrue(writing)
        indexer.ownerChanged()
        await backend.releaseWrite()
        await indexer.flush()
        let events = await backend.events
        XCTAssertEqual(events, [.index(["Old"]), .wipe])
    }

    func testProgressOnlyRevisionReusesProjectionButALibraryEditOrCompletionDoesNot() async {
        let backend = LaunchIndexRecorder()
        let store = SpotlightIndexStore(backend: backend, stateURL: nil)
        let profile = UUID()
        var row = WatchHistoryEntry(id: "tt1", itemID: "tt1", mediaType: "movie", title: "Playing",
                                    positionSeconds: 10, durationSeconds: 300)
        var saved = LibraryItem(id: "tt2", type: "movie", name: "Saved")
        func snapshot(_ revision: UInt64) -> SpotlightSnapshot {
            SpotlightSnapshot(profile: profile, account: nil, history: [row], preferences: HomePreferences(),
                              library: [saved], libraryRevision: revision)
        }
        await store.index(snapshot(1))
        row.positionSeconds = 25
        row.updatedAt = row.updatedAt.addingTimeInterval(10)
        await store.index(snapshot(1))
        let first = await store.projectionCount
        XCTAssertEqual(first, 1)
        saved.name = "Renamed"
        await store.index(snapshot(2))
        row.watched = true
        await store.index(snapshot(2))
        let count = await store.projectionCount
        let events = await backend.events
        XCTAssertEqual(count, 3)
        XCTAssertEqual(events, [.index(["Playing", "Saved"]), .index(["Renamed"]), .delete(["fastio.title.movie/tt1"])])
    }

    func testRestoreRejectsForeignOwnersDuplicateOrInvalidIndicesBeforeFanOut() throws {
        for json in [
            #"[{"profile_index":1,"user_id":"not-me"}]"#,
            #"[{"profile_index":1},{"profile_index":1}]"#,
            #"[{"profile_index":0}]"#
        ] {
            let remotes = try JSONDecoder().decode([RemoteProfile].self, from: Data(json.utf8))
            XCTAssertThrowsError(try ProfileRestore.validatedProfiles(remotes, owner: "me"))
        }
        for json in [
            #"[{"profile_index":1}]"#,
            #"[{"pin_enabled":false}]"#,
            #"[{"profile_index":-1,"pin_enabled":false}]"#,
            #"[{"profile_index":2,"pin_enabled":true},{"profile_index":2,"pin_enabled":false}]"#
        ] {
            XCTAssertThrowsError(try ProfileRestore.validatedLocks(Data(json.utf8)))
        }
        XCTAssertTrue(try ProfileRestore.validatedLocks(Data("[]".utf8)).isEmpty)
    }

    func testConcurrentRestoreMergesByProfileIndexAndSharesPrimaryAddonReads() async throws {
        let profiles = try JSONDecoder().decode([RemoteProfile].self, from: Data(#"""
        [
          {"profile_index":3, "user_id":"me", "name":"Third", "uses_primary_addons":true},
          {"profile_index":2, "user_id":"me", "name":"Second", "pin_enabled":true},
          {"profile_index":1, "user_id":"me", "name":"First"}
        ]
        """#.utf8))
        let sorted = try ProfileRestore.validatedProfiles(profiles, owner: "me")
        let probe = RestoreReadProbe()
        // A broken serial implementation should fail this test, never hang CI.
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            await probe.releaseOnTimeout()
        }
        defer { watchdog.cancel() }
        let source = ProfileRestoreSource(read: { await probe.read($0) }, manifest: { await probe.manifest($0) })
        let rows = try await ProfileRestore.fetchResources(for: sorted, source: source)
        let report = await probe.report
        XCTAssertFalse(report.timedOut)
        XCTAssertEqual(report.peakReads, 6)
        XCTAssertEqual(report.peakManifests, ProfileRestore.manifestConcurrency)
        XCTAssertEqual(report.completed.last, .settings(1), "The first profile deliberately finishes last")
        XCTAssertEqual(report.completed.filter { $0 == .addons(1) }.count, 1)
        XCTAssertFalse(report.completed.contains(.addons(3)))
        XCTAssertEqual(report.manifestURLs.count, 7)
        XCTAssertEqual(Set(report.manifestURLs).count, 7)
        XCTAssertEqual(rows.map(\.remote.profileIndex), [1, 2, 3])
        XCTAssertEqual(rows[0].addons.map(\.manifestURL), rows[2].addons.map(\.manifestURL))
        XCTAssertNotEqual(rows[0].addons.first?.id, rows[2].addons.first?.id)
        for row in rows {
            XCTAssertEqual(row.addons.compactMap { $0.manifest?.id }, row.addons.map(\.manifestURL))
        }

        let lock = try JSONDecoder().decode(RemoteProfileLock.self,
            from: Data(#"{"profile_index":2,"pin_enabled":true,"pin_locked_until":1900000000}"#.utf8))
        let fresh = ProfileRestore.merge(rows, locks: [2: lock], owner: "me", backend: "fixture", into: AppData())
        XCTAssertEqual(fresh.document.profiles.map(\.name), ["First", "Second", "Third"])
        XCTAssertEqual(fresh.document.activeProfileID, fresh.document.profiles.first?.id)
        XCTAssertTrue(fresh.document.profiles[1].pinEnabled)
        XCTAssertEqual(fresh.document.profiles[1].pinLockedUntil, Date(timeIntervalSince1970: 1_900_000_000))
        XCTAssertEqual(fresh.summary.profileCount, 3)
        XCTAssertEqual(fresh.summary.addonCount, 12)
        XCTAssertEqual(fresh.summary.debridCount, 3)
        XCTAssertEqual(fresh.summary.playbackCount, 3)
        for profile in fresh.document.profiles {
            let index = try XCTUnwrap(profile.profileIndex)
            let data = try XCTUnwrap(fresh.document.perProfile[profile.id.uuidString])
            XCTAssertEqual(data.playback.preferredAudioLanguage, "audio-\(index)")
            XCTAssertEqual(data.debrid.torboxAPIKey, "fixture-\(index)")
            XCTAssertEqual(data.addons.map(\.order), [0, 1, 2, 3])
        }

        // Re-run the same merge against current local state. Profile order,
        // primary inheritance, local-only data and selected identity survive.
        var existing = fresh.document
        let local = Profile(name: "Local")
        existing.profiles.insert(local, at: 0)
        existing.perProfile[local.id.uuidString] = ProfileData()
        let selected = existing.profiles[2].id
        let key = selected.uuidString
        existing.activeProfileID = selected
        existing.profiles[2].pinHash = "locally-verified"
        existing.perProfile[key]?.playback.desktopOptions.streamDisplay.placement = .top
        existing.perProfile[key]?.watchHistory = [
            WatchHistoryEntry(id: "tt9", itemID: "tt9", mediaType: "movie", title: "Local")
        ]
        let localAddon = InstalledAddon(name: "Local addon", manifestURL: "https://local.invalid/manifest.json", order: 10)
        existing.perProfile[key]?.addons.append(localAddon)
        let updated = ProfileRestore.merge(rows, locks: [:], owner: "me", backend: "fixture", into: existing)
        XCTAssertEqual(updated.document.profiles.map(\.id), existing.profiles.map(\.id))
        XCTAssertEqual(updated.document.activeProfileID, selected)
        XCTAssertEqual(updated.document.profiles[2].pinHash, "locally-verified")
        XCTAssertEqual(updated.document.perProfile[key]?.watchHistory, existing.perProfile[key]?.watchHistory)
        XCTAssertEqual(updated.document.perProfile[key]?.addons.map(\.id), existing.perProfile[key]?.addons.map(\.id))
        XCTAssertEqual(updated.document.perProfile[key]?.playback.desktopOptions, existing.perProfile[key]?.playback.desktopOptions)
    }

    func testMissingOptionalResourcesPreserveCurrentLocalValuesAndManifest() async throws {
        let profile = try JSONDecoder().decode(RemoteProfile.self, from: Data(#"{"profile_index":1,"name":"Restored"}"#.utf8))
        let source = ProfileRestoreSource(read: { request in
            guard request == .addons(1) else { return nil }
            return Data(#"[{"url":"https://example.invalid","name":"Server"}]"#.utf8)
        }, manifest: { _ in nil })
        let rows = try await ProfileRestore.fetchResources(for: [profile], source: source)
        var local = Profile(name: "Local", profileIndex: 1)
        local.remoteOwnerID = "me"
        local.remoteOwnerBackend = "fixture"
        let addon = InstalledAddon(name: "Cached", manifestURL: "https://example.invalid/manifest.json",
                                   manifest: AddonManifest(id: "cached", name: "Cached"))
        var data = ProfileData(addons: [addon])
        data.playback.preferredAudioLanguage = "de"
        data.debrid.torboxAPIKey = "local-fixture"
        let original = AppData(profiles: [local], activeProfileID: local.id, perProfile: [local.id.uuidString: data])
        let updated = ProfileRestore.merge(rows, locks: [:], owner: "me", backend: "fixture", into: original)
        let restored = try XCTUnwrap(updated.document.perProfile[local.id.uuidString])
        XCTAssertEqual(restored.debrid, data.debrid)
        XCTAssertEqual(restored.playback, data.playback)
        XCTAssertEqual(restored.addons.first?.name, "Server")
        XCTAssertEqual(restored.addons.first?.manifest, addon.manifest)
        XCTAssertEqual(restored.addons.first?.id, addon.id)
    }
}

private actor LaunchIndexRecorder: SpotlightIndexing {
    enum Event: Sendable, Equatable { case index([String]), delete([String]), wipe }
    private(set) var events: [Event] = []
    private(set) var details: [String] = []
    private var hold = false
    private var writing: CheckedContinuation<Void, Never>?
    private var waiting: CheckedContinuation<Void, Never>?

    func holdNextWrite() { hold = true }
    func awaitWrite() async -> Bool {
        if hold && writing == nil { await withCheckedContinuation { waiting = $0 } }
        return writing != nil
    }
    func releaseWrite() {
        hold = false
        waiting?.resume()
        waiting = nil
        writing?.resume()
        writing = nil
    }

    func index(_ records: [SpotlightRecord], domain: String) async throws {
        if hold {
            await withCheckedContinuation { continuation in
                writing = continuation
                waiting?.resume()
                waiting = nil
            }
        }
        events.append(.index(records.map(\.title)))
        details.append(contentsOf: records.map(\.detail))
    }
    func delete(_ identifiers: [String]) async throws { events.append(.delete(identifiers)) }
    func deleteAll() async throws { events.append(.wipe) }
}

/// Hold the first window open until the independent requests have actually
/// overlapped. Then finish profile 1 after the other responses and a manifest.
private actor RestoreReadProbe {
    typealias Request = ProfileRestoreSource.Resource

    struct Report: Sendable {
        var peakReads = 0
        var peakManifests = 0
        var completed: [Request] = []
        var manifestURLs: [String] = []
        var timedOut = false
    }

    private(set) var report = Report()
    private var reading = 0
    private var resolving = 0
    private var readWaiters: [CheckedContinuation<Void, Never>] = []
    private var manifestWaiters: [CheckedContinuation<Void, Never>] = []
    private var last: CheckedContinuation<Void, Never>?
    private var manifestFinished = false

    func read(_ request: Request) async -> Data? {
        reading += 1
        report.peakReads = max(reading, report.peakReads)
        if report.peakReads < 6 && !report.timedOut {
            await withCheckedContinuation { readWaiters.append($0) }
        } else {
            for waiter in readWaiters { waiter.resume() }
            readWaiters.removeAll()
        }
        if request == .settings(1), !report.timedOut, report.completed.count < 7 || !manifestFinished {
            await withCheckedContinuation { last = $0 }
        }
        report.completed.append(request)
        reading -= 1
        releaseLastIfReady()
        switch request {
        case .settings(let index):
            return Data(#"[{"settings_json":{"features":{"player_settings":{"preferred_audio_language":{"type":"string","value":"audio-\#(index)"}}}}}]"#.utf8)
        case .credentials(let index):
            return Data(#"[{"provider":"debrid:torbox","credential_json":{"api_key":"fixture-\#(index)"}}]"#.utf8)
        case .addons(let index):
            let rows = (0..<4).reversed().map { order in
                let key = order == 0 ? "shared" : "profile-\(index)-\(order)"
                return #"{"url":"https://\#(key).invalid","sort_order":\#(order)}"#
            }
            return Data(("[" + rows.joined(separator: ",") + "]").utf8)
        }
    }

    func manifest(_ addon: InstalledAddon) async -> AddonManifest? {
        resolving += 1
        report.peakManifests = max(resolving, report.peakManifests)
        report.manifestURLs.append(addon.manifestURL)
        if report.peakManifests < ProfileRestore.manifestConcurrency && !report.timedOut {
            await withCheckedContinuation { manifestWaiters.append($0) }
        } else {
            for waiter in manifestWaiters { waiter.resume() }
            manifestWaiters.removeAll()
        }
        resolving -= 1
        manifestFinished = true
        releaseLastIfReady()
        return AddonManifest(id: addon.manifestURL, name: addon.name)
    }

    private func releaseLastIfReady() {
        guard report.timedOut || (report.completed.count == 7 && manifestFinished) else { return }
        last?.resume()
        last = nil
    }

    func releaseOnTimeout() {
        report.timedOut = true
        for waiter in readWaiters + manifestWaiters { waiter.resume() }
        readWaiters.removeAll()
        manifestWaiters.removeAll()
        releaseLastIfReady()
    }
}
