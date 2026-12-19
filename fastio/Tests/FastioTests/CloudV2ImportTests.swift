import XCTest
@testable import Fastio

final class CloudV2ImportTests: XCTestCase {
    private static let sampleBTIH = String(repeating: "ab", count: 20)
    private static let magnet = "magnet:?xt=urn:btih:\(sampleBTIH)&dn=Harbour%202023"
    private static let torrent = Data(("d4:infod6:lengthi2e4:name2:Hi12:piece lengthi16384e6:pieces20:" +
                                        String(repeating: "z", count: 20) + "ee").utf8)
    private static let nzb = Data("""
    <?xml version="1.0" encoding="UTF-8"?>
    <nzb xmlns="http://www.newzbin.com/DTD/2003/nzb"><file subject="Harbour"><segments>
    <segment bytes="42" number="1">article@example.invalid</segment>
    </segments></file></nzb>
    """.utf8)

    func testMagnetsMultilineReviewAndDeduplicationDoNotRevealQueries() throws {
        var batch = CloudImportBatch()
        batch.add(text: """
        \(Self.magnet)
        magnet:?xt=urn:btih:\(Self.sampleBTIH.uppercased())&dn=Duplicate
        https://files.example/pack.nzb?title=private
        https://files.example/movie.mp4?title=private
        mailto:person@example.invalid
        """)
        XCTAssertEqual(batch.entries.map(\.label), ["Magnet", "NZB link", "Web download"])
        XCTAssertEqual(batch.entries.map(\.title), ["Harbour 2023", "files.example", "files.example"])
        XCTAssertEqual(batch.entries.map(\.previewTitle), ["Harbour 2023", "files.example · pack.nzb", "files.example · movie.mp4"])
        XCTAssertTrue(batch.issues.contains(.duplicate))
        XCTAssertTrue(batch.issues.contains(.invalid))
        XCTAssertFalse(batch.entries.contains { $0.id.contains("private") || $0.title.contains("private") })
        let first = try XCTUnwrap(batch.entries.first)
        batch.remove(first.id)
        XCTAssertEqual(batch.entries.count, 2)
        XCTAssertNoThrow(try CloudImport.parse("magnet:?xt=urn:btih:" + String(repeating: "A2", count: 16)))
        XCTAssertNoThrow(try CloudImport.parse("magnet:?xt=urn:btmh:1220" + String(repeating: "cd", count: 32)))
    }

    func testRejectsPathsAmbiguousHashesSecretsAndPrivateOrUnsupportedLinks() {
        let denied = ["", "magnet:?dn=title", "magnet:?xt=urn:btih:abc",
                      "magnet:?xt=urn:btih:" + String(repeating: "x", count: 40),
                      Self.magnet + "&xt=urn:btih:" + String(repeating: "a", count: 40),
                      "file:///tmp/item.nzb", "/tmp/item.torrent", "http://localhost/a", "http://127.0.0.1/a",
                      "http://[::1]/a", "http://10.0.0.1/file", "https://service.local/file",
                      "https://name:password@files.example/a", "https://files.example/a?api_key=hidden",
                      "https://files.example/a?ToKeN=hidden", "https://files.example/a#private",
                      "https://files.example:999/a", "https://files.example/unsafe%0d%0aHeader",
                      "https://files.example/a.torrent", "ftp://files.example/a", "javascript:alert(1)"]
        for value in denied { XCTAssertThrowsError(try CloudImport.parse(value)) }
    }

    func testInMemoryFileValidationRejectsArbitraryBytesAndMalformedStructures() throws {
        let torrent = try CloudImport.file(named: "Folder/Feature.TORRENT", data: Self.torrent)
        let nzb = try CloudImport.file(named: "Season.nzb", data: Self.nzb)
        XCTAssertEqual(torrent.title, "Feature.TORRENT")
        XCTAssertEqual(torrent.byteCount, Self.torrent.count)
        XCTAssertEqual(nzb.label, "NZB file")
        XCTAssertThrowsError(try CloudImport.file(named: "Not.torrent", data: Self.nzb))
        XCTAssertThrowsError(try CloudImport.file(named: "Not.nzb", data: Self.torrent))
        XCTAssertThrowsError(try CloudImport.file(named: "Not.exe", data: Self.torrent))
        XCTAssertThrowsError(try CloudImport.file(named: "Empty.nzb", data: Data()))
        XCTAssertThrowsError(try CloudImport.file(named: "Truncated.torrent", data: Self.torrent.dropLast()))
        XCTAssertThrowsError(try CloudImport.file(named: "Trailing.torrent", data: Self.torrent + Data("x".utf8)))
        XCTAssertThrowsError(try CloudImport.file(named: "Bad.torrent", data: Data("d4:infod999999999:xe".utf8)))
        XCTAssertThrowsError(try CloudImport.file(named: "Bad.nzb", data: Data("<nzb><segment/></nzb>".utf8)))
        XCTAssertThrowsError(try CloudImport.file(named: "Too large.nzb", data: Data(count: CloudImport.maxBytes + 1)))
        let entity = #"<!DOCTYPE nzb [<!ENTITY local "article">]><nzb><file><segments><segment>&local;</segment></segments></file></nzb>"#
        XCTAssertThrowsError(try CloudImport.file(named: "Bad.nzb", data: Data(entity.utf8)))
        var batch = CloudImportBatch()
        batch.add(torrent)
        batch.add(nzb)
        batch.add(torrent)
        XCTAssertEqual(batch.bytes, Self.torrent.count + Self.nzb.count)
        batch.remove(nzb.id)
        XCTAssertEqual(batch.bytes, Self.torrent.count)
        XCTAssertEqual(batch.issues, [.duplicate])
    }

