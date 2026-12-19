import XCTest
@testable import Fastio

final class CloudV2WriteTests: XCTestCase {
    private typealias F = CloudV2Fixtures
    private static let ready = """
    {"id":87,"name":"Harbour.2023","hash":"harbour","size":8000,"download_present":true,
     "download_finished":true,"active":false,"tags":["Keep"],"files":[{"id":0,"name":"Harbour.2023.mkv","size":8000}]}
    """
    private static let stalled = """
    {"id":87,"name":"Harbour.2023","hash":"harbour","size":8000,"download_state":"stalled (no seeds)",
     "active":true,"tags":["Keep"],"download_present":false,"download_finished":false}
    """

    private func makeClient(_ recorder: CloudV2Requests, fresh: String, receipt: String = CloudV2Fixtures.success,
                        status: Int = 200) -> CloudLibraryClient {
        CloudLibraryClient { request, kind in
            await recorder.append(request)
            XCTAssertEqual(kind, .torbox)
            XCTAssertEqual(request.url?.host, "api.torbox.app")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            XCTAssertFalse(request.url?.absoluteString.contains("fixture") == true)
            if request.httpMethod == "GET" {
                XCTAssertTrue(request.url?.query?.contains("bypass_cache=true") == true)
                return try F.response(request, "{\"success\":true,\"data\":\(fresh)}")
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            return try F.response(request, receipt, status: status)
        }
    }

    private func body(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    func testRemoveOnlyOneVerifiedIDWithCorrectFieldForEachProviderKind() async throws {
        for (kind, endpoint, field) in [(LibraryCloudKind.torrent, "torrents/controltorrent", "torrent_id"),
                                        (.web, "webdl/controlwebdownload", "webdl_id"),
                                        (.usenet, "usenet/controlusenetdownload", "usenet_id")] {
            let recorder = CloudV2Requests()
            let client = makeClient(recorder, fresh: Self.ready)
            let item = try F.decode(Self.ready, kind: kind)
            try await client.perform(.control(.delete), item: item, key: "fixture", current: { true })
            let requests = await recorder.values
            XCTAssertEqual(requests.count, 2)
            XCTAssertEqual(requests.first?.url?.path, "/v1/api/\(kind.rawValue)/myitem")
            let request = try XCTUnwrap(requests.last)
            XCTAssertEqual(request.url?.path, "/v1/api/" + endpoint)
            XCTAssertEqual(request.httpMethod, "POST")
            let fields = try body(request)
            XCTAssertEqual(fields[field] as? Int, 87)
            XCTAssertEqual(fields["operation"] as? String, "delete")
            XCTAssertNil(fields["all"])
            XCTAssertEqual(fields.count, 2)
        }
    }

    func testRemoveRejectsChangedIdentityNewFilesAndFinishedJobWithoutWriting() async throws {
        let changes = [
            (Self.ready, Self.ready.replacingOccurrences(of: "harbour", with: "other")),
            (Self.ready, Self.ready.replacingOccurrences(of: "2023.mkv", with: "2024.mkv")),
            (Self.ready, Self.ready.replacingOccurrences(of: "Keep", with: "Important")),
            (Self.stalled, Self.ready),
            (Self.ready, Self.ready.replacingOccurrences(of: "\"id\":87", with: "\"id\":23"))
        ]
        for (original, now) in changes {
            let recorder = CloudV2Requests()
            let item = try F.decode(original)
            do {
                try await makeClient(recorder, fresh: now).perform(.control(.delete), item: item, key: "fixture", current: { true })
                XCTFail("Stale removal was accepted.")
            } catch { XCTAssertEqual(error as? CloudRequestError, .changed) }
            let requests = await recorder.values
            XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
        }
    }

    func testAccountChangeBetweenReadAndWriteCancelsMutationAndInvalidIDsNeverLeaveMac() async throws {
        let recorder = CloudV2Requests()
        let client = makeClient(recorder, fresh: Self.ready)
        let item = try F.decode(Self.ready)
        do {
            try await client.perform(.control(.delete), item: item, key: "fixture") {
                await recorder.values.isEmpty
            }
            XCTFail("A changed account should prevent the POST.")
        } catch { XCTAssertTrue(error is CancellationError) }
        let invalid = [
            try F.decode(#"{"id":-1,"name":"Invalid","hash":"a"}"#),
            try F.decode(#"{"id":"012","hash":"b"}"#),
            try F.decode(#"{"hash":"123"}"#),
            try F.decode(Self.ready, kind: .file)
        ]
        for denied in invalid {
            do {
                try await client.perform(.control(.delete), item: denied, key: "fixture", current: { true })
                XCTFail("Unsupported control started a network request.")
            } catch { XCTAssertEqual(error as? CloudRequestError, .unsupported) }
        }
        let requests = await recorder.values
        XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }

    func testQueueAndDownloadWithSameNumberNeverShareControlEndpoint() async throws {
        let recorder = CloudV2Requests()
        let row = #"{"id":87,"type":"torrent","name":"Harbour.2023","hash":"harbour"}"#
        let client = makeClient(recorder, fresh: row)
        let item = LibraryCloudItem(kind: .torrent, providerID: "87", name: "Harbour.2023", status: "queued",
                                    ready: false, files: [], hash: "harbour", activity: .init(inQueue: true))
        try await client.perform(.control(.start), item: item, key: "fixture", current: { true })
        let requests = await recorder.values
        XCTAssertEqual(requests.first?.url?.path, "/v1/api/queued/getqueued")
        XCTAssertTrue(requests.first?.url?.query?.contains("type=torrent") == true)
        let write = try XCTUnwrap(requests.last)
        XCTAssertEqual(write.url?.path, "/v1/api/queued/controlqueued")
        let fields = try body(write)
        XCTAssertEqual(fields["queued_id"] as? Int, 87)
        XCTAssertEqual(fields["operation"] as? String, "start")
        XCTAssertNil(fields["torrent_id"])
        XCTAssertFalse(CloudControl.start.supports(try F.decode(Self.ready)))
        XCTAssertFalse(CloudControl.resume.supports(item))
    }

    func testDoctorReannouncesOnlyAStalledTorrent() async throws {
        let recorder = CloudV2Requests()
        let torrent = try F.decode(Self.stalled)
        try await makeClient(recorder, fresh: Self.stalled).perform(.control(.reannounce), item: torrent, key: "fixture", current: { true })
        let requests = await recorder.values
        let fields = try body(XCTUnwrap(requests.last))
        XCTAssertEqual(fields["operation"] as? String, "reannounce")
        XCTAssertFalse(CloudControl.resume.supports(torrent))
        XCTAssertFalse(CloudControl.reannounce.supports(try F.decode(Self.stalled, kind: .web)))
        let paused = try F.decode(Self.stalled.replacingOccurrences(of: "stalled (no seeds)", with: "paused"))
        XCTAssertTrue(CloudControl.resume.supports(paused))
    }

    func testTagsMergeFreshTagsCaseInsensitivelyAndNeverReplaceMissingArray() async throws {
        let tagUpdate = Self.ready.replacingOccurrences(of: #"["Keep"]"#, with: #"["Keep","New"]"#)
        for (kind, endpoint, field) in [(LibraryCloudKind.torrent, "torrents/edittorrent", "torrent_id"),
                                        (.usenet, "usenet/editusenetdownload", "usenet_download_id"),
                                        (.web, "webdl/editwebdownload", "webdl_id")] {
            let recorder = CloudV2Requests()
            let client = makeClient(recorder, fresh: tagUpdate)
            let item = try F.decode(Self.ready, kind: kind)
            try await client.perform(.tag("River"), item: item, key: "fixture", current: { true })
            try await client.perform(.tag("nEW"), item: item, key: "fixture", current: { true })
            let requests = await recorder.values
            XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PUT", "GET"])
            let update = try XCTUnwrap(requests.first { $0.httpMethod == "PUT" })
            XCTAssertEqual(update.url?.path, "/v1/api/" + endpoint)
            let fields = try body(update)
            XCTAssertEqual(fields[field] as? Int, 87)
            XCTAssertEqual(fields["tags"] as? [String], ["Keep", "New", "River"])
        }
        let recorder = CloudV2Requests()
        let missing = Self.ready.replacingOccurrences(of: #"["Keep"]"#, with: "null")
        let item = try F.decode(Self.ready)
        do {
            try await makeClient(recorder, fresh: missing).perform(.tag("River"), item: item, key: "fixture", current: { true })
            XCTFail("Unknown tags should never be replaced.")
        } catch { XCTAssertEqual(error as? CloudRequestError, .unsupported) }
        let requests = await recorder.values
        XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }

    func testExternalUploadRequiresExactFileAndRespectsHostCapabilities() async throws {
        let item = try F.decode(Self.ready, kind: .web)
        let file = try XCTUnwrap(item.files.first)
        XCTAssertNil(CloudDestination.gofile.unavailableReason(file: file))
        XCTAssertNil(CloudDestination.onefichier.unavailableReason(file: F.file(size: 2_147_483_647)))
        XCTAssertNotNil(CloudDestination.onefichier.unavailableReason(file: F.file(size: 2_147_483_648)))
        XCTAssertNotNil(CloudDestination.gofile.unavailableReason(file: nil))
        for destination in [CloudDestination.pixeldrain, .googledrive, .onedrive] {
            XCTAssertNotNil(destination.unavailableReason(file: file))
        }
        let recorder = CloudV2Requests()
        let client = makeClient(recorder, fresh: Self.ready)
        try await client.perform(.send(.gofile, file), item: item, key: "fixture", current: { true })
        let requests = await recorder.values
        let request = try XCTUnwrap(requests.last)
        XCTAssertEqual(request.url?.path, "/v1/api/integration/gofile")
        let fields = try body(request)
        XCTAssertEqual(fields["type"] as? String, "webdownload")
        XCTAssertEqual(fields["file_id"] as? Int, 0)
        XCTAssertEqual(fields["zip"] as? Bool, false)
        XCTAssertEqual(fields["id"] as? Int, 87)
        XCTAssertEqual(fields.count, 4)
        for command in [CloudCommand.send(.pixeldrain, file), .send(.gofile, F.file(3))] {
            do {
                try await client.perform(command, item: item, key: "fixture", current: { true })
                XCTFail("Unsupported transfer was submitted.")
            } catch { XCTAssertEqual(error as? CloudRequestError, .unsupported) }
        }
        let writes = await recorder.values.filter { $0.httpMethod == "POST" }
        XCTAssertEqual(writes.count, 1)
    }

    func testRejectedThrottledAndUncertainRequestsNeverRetryOrSurfaceRawBody() async throws {
        let item = try F.decode(Self.ready)
        let scenarios: [(Int, String, CloudRequestError)] = [
            (200, #"{"success":false,"detail":"private fixture text"}"#, .rejected),
            (200, "{}", .unconfirmed), (401, "{}", .denied), (429, "{}", .throttled), (503, "{}", .unconfirmed)
        ]
        for (status, receipt, expected) in scenarios {
            let recorder = CloudV2Requests()
            let client = makeClient(recorder, fresh: Self.ready, receipt: receipt, status: status)
            do {
                try await client.perform(.control(.delete), item: item, key: "fixture", current: { true })
                XCTFail("Unexpected success.")
            } catch {
                XCTAssertEqual(error as? CloudRequestError, expected)
                XCTAssertFalse(expected.message.contains("private fixture text"))
            }
            let requests = await recorder.values
            XCTAssertEqual(requests.map(\.httpMethod), ["GET", "POST"])
        }
    }
}
