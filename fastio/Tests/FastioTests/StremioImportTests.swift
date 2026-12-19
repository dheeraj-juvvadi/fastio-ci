import Foundation
import XCTest
@testable import Fastio

@MainActor final class StremioImportTests: XCTestCase {
    private let profile = UUID()
    private static func date(_ date: String) -> Date { StremioRecord.date(date)! }

    private actor MockAccount {
        var seen: [URLRequest] = []
        var pending = false
        var failData = false
        var pauseAtData = false
        private var gate: CheckedContinuation<Void, Never>?
        func set(pending: Bool = false, failData: Bool = false, pauseAtData: Bool = false) {
            self.pending = pending; self.failData = failData; self.pauseAtData = pauseAtData
        }
        func blocked() -> Bool { gate != nil }
        func resume() { gate?.resume(); gate = nil }

        func respond(_ request: URLRequest) async throws -> (Data, Int) {
            seen.append(request)
            let path = request.url!.path
            func body(_ result: Any) throws -> (Data, Int) {
                (try JSONSerialization.data(withJSONObject: ["result": result]), 200)
            }
            switch path {
            case "/api/v2/create": return try body(["code":"ABCD","link":"https://link.stremio.com/ABCD"])
            case "/api/v2/read":
                if pending { return (Data(#"{"error":{"code":1,"message":"pending"}}"#.utf8), 200) }
                return try body(["authKey":"public-test-fixture"])
            case "/api/datastoreGet":
                if pauseAtData { await withCheckedContinuation { gate = $0 } }
                if failData { return (Data(), 503) }
                func row(_ id: String, _ type: String = "movie", _ title: String = "Fixture",
                         removed: Bool = false, temp: Bool = false,
                         date: String = "2026-11-01T10:00:00.123Z", state: [String: Any] = [:]) -> [String: Any] {
                    ["_id": id, "type": type, "name": title, "removed": removed, "temp": temp,
                     "_mtime": date, "_ctime": "2025-10-01T00:00:00Z", "state": state]
                }
                return try body([row("tt001", state: ["timesWatched":1, "timeOffset":0]),
                    row("tt002", temp: true, state: ["timeOffset":62500, "duration":800000]),
                    row("tt003", "series", "Series", state: ["video_id":"opaque-four",
                        "timeOffset":300500, "duration":1450000, "timesWatched":3,
                        "watched":"opaque-three:3:eJxjBQAABgAG"]),
                    row("gone"), row("gone", removed:true, date:"2026-11-02T00:00:00Z"),
                    row("other", "other"), ["bad":"record"]])
            case "/meta/series/tt003.json":
                let video: [[String:Any]] = [
                    ["id":"opaque-four","season":1,"episode":4],["id":"opaque-one","season":1,"episode":1],
                    ["id":"opaque-three","season":1,"episode":3],["id":"opaque-two","season":1,"episode":2]]
                return (try JSONSerialization.data(withJSONObject:["meta":["id":"tt003","type":"series","name":"Series","videos":video]]),200)
            default: throw URLError(.unsupportedURL)
            }
        }
    }

    func testOfficialReadCallsImportWatchedBitsAndProgressWithoutChangingLocalNewerHistory() async throws {
        let mock = MockAccount()
        let owner = StremioImportOwner(id: profile, generation: 1)
        let history = WatchHistory(startsTracking: false)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        history.fileURL = dir.appendingPathComponent("history.json")
        history.mergeRemote([.init(id:"tt002",itemID:"tt002",mediaType:"movie",title:"Local",positionSeconds:85,
            durationSeconds:800,updatedAt:Self.date("2026-11-04T00:00:00Z"))])
        var members = Set<String>()
        var last: StremioLibraryImport?
        let importer = StremioImportSession(client: .init(send: { try await mock.respond($0) }),
            owner: { owner }, localVideos: { _ in [] }, apply: { snapshot, id in
                XCTAssertEqual(id, owner.id)
                last = snapshot
                let count = snapshot.library.filter { members.insert($0.displayKey).inserted }.count
                return (count,history.mergeRemote(snapshot.progress))
            })
        await importer.begin()
        await importer.importLibrary()
        XCTAssertEqual(members, ["movie:tt001","series:tt003"])
        XCTAssertEqual(last?.unmappedSeries,0)
        XCTAssertEqual(last?.skipped,2)
        XCTAssertEqual(history.entry(itemID:"tt002")?.positionSeconds,85)
        XCTAssertEqual(history.entry(itemID:"tt001")?.watched,true)
        XCTAssertEqual(history.entry(itemID:"tt003",season:1,episode:4)?.positionSeconds,300.5)
        XCTAssertEqual(history.entry(itemID:"tt003",season:1,episode:4)?.sourceVideoID,"opaque-four")
        XCTAssertEqual(history.entry(itemID:"tt003",season:1,episode:1)?.watched,true)
        XCTAssertEqual(history.entry(itemID:"tt003",season:1,episode:3)?.watched,true)
        XCTAssertNil(history.entry(itemID:"tt003",season:1,episode:2))
        PersistenceWriter.shared.perform {}
        history.replaceEntries(try XCTUnwrap(WatchHistory.read(from: history.fileURL)))
        await importer.begin()
        await importer.importLibrary()
        XCTAssertTrue(importer.message?.hasPrefix("0 saved titles added · 0 history entries updated.") == true)
        let calls = await mock.seen
        for request in calls {
            if request.url?.path == "/api/datastoreGet" {
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.url?.host, "api.strem.io")
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody!) as? [String:Any])
                XCTAssertEqual(body["collection"] as? String,"libraryItem")
                XCTAssertEqual(body["authKey"] as? String,"public-test-fixture")
                XCTAssertEqual(body["ids"] as? [String],[])
                XCTAssertEqual(body["all"] as? Bool,true)
            } else {
                XCTAssertEqual(request.httpMethod,"GET")
                XCTAssertNil(request.httpBody)
                XCTAssertNil(request.value(forHTTPHeaderField:"Authorization"))
            }
        }
    }