    func testReviewLimitsRejectExcessLinesAndAnyAdditionalEntries() throws {
        let lines = (0...CloudImport.maxEntries).map { "https://files.example/\($0)" }
        var batch = CloudImportBatch()
        batch.add(text: lines.joined(separator: "\n"))
        XCTAssertEqual(batch.issues, [.tooMany])
        XCTAssertTrue(batch.entries.isEmpty)
        for line in lines { batch.add(try CloudImport.parse(line)) }
        XCTAssertEqual(batch.entries.count, CloudImport.maxEntries)
        XCTAssertEqual(batch.issues, [.tooMany])
    }

    func testOnlyVerifiedMultipartOrFormRequestsReachInjectedTransport() async throws {
        let recorder = CloudV2Requests()
        let client = CloudLibraryClient { request, kind in
            await recorder.append(request)
            XCTAssertEqual(kind, .torboxCreateTorrentUncached)
            XCTAssertEqual(request.url?.scheme, "https")
            XCTAssertEqual(request.url?.host, "api.torbox.app")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            XCTAssertNil(request.url?.query)
            return try CloudV2Fixtures.response(request)
        }
        let cases: [(CloudImport, String, String)] = [
            (try .parse(Self.magnet), "torrents/createtorrent", "name=\"magnet\""),
            (try .file(named: "User name.torrent", data: Self.torrent), "torrents/createtorrent", "filename=\"download.torrent\""),
            (try .file(named: "Secret name.nzb", data: Self.nzb), "usenet/createusenetdownload", "filename=\"download.nzb\""),
            (try .parse("https://files.example/a.nzb"), "usenet/createusenetdownload", "name=\"link\""),
            (try .parse("https://files.example/a+b?x=1&y=2"), "webdl/createwebdownload", "link=https%3A%2F%2Ffiles.example%2Fa%2Bb%3Fx%3D1%26y%3D2&as_queued=true")
        ]
        for (candidate, _, _) in cases {
            try await client.add(candidate, queued: true, key: "fixture")
        }
        let requests = await recorder.values
        XCTAssertEqual(requests.count, cases.count)
        for (request, entry) in zip(requests, cases) {
            XCTAssertEqual(request.url?.path, "/v1/api/" + entry.1)
            let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
            XCTAssertTrue(body.contains(entry.2))
            XCTAssertFalse(body.contains("User name"))
            XCTAssertFalse(body.contains("Secret name"))
            XCTAssertFalse(body.contains("fixture"))
            let type = try XCTUnwrap(request.value(forHTTPHeaderField: "Content-Type"))
            if entry.1.contains("webdl") {
                XCTAssertEqual(type, "application/x-www-form-urlencoded")
                XCTAssertEqual(body, entry.2)
            } else {
                XCTAssertTrue(type.hasPrefix("multipart/form-data; boundary="))
                XCTAssertTrue(body.contains("name=\"as_queued\"\r\n\r\ntrue"))
                XCTAssertTrue(body.hasSuffix("--\r\n"))
            }
        }
    }

    func testEmptyKeyAndCancelledSubmissionCannotWrite() async throws {
        let recorder = CloudV2Requests()
        let client = CloudLibraryClient { request, _ in
            await recorder.append(request)
            return try CloudV2Fixtures.response(request)
        }
        let candidate = try CloudImport.parse(Self.magnet)
        do {
            try await client.add(candidate, queued: false, key: "")
            XCTFail("Missing key must stop a submission.")
        } catch { XCTAssertEqual(error as? CloudRequestError, .denied) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await client.add(candidate, queued: false, key: "fixture")
        }
        do { try await task.value; XCTFail("Cancelled submission must stop.") }
        catch { XCTAssertTrue(error is CancellationError) }
        let requests = await recorder.values
        XCTAssertTrue(requests.isEmpty)
    }
}
