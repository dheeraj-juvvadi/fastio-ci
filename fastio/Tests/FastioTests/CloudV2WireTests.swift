import XCTest
@testable import Fastio

enum CloudV2Fixtures {
    // 15:36 IST, matching the approved timeline's clock.
    static let now = Date(timeIntervalSince1970: 1_796_983_560)
    static let success = #"{"success":true,"data":null}"#

    static func response(_ request: URLRequest, _ json: String = success, status: Int = 200) throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        return (Data(json.utf8), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status,
                                                              httpVersion: nil, headerFields: nil)))
    }

    static func file(_ id: Int = 0, _ name: String = "Harbour.2023.mkv", size: Int64 = 300) -> LibraryCloudFile {
        LibraryCloudFile(providerID: String(id), name: name, size: size, mime: nil)
    }

    static func item(_ id: Int, _ name: String = "Harbour.2023.1080p", kind: LibraryCloudKind = .torrent,
                     status: String = "completed", ready: Bool = true, files: [LibraryCloudFile]? = nil,
                     age: TimeInterval = 3600, cachedAgo: TimeInterval? = 600) -> LibraryCloudItem {
        LibraryCloudItem(kind: kind, providerID: String(id), name: name, status: status,
                         ready: ready, files: files ?? (ready ? [file()] : []), hash: "media-\(id)",
                         activity: .init(active: !ready, bytes: 300, created: now.addingTimeInterval(-age),
                                         cached: cachedAgo.map { now.addingTimeInterval(-$0) }, tags: []))
    }

    static func board(_ items: [LibraryCloudItem], extras: CloudExtras = .init(), profile: CloudProfileMedia = .init()) -> CloudBoard {
        CloudBoard(items: items, extras: extras, profile: CloudProfileIndex(profile), now: now)
    }

    static func decode(_ json: String, kind: LibraryCloudKind = .torrent) throws -> LibraryCloudItem {
        try XCTUnwrap(JSONDecoder().decode(TorBoxCloudWireItem.self, from: Data(json.utf8)).mapped(kind: kind))
    }
}

actor CloudV2Requests {
    private(set) var values: [URLRequest] = []
    func append(_ request: URLRequest) { values.append(request) }
}

final class CloudV2WireTests: XCTestCase {
    private typealias F = CloudV2Fixtures

    func testListRetainsRealNumbersAndDistinguishesStalledCheckingAndEvicted() async throws {
        let client = CloudLibraryClient { request, kind in
            XCTAssertEqual(kind, .torbox)
            XCTAssertEqual(request.url?.host, "api.torbox.app")
            XCTAssertEqual(request.url?.path, "/v1/api/torrents/mylist")
            XCTAssertTrue(request.url?.query?.contains("bypass_cache=true") == true)
            return try F.response(request, """
            {"success":true,"data":[
              {"id":41,"name":"River.2024.1080p","size":7800000000,"download_state":"downloading","active":true,
               "created_at":"2026-12-09T18:01:04.123Z","download_speed":3001000,"eta":763,"seeds":6,
               "total_downloaded":11500000,"tags":["Later"],"progress":0.47,"files":null,"download_finished":false},
              {"id":"42","download_state":"stalled (no seeds)","seeds":0,"eta":8640000,"progress":32,"active":true},
              {"id":43,"download_state":"metaDL","download_speed":-1,"progress":102,"size":-1,"eta":-2},
              {"id":44,"download_state":"completed","download_finished":true,"download_present":false,"files":[{"id":0,"name":"Movie.mkv"}]},
              {"id":45,"status":"completed","download_finished":false,"download_present":true},
              {"id":46,"download_state":"cached","airlocked":true,"download_present":true},
              {"id":47,"download_state":"cached","files":[{"id":0,"name":"unsafe.mkv","infected":true}]},
              {"hash":"42abc","name":"Hash only","download_state":"downloading"},
              {"id":48,"download_state":"uploading","active":true,"download_present":true,"download_finished":true}
            ]}
            """)
        }
        let items = try await client.list(.torrent, key: "fixture", fresh: true)
        XCTAssertEqual(items.count, 9)
        guard items.count == 9 else { return }
        let info = items[0].activity
        XCTAssertEqual(info.bytes, 7_800_000_000)
        XCTAssertEqual(info.fraction, 0.47)
        XCTAssertEqual(info.speed, 3_001_000)
        XCTAssertEqual(info.received, 11_500_000)
        XCTAssertEqual(info.seeds, 6)
        XCTAssertEqual(info.eta, 763)
        XCTAssertEqual(info.tags, ["Later"])
        XCTAssertNotNil(info.created)
        XCTAssertEqual(items[0].phase, .downloading)
        XCTAssertEqual(items[1].phase, .stalled)
        XCTAssertEqual(items[1].activity.fraction, 0.32)
        XCTAssertNil(items[1].activity.eta)
        XCTAssertEqual(items[2].phase, .checking)
        XCTAssertNil(items[2].activity.speed)
        XCTAssertNil(items[2].activity.fraction)
        XCTAssertNil(items[2].knownSize)
        XCTAssertFalse(items[3].ready)
        XCTAssertEqual(items[3].phase, .missing)
        XCTAssertTrue(items[3].downloadable.isEmpty)
        XCTAssertFalse(items[4].ready)
        XCTAssertEqual(items[5].phase, .blocked)
        XCTAssertFalse(items[5].ready)
        XCTAssertTrue(items[6].downloadable.isEmpty)
        XCTAssertFalse(items[6].canPlay(try XCTUnwrap(items[6].files.first)))
        do {
            _ = try await client.playbackURL(item: items[6], fileID: "id:0", key: "fixture")
            XCTFail("A blocked file reached the resolver.")
        } catch { XCTAssertEqual((error as? URLError)?.code, .fileDoesNotExist) }
        XCTAssertNil(items[7].remoteID)
        XCTAssertEqual(items[8].phase, .seeding)
        XCTAssertTrue(items[8].occupiesSlot)
    }

