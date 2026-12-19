import XCTest
@testable import Fastio

final class CloudPixeldrainTests: XCTestCase {
    private typealias F = CloudV2Fixtures
    private static let item = """
    {"id":87,"name":"Harbour","hash":"fixture-hash","size":8000,"download_present":true,
     "download_finished":true,"files":[{"id":0,"name":"Harbour.mkv","size":8000}]}
    """
    private static let accepted = #"{"success":true,"error":null,"data":{"job_id":0}}"#
    private static let settings = DebridSettings(torboxAPIKey: "fixture", cloudLibraryEnabled: true)
    private static let scope = CloudLibraryScope(profile: UUID(), settings: settings)

    // Retain only methods. Even synthetic upload bodies should not go to
    // request recorders, debug descriptions or failed equality diagnostics.
    private actor Calls {
        private(set) var methods: [String] = []
        func logMethod(_ method: String?) { methods.append(method ?? "") }
    }

    private func target(kind: LibraryCloudKind = .torrent) throws -> CloudPixeldrainTarget {
        let item = try F.decode(Self.item, kind: kind)
        let file = try XCTUnwrap(item.files.first)
        return try XCTUnwrap(CloudPixeldrainTarget(scope: Self.scope, item: item, file: file))
    }

    private static func fresh(_ request: URLRequest, item: String = CloudPixeldrainTests.item) throws -> (Data, HTTPURLResponse) {
        try F.response(request, "{\"success\":true,\"data\":\(item)}")
    }

    func testExplicitSingleTransferUsesOnlyProtectedEndpointAndOneFile() async throws {
        for (kind, type) in [(LibraryCloudKind.torrent, "torrent"), (.usenet, "usenet"), (.web, "webdownload")] {
            let target = try target(kind: kind)
            let calls = Calls()
            let transport: TorBoxRegionClient.Fetch = { request, current in
                let valid = await current()
                XCTAssertTrue(valid)
                await calls.logMethod(request.httpMethod)
                XCTAssertTrue(request.url?.scheme == "https" && request.url?.host == "api.torbox.app")
                XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
                XCTAssertTrue(request.allHTTPHeaderFields?.values.contains { $0.contains("synthetic-value") } == false)
                XCTAssertFalse(request.url?.absoluteString.contains("synthetic-value") == true)
                XCTAssertFalse(request.httpShouldHandleCookies)
                XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
                if request.httpMethod == "GET" {
                    XCTAssertTrue(request.url?.path == "/v1/api/\(kind.rawValue)/myitem")
                    XCTAssertTrue(request.url?.query == "id=87&bypass_cache=true")
                    XCTAssertTrue(request.httpBody == nil)
                    return try Self.fresh(request)
                }
                XCTAssertTrue(request.url?.absoluteString == "https://api.torbox.app/v1/api/integration/pixeldrain")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
                let body = try XCTUnwrap(request.httpBody)
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(fields.count, 5)
                XCTAssertTrue(fields["id"] as? Int == 87 && fields["file_id"] as? Int == 0)
                XCTAssertTrue(fields["type"] as? String == type && fields["zip"] as? Bool == false)
                XCTAssertTrue(fields["pixeldrain_token"] as? String == "synthetic-value")
                return try F.response(request, Self.accepted)
            }
            try await target.send(confirmed: true, key: "synthetic-value", torboxKey: "fixture",
                                  current: { true }, fetch: transport)
            do {
                try await target.send(confirmed: true, key: "synthetic-value", torboxKey: "fixture",
                                      current: { true }, fetch: transport)
                XCTFail("A spent confirmation was reused.")
            } catch { XCTAssertEqual(error as? CloudRequestError, .unsupported) }
            let methods = await calls.methods
            XCTAssertEqual(methods, ["GET", "POST"])
        }
    }

    func testMissingConsentInvalidInputOrDifferentAccountDoesNotEvenRead() async throws {
        let denied: [(Bool, String, String)] = [
            (false, "synthetic", "fixture"), (true, "", "fixture"), (true, "a b", "fixture"),
            (true, "abc\n", "fixture"), (true, "abc\u{0}", "fixture"), (true, "https://invalid.example", "fixture"),
            (true, String(repeating: "a", count: 513), "fixture"), (true, "fixture", "fixture"),
            (true, "synthetic", "changed"), (true, "synthetic", "")
        ]
        for (confirmed, key, account) in denied {
            let target = try target()
            do {
                try await target.send(confirmed: confirmed, key: key, torboxKey: account, current: { true }) { _, _ in
                    XCTFail("A request started without valid consent.")
                    throw CancellationError()
                }
                XCTFail("Unsupported confirmation was accepted.")
            } catch { XCTAssertEqual(error as? CloudRequestError, .unsupported) }
        }
        let ready = try F.decode(Self.item)
        let file = try XCTUnwrap(ready.files.first)
        XCTAssertNotNil(CloudDestination.pixeldrain.unavailableReason(file: file))
        for scope in [CloudLibraryScope(profile: nil, settings: Self.settings),
                      CloudLibraryScope(profile: UUID(), settings: DebridSettings())] {
            XCTAssertNil(CloudPixeldrainTarget(scope: scope, item: ready, file: file))
        }
    }