    func testUnapprovedAndFailedImportsCanRetryWithoutAnotherSignIn() async {
        let mock = MockAccount()
        let owner = StremioImportOwner(id: profile, generation: 2)
        var applied = 0
        let importer = StremioImportSession(client:.init(send:{ try await mock.respond($0) }),
            owner:{ owner }, localVideos:{ _ in [] }, apply:{ _,_ in applied += 1; return (0,0) })
        await importer.begin()
        await mock.set(pending:true)
        await importer.importLibrary()
        XCTAssertEqual(applied, 0); XCTAssertNotNil(importer.pairing)
        await mock.set(failData:true)
        await importer.importLibrary()
        XCTAssertEqual(applied, 0); XCTAssertNotNil(importer.pairing)
        await mock.set()
        await importer.importLibrary()
        XCTAssertEqual(applied, 1); XCTAssertNil(importer.pairing)
        let calls = await mock.seen
        XCTAssertEqual(calls.filter { $0.url?.path == "/api/v2/read" }.count, 2)
    }

    func testSwitchingAwayAndBackWhileLoadingDiscardsStaleSnapshot() async {
        let mock = MockAccount()
        var owner = StremioImportOwner(id: profile, generation: 1)
        var applied = false
        let importer = StremioImportSession(client:.init(send:{ try await mock.respond($0) }),
            owner:{ owner }, localVideos:{ _ in [] }, apply:{ _,_ in applied = true; return (0,0) })
        await importer.begin()
        await mock.set(pauseAtData:true)
        let response = Task { await importer.importLibrary() }
        while !(await mock.blocked()) { await Task.yield() }
        owner = .init(id: profile, generation: 3)
        await mock.resume()
        await response.value
        XCTAssertFalse(applied)
        XCTAssertNil(importer.pairing)
        XCTAssertTrue(importer.message?.contains("profile changed")==true)
    }