    func testAccountProjectionIgnoresPrivateFieldsAndDoesNotInventAnUnknownPlan() throws {
        let data = Data("""
        [{"plan":1,"total_downloaded":7,"total_bytes_downloaded":2011071321,"additional_concurrent_slots":2,
          "premium_expires_at":"2027-01-14T02:00:00+00:00","settings":{"anything":"ignore"}}]
        """.utf8)
        let account = try JSONDecoder().decode(CloudAccount.self, from: data)
        XCTAssertEqual(account.slots, 5)
        XCTAssertEqual(account.planName, "Essential")
        XCTAssertNotNil(account.expiry)
        XCTAssertEqual(account.lifetimeBytes, 2_011_071_321)
        XCTAssertEqual(CloudAccount(plan: 0).slots, 1)
        XCTAssertEqual(CloudAccount(plan: 2).slots, 10)
        XCTAssertEqual(CloudAccount(plan: 3).slots, 5)
        XCTAssertNil(CloudAccount(plan: 88).slots)
        XCTAssertNil(CloudAccount(plan: 1, extraSlots: Int.max).slots)
        XCTAssertFalse(CloudAccount(plan: 0).supportsQueue(at: F.now))
        XCTAssertFalse(CloudAccount(plan: 1, expiry: F.now).supportsQueue(at: F.now))
        XCTAssertFalse(CloudAccount(plan: nil).supportsQueue(at: F.now))
        XCTAssertTrue(CloudAccount(plan: 3, expiry: F.now.addingTimeInterval(600)).supportsQueue(at: F.now))
        XCTAssertThrowsError(try JSONDecoder().decode(CloudAccount.self, from: Data("{}".utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(CloudAccount.self, from: Data("[]".utf8)))
    }

    func testSupplementalRequestsUseSeparateQueueNamespacesAndKeepPartialFailures() async throws {
        let recorder = CloudV2Requests()
        let client = CloudLibraryClient { request, kind in
            await recorder.append(request)
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(kind, .torbox)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            XCTAssertFalse(url.absoluteString.contains("fixture"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
            switch url.path {
            case "/v1/api/user/me":
                return try F.response(request, #"{"success":true,"data":{"id":123,"plan":1}}"#)
            case "/v1/api/queued/getqueued":
                let type = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .first { $0.name == "type" }?.value)
                if type == "usenet" { return try F.response(request, #"{"success":false}"#, status: 403) }
                XCTAssertTrue(["torrent", "webdl"].contains(type))
                return try F.response(request, """
                {"success":true,"data":[{"id":9,"type":"\(type)","name":"Queue","name_override":"Riverside",
                "magnet":"private","created_at":"2026-12-19T01:00:00Z"}]}
                """)
            case "/v1/api/integration/jobs": return try F.response(request, #"{"success":true,"data":[]}"#)
            default: XCTFail("Unexpected request"); throw URLError(.badURL)
            }
        }
        let extras = await client.cloudExtras(key: "fixture")
        let active = F.item(9)
        let board = F.board([active], extras: extras)
        XCTAssertEqual(extras.plan?.slots, 3)
        XCTAssertEqual(extras.queued.map(\.name), ["Riverside", "Riverside"])
        XCTAssertEqual(extras.queueFailures, [.usenet])
        XCTAssertEqual(board.slots.queue.count, 2)
        XCTAssertEqual(board.byID.count, 3)
        XCTAssertFalse(board.slots.queue.contains(active.id))
        XCTAssertTrue(extras.queued.allSatisfy { !$0.ready && !$0.occupiesSlot && $0.phase == .queued })
        let requests = await recorder.values
        XCTAssertEqual(requests.count, 5)
    }

    func testDisconnectedAndDeniedAccountsDoNotStartMoreRequests() async {
        let recorder = CloudV2Requests()
        let client = CloudLibraryClient { request, _ in
            await recorder.append(request)
            return try F.response(request, #"{"success":false}"#, status: 401)
        }
        let empty = await client.cloudExtras(key: "")
        let rejected = await client.cloudExtras(key: "fixture")
        XCTAssertEqual(empty.account, .disconnected)
        XCTAssertEqual(rejected.account, .unauthorized)
        XCTAssertTrue(rejected.transfersFailed)
        let requests = await recorder.values
        XCTAssertEqual(requests.map { $0.url?.path }, ["/v1/api/user/me"])
    }

    @MainActor func testRotatedSettingsCannotLoadAgainstAnOldScope() async {
        var settings = DebridSettings(torboxAPIKey: "initial-fixture", cloudLibraryEnabled: true)
        let scope = CloudLibraryScope(profile: UUID(), settings: settings)
        settings.torboxAPIKey = "rotated-fixture"
        let client = CloudLibraryClient { _, _ in
            XCTFail("Changed credentials must not be used under an old scope.")
            throw CancellationError()
        }
        let store = CloudLibraryBrowseStore()
        await store.load(scope: scope, settings: settings, client: client)
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertTrue(store.failures.isEmpty)
        XCTAssertFalse(store.loading)
    }

    @MainActor func testTorBoxBackoffSkipsRemainingReadsButStillLoadsPremiumize() async {
        var settings = DebridSettings(torboxAPIKey: "fixture", cloudLibraryEnabled: true)
        settings.setAPIKey("other", for: "premiumize")
        let scope = CloudLibraryScope(profile: UUID(), settings: settings)
        let store = CloudLibraryBrowseStore()
        let requests = CloudV2Requests()
        let client = CloudLibraryClient { request, _ in
            await requests.append(request)
            if request.url?.host == "www.premiumize.me" {
                return try F.response(request, #"{"status":"success","files":[{"id":"one","name":"Movie.mp4"}]}"#)
            }
            return try F.response(request, "{}", status: 429)
        }
        await store.load(scope: scope, settings: settings, client: client)
        let values = await requests.values
        XCTAssertEqual(values.count, 2)
        XCTAssertEqual(store.failures, [.torrent, .usenet, .web])
        XCTAssertEqual(store.items.first?.name, "Movie.mp4")
        let extras = await client.cloudExtras(key: "fixture")
        XCTAssertEqual(extras.account, .unavailable)
        XCTAssertTrue(extras.transfersFailed)
        let all = await requests.values
        XCTAssertEqual(all.count, 3)
    }

    func testTransfersLinkOnlyToExactFilesAndApprovedDestinations() async throws {
        let client = CloudLibraryClient { request, _ in
            try F.response(request, """
            {"success":true,"data":[
              {"id":1,"type":"torrent","hash":"MEDIA-9","file_id":0,"integration":"GoFile","status":"completed","progress":1,"download_url":"https://gofile.io/d/example"},
              {"id":2,"type":"torrent","hash":"media-9","file_id":1,"status":"uploading","integration":"1fichier","progress":0.25,"download_url":"https://1fichier.com/other"},
              {"id":3,"type":"torrent","hash":"media-9","file_id":0,"status":"completed","integration":"gofile","download_url":"https://gofile.io.invalid/fake"},
              {"id":4,"type":"webdownload","hash":"media-9","file_id":0,"status":"completed","integration":"gofile","download_url":"file:///tmp/example"},
              {"id":5,"type":"torrent","hash":"media-9","file_id":0,"status":"failed","integration":"gofile","download_url":"https://gofile.io/d/failed"},
              {"id":6,"type":"torrent","hash":"media-9","file_id":0,"status":"completed","integration":"gofile","download_url":"https://\("fixture"):\("invalid")@gofile.io/d/not-allowed"},
              {"id":7,"type":"torrent","hash":"media-9","file_id":0,"status":"completed","integration":"gofile","zip":true,"download_url":"https://gofile.io/d/zip"}
            ]}
            """)
        }
        let transfers = try await client.transfers(key: "fixture")
        let item = F.item(9, files: [F.file(), F.file(1, "Second.mkv", size: 8000)])
        let board = F.board([item], extras: .init(transfers: transfers))
        XCTAssertEqual(board.linkCount, 2)
        XCTAssertEqual(board.failedTransferCount, 1)
        XCTAssertEqual(board.issueCount, 1)
        XCTAssertEqual(board.activeTransferIDs, ["2"])
        XCTAssertEqual(board.links[item.id]?["id:0"]?.id, "1")
        XCTAssertNil(board.links[item.id]?["id:1"])
        XCTAssertEqual(board.sizesByTransfer["2"], 8000)
        var duplicate = F.item(10, files: item.files)
        duplicate.hash = item.hash
        let ambiguous = F.board([item, duplicate], extras: .init(transfers: transfers))
        XCTAssertTrue(ambiguous.links.isEmpty)
        XCTAssertTrue(ambiguous.sizesByTransfer.isEmpty)
        XCTAssertEqual(CloudText.transferBytes(board.sizesByTransfer["2"], transfers.first { $0.id == "2" }?.progress), 2000)
        XCTAssertFalse(try XCTUnwrap(transfers.first { $0.id == "7" }).matches(item, file: F.file()))
        XCTAssertNil(CloudText.transferBytes(nil, 0.5))
        XCTAssertNil(CloudText.transferBytes(12, .nan))
        XCTAssertEqual(CloudText.transferBytes(Int64.max, 1), Int64.max)
    }
}
