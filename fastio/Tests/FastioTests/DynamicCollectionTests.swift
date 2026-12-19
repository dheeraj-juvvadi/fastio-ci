import XCTest
@testable import Fastio

final class DynamicCollectionTests: XCTestCase {
    func testFolderFocusArtworkRoundTripsAndRespectsMotionPolicy() throws {
        var folder = CollectionFolderDefinition(title: "Classics")
        folder.focusGIFURL = "https://example.com/art.gif"
        let copy = try JSONDecoder().decode(CollectionFolderDefinition.self, from: JSONEncoder().encode(folder))
        XCTAssertEqual(copy.focusedArtworkURL(active: true, reduceMotion: false)?.absoluteString, folder.focusGIFURL)
        XCTAssertNil(copy.focusedArtworkURL(active: false, reduceMotion: false))
        XCTAssertNil(copy.focusedArtworkURL(active: true, reduceMotion: true))
        folder.focusGIFEnabled = false
        XCTAssertNil(folder.focusedArtworkURL(active: true, reduceMotion: false))
        folder.focusGIFEnabled = true
        folder.focusGIFURL = "file:///private/example.gif"
        XCTAssertNil(folder.focusedArtworkURL(active: true, reduceMotion: false))
    }

    func testUpstreamRoundTripPreservesSourcesLegacyFoldersAndUnknownFields() throws {
        let data = Data(#"[{"id":"c","title":"Cinema","viewMode":"ROWS","showAllTab":false,"future":{"keep":true},"folders":[{"id":"f","title":"Classics","focusGifEnabled":false,"heroVideoUrl":"https://example.invalid/video","catalogSources":[{"addonId":"a","type":"movie","catalogId":"classic","genre":"Drama"}]}]}]"#.utf8)
        let value = try JSONDecoder().decode([UserCollection].self, from: data)
        XCTAssertEqual(value[0].folders[0].sources[0].provider, "addon")
        XCTAssertEqual(value[0].folders[0].sources[0]["genre"], "Drama")
        let encoded = try JSONEncoder().encode(value)
        let result = try JSONSerialization.jsonObject(with: encoded) as! [[String: Any]]
        XCTAssertNotNil(result[0]["future"])
        XCTAssertEqual(value[0].viewMode, "ROWS")
        XCTAssertFalse(value[0].showAllTab)
        XCTAssertEqual(try JSONDecoder().decode([UserCollection].self, from: encoded)[0].folders, value[0].folders)
    }
    func testLegacySavedTitlesDefaultToNoFolders() throws {
        let value = try JSONDecoder().decode(UserCollection.self, from: Data(#"{"id":"local","title":"Saved","items":[{"id":"tt1","type":"movie","name":"One"}]}"#.utf8))
        XCTAssertEqual(value.items.count, 1); XCTAssertTrue(value.folders.isEmpty)
    }
    func testDuplicateFolderIDsRejected() throws {
        var value = UserCollection(title: "Test")
        let folder = CollectionFolderDefinition()
        value.folders = [folder, folder]
        XCTAssertThrowsError(try CollectionStore.validate([value]))
    }
    @MainActor func testProfileScopedImportAndPersistence() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CollectionStore(storageDirectory: directory)
        let first = UUID(); let second = UUID()
        store.syncProfile(first, migrateLegacy: false)
        let file = store.currentFile
        let collection = store.create(title: "First")
        store.syncProfile(second, migrateLegacy: false)
        XCTAssertTrue(store.collections.isEmpty)
        XCTAssertThrowsError(try store.updateDefinition(collection, expectedFile: file))
        XCTAssertThrowsError(try store.importDefinitions(Data("[]".utf8), expectedFile: file))
        store.syncProfile(first, migrateLegacy: false)
        XCTAssertEqual(store.collections.first?.title, "First")
        let data = try store.exportDefinitions()
        try store.importDefinitions(data, expectedFile: file)
        XCTAssertEqual(store.collections.count, 2)
        XCTAssertNotEqual(store.collections[0].id, store.collections[1].id)
    }
    @MainActor func testTMDBFiltersAndNetworkForceTV() throws {
        var source = CollectionSourceDefinition(provider: "tmdb")
        source["tmdbSourceType"] = "NETWORK"; source.setNumber("tmdbId", "213"); source["mediaType"] = "movie"
        source["sortBy"] = "primary_release_date.desc"
        source.filters = ["year": .number(2026), "voteCountGte": .number(50), "withWatchProviders": .string("8"), "releaseDateGte": .string("2026-01-01")]
        let plan = try CollectionSourceResolver.tmdbPlan(source, page: 2)
        XCTAssertEqual(plan.path, "discover/tv"); XCTAssertEqual(plan.query["with_networks"], "213")
        XCTAssertEqual(plan.query["sort_by"], "first_air_date.desc")
        XCTAssertEqual(plan.query["first_air_date_year"], "2026"); XCTAssertEqual(plan.query["watch_region"], "US")
        XCTAssertEqual(plan.query["vote_count.gte"], "50"); XCTAssertEqual(plan.query["page"], "2")
    }
    @MainActor func testPagingDeduplicatesByTypeAndRetriesSameOffset() async {
        var calls: [Int] = []; var fail = true
        let loader = CollectionSourceLoader { _, offset in
            calls.append(offset)
            if offset == 2 && fail { fail = false; throw URLError(.timedOut) }
            return CollectionSourcePage(items: offset == 0 ? [MediaItem(id: "1", type: .movie, name: "M"), MediaItem(id: "1", type: .series, name: "S")] : [MediaItem(id: "2", type: .movie, name: "Next")], next: offset == 0 ? 2 : nil)
        }
        let source = CollectionSourceDefinition()
        await loader.load(source); await loader.load(source)
        XCTAssertEqual(loader.items.count, 2); XCTAssertNotNil(loader.error)
        await loader.load(source)
        XCTAssertEqual(calls, [0, 2, 2]); XCTAssertEqual(loader.items.count, 3); XCTAssertFalse(loader.hasMore)
    }
    @MainActor func testLateResponseCannotRepopulateResetLoader() async {
        var continuation: CheckedContinuation<CollectionSourcePage, Never>?
        let loader = CollectionSourceLoader { _, _ in await withCheckedContinuation { continuation = $0 } }
        let task = Task { await loader.load(CollectionSourceDefinition()) }
        while continuation == nil { await Task.yield() }
        loader.reset()
        continuation?.resume(returning: CollectionSourcePage(items: [MediaItem(id: "old", type: .movie, name: "Old")], next: nil))
        await task.value
        XCTAssertTrue(loader.items.isEmpty); XCTAssertFalse(loader.loading)
    }
    func testMDBListPermissionsAndMetadataContract() throws {
        let owned: [String: Any] = ["id": 42, "type": "static", "private": true, "user_id": 7]
        XCTAssertTrue(ProviderListPolicy.editable(owned, accountID: 7))
        XCTAssertFalse(ProviderListPolicy.editable(owned, accountID: 8))
        var dynamic = owned; dynamic["dynamic"] = true
        XCTAssertFalse(ProviderListPolicy.editable(dynamic, accountID: 7))
        XCTAssertFalse(ProviderListPolicy.editable(["id": 42], accountID: 7))
        let create = try ProviderListPolicy.request(id: nil, name: " Name ", privacy: "private")
        XCTAssertEqual(create.path, "/lists/user/add"); XCTAssertEqual(create.method, "POST")
        XCTAssertEqual(create.body?["name"], .string("Name")); XCTAssertNil(create.body?["description"])
        XCTAssertThrowsError(try ProviderListPolicy.request(id: 42, name: "Name", privacy: "friends"))
        XCTAssertThrowsError(try ProviderListPolicy.request(id: nil, name: "", privacy: "private"))
    }
    @MainActor func testChangedProfilePreventsWriteAfterOwnershipFetch() async {
        var current = true; var methods: [String] = []
        let manager = ProviderListManager(isCurrent: { current }, send: { request in
            methods.append(request.method)
            let body = request.path == "/user" ? #"{"id":7}"# : #"[{"id":42,"name":"Owned","type":"static","private":true,"user_id":7}]"#
            return Self.response(body)
        })
        await manager.refresh(); XCTAssertTrue(manager.loaded)
        current = false
        let result = await manager.submit(id: "mdblist:42", name: "New", privacy: "public")
        XCTAssertFalse(result); XCTAssertEqual(methods, ["GET", "GET"])
    }
    func testMembershipPayloadAndResponseValidation() throws {
        let movie = LibraryItem(id: "tt123", type: "movie", name: "Movie")
        let request = try ProviderListPolicy.membership(id: 42, item: movie, adding: true)
        XCTAssertEqual(request.path, "/lists/42/items/add")
        XCTAssertEqual(request.body?["movies"], .array([.object(["imdb": .string("tt123")])]))
        try ProviderListPolicy.verifyMembership(Self.response(#"{"added":{"movies":1},"existing":{"movies":0}}"#), item: movie, adding: true)
        XCTAssertThrowsError(try ProviderListPolicy.verifyMembership(Self.response(#"{"added":{"movies":0},"not_found":{"movies":1}}"#), item: movie, adding: true))
        XCTAssertThrowsError(try ProviderListPolicy.membership(id: 42, item: LibraryItem(id: "plex:1", type: "movie", name: "Server"), adding: true))
        let show = try ProviderListPolicy.membership(id: 42, item: LibraryItem(id: "tmdb:123", type: "series", name: "Show"), adding: false)
        XCTAssertEqual(show.body?["shows"], .array([.object(["tmdb": .number(123)])]))
    }
    func testMetadataResponseMustConfirmExactID() throws {
        let update = try ProviderListPolicy.request(id: 42, name: "Name", privacy: "public")
        XCTAssertEqual(update.method, "PUT")
        try ProviderListPolicy.verify(Self.response(#"{"success":true,"id":42}"#), request: update, id: 42)
        XCTAssertThrowsError(try ProviderListPolicy.verify(Self.response(#"{"success":true,"id":43}"#), request: update, id: 42))
        XCTAssertThrowsError(try ProviderListPolicy.verify(Self.response(#"{"success":false,"id":42}"#), request: update, id: 42))
        let delete = try ProviderListPolicy.request(id: 42, name: "", privacy: "private", deleting: true)
        try ProviderListPolicy.verify(Self.response("", status: 204), request: delete, id: 42)
        XCTAssertThrowsError(try ProviderListPolicy.verify(Self.response("", status: 403), request: delete, id: 42))
    }
    @MainActor func testAllTabRoundRobinAndDuplicateBound() async {
        let a = MediaItem(id: "a", type: .movie, name: "A")
        let b = MediaItem(id: "b", type: .movie, name: "B")
        let c = MediaItem(id: "c", type: .movie, name: "C")
        XCTAssertEqual(CollectionFolderLoader.merge([[a, c], [b, a]]).map(\.id), ["a", "b", "c"])
        var count = 0
        let loader = CollectionSourceLoader { _, offset in count += 1; return CollectionSourcePage(items: [a], next: offset + 1) }
        for _ in 0..<6 { await loader.load(CollectionSourceDefinition()) }
        XCTAssertEqual(count, 4); XCTAssertEqual(loader.items.count, 1); XCTAssertFalse(loader.hasMore)
    }
    @MainActor func testManagementCRUDUsesFixturesAndRefreshes() async {
        var requests: [ProviderListRequest] = []
        let manager = ProviderListManager(isCurrent: { true }, send: { request in
            requests.append(request)
            if request.path == "/user" { return Self.response(#"{"id":7}"#) }
            if request.method == "GET" { return Self.response(#"[{"id":42,"name":"Owned","type":"static","private":true,"user_id":7}]"#) }
            if request.method == "DELETE" { return Self.response("", status: 204) }
            return Self.response(#"{"id":42,"success":true}"#)
        })
        await manager.refresh()
        let created = await manager.submit(id: nil, name: "New", privacy: "private")
        let edited = await manager.submit(id: "mdblist:42", name: "Edited", privacy: "public")
        let deleted = await manager.submit(id: "mdblist:42", name: "", privacy: "private", deleting: true)
        XCTAssertTrue(created); XCTAssertTrue(edited); XCTAssertTrue(deleted)
        XCTAssertEqual(requests.filter { $0.method != "GET" }.map(\.method), ["POST", "PUT", "DELETE"])
    }
    @MainActor func testPermissionChangeAndNetworkFailureNeverWrite() async {
        var dynamic = false; var writes = 0
        let manager = ProviderListManager(isCurrent: { true }, send: { request in
            if request.method != "GET" { writes += 1 }
            if request.path == "/user" { return Self.response(#"{"id":7}"#) }
            return Self.response(dynamic ? #"[{"id":42,"type":"dynamic","private":true}]"# : #"[{"id":42,"type":"static","private":true}]"#)
        })
        await manager.refresh(); dynamic = true
        let result = await manager.submit(id: "mdblist:42", name: "Edited", privacy: "public")
        XCTAssertFalse(result); XCTAssertEqual(writes, 0); XCTAssertNotNil(manager.error)
        let failed = ProviderListManager(isCurrent: { true }, send: { _ in throw URLError(.notConnectedToInternet) })
        await failed.refresh(); XCTAssertFalse(failed.loaded); XCTAssertNotNil(failed.error)
    }
    @MainActor func testProfileChangesDuringPermissionFetchSuppressMutation() async {
        var current = true; var count = 0; var writes = 0
        let manager = ProviderListManager(isCurrent: { current }, send: { request in
            count += 1
            if request.method != "GET" { writes += 1 }
            if count == 4 { current = false }
            return Self.response(request.path == "/user" ? #"{"id":7}"# : #"[{"id":42,"type":"static","private":true}]"#)
        })
        await manager.refresh()
        let result = await manager.submit(id: "mdblist:42", name: "Edit", privacy: "public")
        XCTAssertFalse(result); XCTAssertEqual(writes, 0)
    }
    func testLargeUpstreamListIDRemainsExact() throws {
        let data = Data(#"{"provider":"trakt","traktListId":9007199254740993}"#.utf8)
        let source = try JSONDecoder().decode(CollectionSourceDefinition.self, from: data)
        XCTAssertEqual(source["traktListId"], "9007199254740993")
        XCTAssertTrue(String(decoding: try JSONEncoder().encode(source), as: UTF8.self).contains("9007199254740993"))
    }
    func testSingletonListIDAndUnsupportedMediaPermission() {
        XCTAssertTrue(ProviderListPolicy.editable(["ids": [42], "type": "static", "private": true, "mediatype": "anime"], accountID: 7))
        XCTAssertFalse(ProviderListPolicy.editable(["ids": [42, 43], "type": "static", "private": true], accountID: 7))
        XCTAssertFalse(ProviderListPolicy.editable(["id": 42, "type": "static", "private": true, "mediatype": "episode"], accountID: 7))
    }
    func testImportFailureKeepsStoredCollections() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CollectionStore(storageDirectory: directory)
        store.create(title: "Keep")
        XCTAssertThrowsError(try store.importDefinitions(Data(#"[{"title":"Missing id"}]"#.utf8), expectedFile: store.currentFile))
        XCTAssertEqual(store.collections.map(\.title), ["Keep"])
        // A file where a profile directory belongs forces an actual atomic-write failure.
        let blocked = directory.appendingPathComponent("blocked")
        try Data("file".utf8).write(to: blocked)
        let failed = CollectionStore(storageDirectory: blocked)
        XCTAssertThrowsError(try failed.importDefinitions(Data(#"[{"id":"new","title":"No write"}]"#.utf8), expectedFile: failed.currentFile))
        XCTAssertTrue(failed.collections.isEmpty); XCTAssertNotNil(failed.persistenceError)
    }
    @MainActor func testAddonRequiredGenreAndReservedCharacters() {
        var source = CollectionSourceDefinition()
        let catalog = AddonCatalog(type: "movie", id: "feed", extra: [CatalogExtra(name: "genre", isRequired: true, options: ["Action & Adventure"])])
        source["genre"] = "none"
        XCTAssertEqual(CollectionSourceResolver.addonCatalogID(source, catalog: catalog), "feed?genre=Action%20%26%20Adventure")
        source["genre"] = "invalid"
        XCTAssertEqual(CollectionSourceResolver.addonCatalogID(source, catalog: catalog), "feed?genre=Action%20%26%20Adventure")
    }
    @MainActor func testAllTMDBSourceRoutes() throws {
        for (kind, expected, paged) in [("LIST", "list/42", true), ("COLLECTION", "collection/42", false), ("COMPANY", "discover/movie", true), ("NETWORK", "discover/tv", true), ("DISCOVER", "discover/movie", true), ("PERSON", "person/42/combined_credits", false), ("DIRECTOR", "person/42/combined_credits", false)] {
            var source = CollectionSourceDefinition(provider: "tmdb")
            source["tmdbSourceType"] = kind; source.setNumber("tmdbId", "42")
            let plan = try CollectionSourceResolver.tmdbPlan(source, page: 1)
            XCTAssertEqual(plan.path, expected); XCTAssertEqual(plan.paged, paged)
        }
    }
    static func response(_ body: String, status: Int = 200) -> TrackingHTTPResponse { TrackingHTTPResponse(status: status, body: body, headers: [:], data: Data(body.utf8)) }
}
