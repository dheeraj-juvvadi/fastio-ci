import XCTest
import SwiftUI
@testable import Fastio

final class CloudLibraryBrowseTests: XCTestCase {
    private static func result(_ request: URLRequest, _ json: Any, status: Int = 200) throws -> (Data, HTTPURLResponse) {
        let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: status, httpVersion: nil, headerFields: [:]))
        return (try JSONSerialization.data(withJSONObject: json), response)
    }

    func testTorBoxOffsetsDedupAndKindsRetainProviderFileSelection() async throws {
        let client = CloudLibraryClient { request, budget in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.host, "api.torbox.app")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            if url.path.hasSuffix("/usenet/requestdl") {
                XCTAssertEqual(budget, .torboxRequestDL)
                XCTAssertEqual(query.first { $0.name == "usenet_id" }?.value, "100")
                XCTAssertEqual(query.first { $0.name == "file_id" }?.value, "83")
                return try Self.result(request, ["success": true, "data": "https://media.invalid/chosen.mp4"])
            }
            XCTAssertEqual(url.path, "/v1/api/usenet/mylist")
            XCTAssertEqual(query.first { $0.name == "limit" }?.value, "100")
            XCTAssertEqual(budget, .torbox)
            let offset = query.first { $0.name == "offset" }?.value
            let ids = offset == "0" ? Array(0..<100) : [99, 100]
            if offset != "0" { XCTAssertEqual(offset, "100") }
            return try Self.result(request, ["success": true, "data": ids.map { id -> [String: Any] in
                ["id": id, "name": "Pack \(id)", "download_state": "completed", "files":
                    [["id": 83, "name": "Season/Chapter.mkv"], ["id": "q", "name": "notes.txt"],
                     ["id": 4, "name": "Sample/clip.mp4"]]]
            }])
        }
        let items = try await client.list(.usenet, key: "fixture")
        XCTAssertEqual(items.count, 101)
        let last = try XCTUnwrap(items.last)
        XCTAssertTrue(last.matches(provider: .torbox, type: .usenet, search: "CHAPTER"))
        XCTAssertFalse(last.matches(provider: .premiumize, type: nil, search: "chapter"))
        XCTAssertFalse(last.matches(provider: nil, type: .web, search: ""))
        XCTAssertEqual(last.downloadable.map(\.providerID), ["83"])
        let url = try await client.playbackURL(item: last, fileID: "id:83", key: "fixture")
        XCTAssertEqual(url.lastPathComponent, "chosen.mp4")
        do {
            _ = try await client.playbackURL(item: last, fileID: "id:q", key: "fixture")
            XCTFail("Text file cannot play")
        } catch { XCTAssertEqual((error as? URLError)?.code, .fileDoesNotExist) }
    }

    func testPremiumizeFoldersRootFilesAndExplicitFileLookup() async throws {
        let client = CloudLibraryClient { request, budget in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.host, "www.premiumize.me")
            XCTAssertEqual(budget, .general)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            if url.path == "/api/item/details" {
                XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, "opaque:two")
                return try Self.result(request, ["status": "success", "link": "https://media.invalid/second"])
            }
            if url.path == "/api/account/info" { return try Self.result(request, ["status": "success"]) }
            XCTAssertEqual(url.path, "/api/item/listall")
            return try Self.result(request, ["status": "success", "files": [
                ["id": "opaque:one", "path": "/Shows/S1/First.mp4", "link": "https://media.invalid/first"],
                ["id": "opaque:two", "path": "/Shows/S1/Second.mp4"],
                ["id": "root", "name": "Standalone.mkv"]
            ]])
        }
        try await client.validatePremiumize(key: "fixture")
        let items = try await client.list(.file, key: "fixture")
        XCTAssertEqual(Set(items.map(\.providerID)), ["folder:Shows", "file:root"])
        let folder = try XCTUnwrap(items.first { $0.providerID == "folder:Shows" })
        let first = try await client.playbackURL(item: folder, fileID: "id:opaque:one", key: "fixture")
        let second = try await client.playbackURL(item: folder, fileID: "id:opaque:two", key: "fixture")
        XCTAssertEqual(first.lastPathComponent, "first")
        XCTAssertEqual(second.lastPathComponent, "second")
        XCTAssertNil(CloudLibraryClient.mediaURL("file:///private/unexpected"))
    }

    @MainActor func testDisabledScopeProfileSwitchAndProviderFailure() async throws {
        var settings = DebridSettings(torboxAPIKey: "fixture", cloudLibraryEnabled: true)
        settings.setAPIKey("other-fixture", for: "premiumize")
        settings.setAPIKey("unsupported", for: "realdebrid")
        XCTAssertEqual(settings.cloudProviders, [.torbox, .premiumize])
        let initial = CloudLibraryScope(profile: UUID(), settings: settings)
        let store = CloudLibraryBrowseStore()
        let client = CloudLibraryClient { request, _ in
            let path = try XCTUnwrap(request.url?.path)
            if path == "/api/item/listall" {
                return try Self.result(request, ["status": "success", "files": [["id":"abc", "name":"Movie.mov"]]])
            }
            if path == "/v1/api/webdl/mylist" { return try Self.result(request, [:], status: 403) }
            return try Self.result(request, ["success":true, "data":[]])
        }
        await store.load(scope: initial, settings: settings, client: client)
        XCTAssertEqual(store.items.map(\.name), ["Movie.mov"])
        XCTAssertEqual(store.failures, [.web])
        XCTAssertNotEqual(initial, CloudLibraryScope(profile: UUID(), settings: settings))
        settings.setAPIKey("rotated", for: "premiumize")
        XCTAssertNotEqual(initial, CloudLibraryScope(profile: initial.profile, settings: settings))
        settings.cloudLibraryEnabled = false
        let disabled = CloudLibraryScope(profile: initial.profile, settings: settings)
        await store.load(scope: disabled, settings: settings, client: CloudLibraryClient { _,_ in XCTFail("Disabled account requested cloud data"); throw CancellationError() })
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertTrue(store.failures.isEmpty)
        XCTAssertNil(disabled.account(for: .torbox))
    }

    @MainActor func testBatchQueueKeepsOpaqueIdentityAcrossRestartWithoutLinksOrKeys() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("queue.json")
        let manager = DownloadManager(mintOverride: { _, _ in throw CancellationError() }, rootURL: root, file: file)
        let account = try XCTUnwrap(DownloadItem.identity(for: "fixture-key"))
        let movie = LibraryCloudFile(providerID: "remote:4", name: "Feature.mkv", size: 100, mime: nil,
                                     directURL: URL(string:"https://private.invalid/signed"))
        let extra = LibraryCloudFile(providerID: "5", name: "notes.txt", size: 10, mime: nil)
        let group = LibraryCloudItem(kind: .file, providerID: "folder:Weekend", name: "Weekend", status: "Ready", ready: true, files: [movie, extra])
        XCTAssertEqual(manager.enqueueLibraryFiles(group, selected: [movie.id, extra.id], account: account), 1)
        XCTAssertEqual(manager.enqueueLibraryFiles(group, selected: [movie.id], account: account), 0)
        let data = try Data(contentsOf: file)
        let serialized = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(serialized.contains("fixture-key"))
        XCTAssertFalse(serialized.contains("private.invalid"))
        let persisted = try XCTUnwrap(JSONDecoder().decode([DownloadItem].self, from: data).first)
        XCTAssertEqual(persisted.cloudFile, group.locator(for: movie))
        XCTAssertEqual(persisted.cloudAccount, account)
        XCTAssertTrue(persisted.canResolveAgain)
    }
    @MainActor func testLateAccountResponseCannotPublishAfterProfileChange() async {
        let started = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        var settings = DebridSettings(cloudLibraryEnabled: true)
        settings.setAPIKey("fixture", for: "premiumize")
        let scope = CloudLibraryScope(profile: UUID(), settings: settings)
        let store = CloudLibraryBrowseStore()
        let task = Task {
            await store.load(scope: scope, settings: settings, client: CloudLibraryClient { request, _ in
                started.continuation.yield()
                for await _ in resume.stream { break }
                return try Self.result(request, ["status": "success", "files": [["id": "previous", "name": "Private.mp4"]]])
            })
        }
        for await _ in started.stream { break }
        let empty = DebridSettings()
        let next = CloudLibraryScope(profile: UUID(), settings: empty)
        await store.load(scope: next, settings: empty)
        resume.continuation.yield()
        await task.value
        XCTAssertEqual(store.scope, next)
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertFalse(store.loading)
    }

    func testWebDownloadAndMisleadingProviderFilename() async throws {
        let client = CloudLibraryClient { request, _ in
            let url = try XCTUnwrap(request.url)
            if url.path.hasSuffix("/requestdl") {
                let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
                XCTAssertEqual(query.first { $0.name == "web_id" }?.value, "9")
                XCTAssertEqual(query.first { $0.name == "file_id" }?.value, "13")
                return try Self.result(request, ["success": true, "data": "https://media.invalid/web.mkv"])
            }
            return try Self.result(request, ["success": true, "data": [[
                "id": 9, "name": "Feature", "status": "completed",
                "files": [["id": 13, "short_name": "Feature", "absolute_path": "/Videos/Film.mkv"]]
            ]]])
        }
        let items = try await client.list(.web, key: "fixture")
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.files.first?.name, "Film.mkv")
        let url = try await client.playbackURL(item: item, fileID: "id:13", key: "fixture")
        XCTAssertEqual(url.lastPathComponent, "web.mkv")
    }

    @MainActor func testNativeCloudLayoutAtSheetAndDesktopWidths() async throws {
        var settings = DebridSettings(cloudLibraryEnabled: true)
        settings.setAPIKey("fixture", for: "premiumize")
        let scope = CloudLibraryScope(profile: UUID(), settings: settings)
        let client = CloudLibraryClient { request, _ in
            try Self.result(request, ["status": "success", "files": [
                ["id": "1", "path": "/Sunday matinee/Opening scene.mov"],
                ["id": "2", "path": "/Sunday matinee/Behind the scenes.mkv"],
                ["id": "3", "path": "/Local screenings/The distant shore.mp4"]
            ]])
        }
        let store = CloudLibraryBrowseStore()
        await store.load(scope: scope, settings: settings, client: client)
        for width in [560, 920] {
            let content = CloudBrowser(scope: scope, settings: settings, isSheet: width == 560, store: store, client: client, close: {})
                .preferredColorScheme(.dark).frame(width: CGFloat(width), height: 460)
            let size = NSSize(width: CGFloat(width), height: 460)
            let host = NSHostingView(rootView: content)
            host.sizingOptions = []
            host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            defer { window.contentView = nil; window.close() }
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(120))
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            XCTAssertEqual(host.bounds.width, size.width)
            XCTAssertEqual(host.bounds.height, size.height)
            XCTAssertFalse(window.isVisible)
            if let folder = ProcessInfo.processInfo.environment["FASTIO_CLOUD_RENDER_DIR"] {
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent("cloud-\(width).png"))
            }
        }
    }
}