    func testOnlyUniqueNamedCachedSafeSizedFilesCanReachConfirmation() throws {
        func target(_ json: String, kind: LibraryCloudKind = .torrent) throws -> CloudPixeldrainTarget? {
            let item = try F.decode(json, kind: kind)
            return CloudPixeldrainTarget(scope: Self.scope, item: item, file: try XCTUnwrap(item.files.first))
        }
        XCTAssertNotNil(try target(Self.item.replacingOccurrences(of: "8000", with: "107374182399")))
        XCTAssertNil(try target(Self.item, kind: .file))
        for (old, replacement) in [
            ("8000", "107374182400"), ("8000", "0"), ("8000", "-1"), ("8000", "null"),
            (#""id":87"#, #""id":"087""#), (#""id":0"#, #""id":"00""#), (#""id":0"#, #""id":-1"#),
            (#""id":0"#, #""id":0,"infected":true"#), (#""id":0"#, #""id":0,"link":"https://invalid.example""#),
            (#""download_present":true"#, #""download_present":false"#),
            (#""download_finished":true"#, #""download_finished":false"#),
            (#""download_finished":true"#, #""download_finished":true,"airlocked":true"#),
            ("fixture-hash", ""), ("Harbour.mkv", "../Harbour.mkv"), ("Harbour.mkv", "Harbour\\n.mkv"),
            ("Harbour.mkv", "Harbour\\u202E.mkv"), ("Harbour.mkv", "https://invalid.example/Harbour.mkv")
        ] {
            XCTAssertNil(try target(Self.item.replacingOccurrences(of: old, with: replacement)))
        }
        let ready = try F.decode(Self.item)
        let file = try XCTUnwrap(ready.files.first)
        for duplicate in [file, F.file(0, "Other.mkv"), F.file(1, "HARBOUR.mkv"),
                          LibraryCloudFile(providerID: "00", name: "Other", size: 8, mime: nil)] {
            let item = LibraryCloudItem(kind: .torrent, providerID: "87", name: ready.name, status: ready.status,
                                        ready: true, files: [file, duplicate], hash: ready.hash, activity: ready.activity)
            XCTAssertNil(CloudPixeldrainTarget(scope: Self.scope, item: item, file: file))
        }
        XCTAssertNil(CloudPixeldrainTarget(scope: Self.scope, item: ready, file: F.file(3, file.name)))
    }

    func testChangedOrAmbiguousWireRowsBlockPostEvenWhenBrowserDeduplicates() async throws {
        for (before, after) in [
            ("fixture-hash", "changed"), (#""id":87"#, #""id":88"#), ("8000", "8001"),
            ("Harbour.mkv", "New.mkv"), (#""id":0"#, #""id":0,"infected":true"#),
            (#""id":0"#, #""id":0,"absolute_path":"../hidden.mkv""#),
            (#""id":0"#, #""id":0,"absolute_path":"folder/other.mkv""#),
            (#""download_present":true"#, #""download_present":false"#),
            (#""download_present":true"#, #""download_present":true,"cached":false"#),
            (#""size":8000}]"#, #""size":8000},{"id":0,"name":"Other.mkv","size":8000}]"#),
            (#""size":8000}]"#, #""size":8000},{"id":"00","name":"Other","size":8}]"#),
            (#""size":8000}]"#, #""size":8000},{"id":0}]"#)
        ] {
            let target = try target()
            let changed = Self.item.replacingOccurrences(of: before, with: after)
            let calls = Calls()
            do {
                try await target.send(confirmed: true, key: "synthetic", torboxKey: "fixture", current: { true }) { request, _ in
                    await calls.logMethod(request.httpMethod)
                    return try Self.fresh(request, item: changed)
                }
                XCTFail("A stale or duplicate file was accepted.")
            } catch { XCTAssertEqual(error as? CloudRequestError, .changed) }
            let methods = await calls.methods
            XCTAssertEqual(methods, ["GET"])
        }
    }

    @MainActor private final class Availability {
        var current = true
        func hide() { current = false }
    }

    @MainActor func testAccountChangeOrCancellationDuringFreshReadPreventsWrite() async throws {
        for cancel in [false, true] {
            let target = try target()
            let scope = Availability()
            let calls = Calls()
            let action = Task {
                try await target.send(confirmed: true, key: "synthetic", torboxKey: "fixture",
                                      current: { scope.current }) { request, _ in
                    await calls.logMethod(request.httpMethod)
                    if cancel { withUnsafeCurrentTask { $0?.cancel() } }
                    else { await scope.hide() }
                    return try Self.fresh(request)
                }
            }
            do {
                try await action.value
                XCTFail("Invalidated transfer was accepted.")
            } catch {
                if cancel { XCTAssertTrue(error is CancellationError) }
                else { XCTAssertEqual(error as? CloudRequestError, .changed) }
            }
            let methods = await calls.methods
            XCTAssertEqual(methods, ["GET"])
        }
    }

    @MainActor func testHideAndUnmountClearSheetAndCancelWorkspaceTaskWithoutLiveAccess() throws {
        let target = try target()
        let board = F.board([target.item], extras: .init(account: .available(.init(plan: 1))))
        let model = CloudWorkspace(scope: Self.scope, settings: Self.settings, initial: board)
        for unmount in [false, true] {
            model.setVisible(true)
            model.panel(.send)
            model.pixeldrain = target
            XCTAssertFalse(model.mayWrite)
            let pending = Task { @MainActor in }
            model.actionTask = pending
            model.busy = "Sending"
            if unmount { model.unmount() } else { model.setVisible(false) }
            XCTAssertTrue(pending.isCancelled)
            XCTAssertNil(model.pixeldrain)
            XCTAssertNil(model.busy)
            XCTAssertNil(model.actionTask)
            model.confirmPixeldrain(target, key: "synthetic", confirmed: true)
            XCTAssertNil(model.actionTask)
        }
    }

    func testRejectedRedirectedAndUncertainResponsesNeverRetryOrExposeBodies() async throws {
        let scenarios: [(Int, String, CloudRequestError)] = [
            (200, #"{"success":false,"detail":"synthetic"}"#, .rejected),
            (200, #"{"success":true,"data":null}"#, .unconfirmed),
            (200, #"{"success":true,"data":{"job_id":-1}}"#, .unconfirmed),
            (200, #"{"success":true,"error":"synthetic","data":{"job_id":1}}"#, .unconfirmed),
            (200, #"{"success":true,"data":{"job_id":"synthetic"}}"#, .unconfirmed),
            (307, Self.accepted, .unconfirmed), (401, "synthetic", .denied), (422, "synthetic", .rejected),
            (429, "synthetic", .throttled), (503, "synthetic", .unconfirmed), (0, "synthetic", .unconfirmed)
        ]
        for (status, receipt, expected) in scenarios {
            let target = try target()
            let calls = Calls()
            let fetch: TorBoxRegionClient.Fetch = { request, _ in
                await calls.logMethod(request.httpMethod)
                if request.httpMethod == "GET" { return try Self.fresh(request) }
                if status == 0 { throw NSError(domain: "synthetic", code: 22) }
                return try F.response(request, receipt, status: status)
            }
            for result in [expected, .unsupported] {
                do {
                    try await target.send(confirmed: true, key: "synthetic", torboxKey: "fixture",
                                          current: { true }, fetch: fetch)
                    XCTFail("Invalid upload receipt was accepted.")
                } catch {
                    XCTAssertEqual(error as? CloudRequestError, result)
                    XCTAssertFalse(result.message.contains("synthetic"))
                }
            }
            let methods = await calls.methods
            XCTAssertEqual(methods, ["GET", "POST"])
        }
    }

    func testOnlyPlainCompletedPixeldrainFilePagesBecomeLinks() throws {
        func transfer(_ url: String, status: String = "completed") throws -> CloudTransfer {
            let payload = try JSONSerialization.data(withJSONObject: [
                "id": 1, "integration": "Pixeldrain", "status": status, "download_url": url, "detail": "synthetic"
            ])
            return try JSONDecoder().decode(CloudTransfer.self, from: payload)
        }
        let url = "https://pixeldrain.com/u/ABC12345"
        XCTAssertTrue(try transfer(url).link?.absoluteString == url)
        for unsafe in [url + "?token=synthetic", url + "#synthetic", url + "/more", url + "%3Fmore",
                       "https://pixeldrain.com.invalid/u/abc", "https://sub.pixeldrain.com/u/abc",
                       "https://pixeldrain.com/api/file/ABC12345", "http://pixeldrain.com/u/abc"] {
            XCTAssertTrue(try transfer(unsafe).link == nil)
        }
        XCTAssertTrue(try transfer(url, status: "failed").link == nil)
        XCTAssertEqual(try transfer(url, status: "untrusted detail").status, "unknown")
    }
}