    func testLoopbackHTTPImportsIntoTemporaryProfileAndRejectsRedirectedAuth() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ready = directory.appendingPathComponent("port")
        let calls = directory.appendingPathComponent("calls")
        let service = Process()
        service.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        service.environment = ["HOME":directory.path, "TMPDIR":directory.path, "PATH":"/usr/bin:/bin"]
        service.arguments = ["-c", #"""
import http.server, json, pathlib, sys
port_file, log = map(pathlib.Path, sys.argv[1:])
class API(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_GET(self):
        if self.path == '/api/v2/create?type=Create':
            self.reply({'code':'CODE','link':'https://link.stremio.com/CODE'})
        elif self.path == '/api/v2/read?type=Read&code=CODE':
            self.reply({'authKey':'local-fixture'})
        else: self.send_error(404)
    def do_POST(self):
        with log.open('a') as f: f.write(self.path+'\n')
        body=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        if self.path != '/api/datastoreGet' or body != {'all':True,'ids':[],'authKey':'local-fixture','collection':'libraryItem'}:
            self.send_error(400)
        elif len(log.read_text().splitlines()) == 1:
            self.reply([{'_id':'tt900','name':'Virtual movie','type':'movie','removed':False,'temp':False,
              '_mtime':'2026-10-01T00:00:00Z','state':{'timeOffset':240000,'duration':5400000}}])
        else:
            self.send_response(307); self.send_header('Location','/forbidden'); self.end_headers()
    def reply(self,result):
        data=json.dumps({'result':result}).encode()
        self.send_response(200);self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data)
server=http.server.HTTPServer(('127.0.0.1',0),API)
port_file.write_text(str(server.server_port))
server.serve_forever()
"""#, ready.path, calls.path]
        try service.run()
        defer { service.terminate(); service.waitUntilExit() }
        let deadline = Date().addingTimeInterval(4)
        while !FileManager.default.fileExists(atPath: ready.path), service.isRunning, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let port = try XCTUnwrap(Int(try String(contentsOf: ready, encoding: .utf8)))
        let client = StremioImportClient { original in
            var local = original
            var url = URLComponents(url: original.url!, resolvingAgainstBaseURL: false)!
            url.scheme = "http"; url.host = "127.0.0.1"; url.port = port
            local.url = url.url
            return try await PrivateWriteRequest.send(local)
        }
        let history = WatchHistory(startsTracking: false)
        history.fileURL = directory.appendingPathComponent("history.json")
        let owner = StremioImportOwner(id: profile, generation: 1)
        let importer = StremioImportSession(client: client, owner: { owner }, localVideos: { _ in [] },
            apply: { snapshot, _ in (snapshot.library.count, history.mergeRemote(snapshot.progress)) })
        await importer.begin(); await importer.importLibrary()
        XCTAssertEqual(history.entry(itemID: "tt900")?.positionSeconds, 240)
        do { _ = try await client.library("local-fixture"); XCTFail("Credentialed redirect was followed") }
        catch { XCTAssertTrue(error is StremioImportError) }
        XCTAssertEqual(try String(contentsOf: calls, encoding: .utf8).split(separator: "\n"), ["/api/datastoreGet","/api/datastoreGet"])
    }

    func testAnchorRebasesWhenSpecialsAreInsertedAndMissingOrCorruptBitsAreNeverGuessed() {
        let episodes = [Video(id:"special",season:0,episode:1),Video(id:"first",season:1,episode:1),
                        Video(id:"second",season:1,episode:2),Video(id:"third",season:1,episode:3)]
        XCTAssertEqual(StremioLibraryImport.watchedIDs("third:3:eJxjBQAABgAG",videos:episodes),["first","third"])
        XCTAssertNil(StremioLibraryImport.watchedIDs("unknown:3:eJxjBQAABgAG",videos:episodes))
        XCTAssertNil(StremioLibraryImport.watchedIDs("third:3:AA==",videos:episodes))
    }
}
