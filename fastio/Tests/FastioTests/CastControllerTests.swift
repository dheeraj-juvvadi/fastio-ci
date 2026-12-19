import XCTest
@testable import Fastio

@MainActor final class CastControllerTests: XCTestCase {
    private func media(_ raw: String = "https://media.invalid/test.mp4") throws -> CastMedia {
        try XCTUnwrap(CastMedia(stream: Stream(url: raw), title: "Fixture film", start: 12.5))
    }

    func testOnlyTransferableDirectStreamsCanBeOffered() throws {
        for address in ["file:///tmp/test.mp4", "https://user:password@media.invalid/video",
                        "http://localhost/test", "http://127.0.0.1:11470/token", "http://[::1]/video"] {
            XCTAssertNil(CastMedia(stream: Stream(url: address), title: "Test", start: 0), address)
        }
        var hints = BehaviorHints()
        hints.proxyHeaders = .init(request: ["Authorization": "Bearer fixture"])
        XCTAssertNil(CastMedia(stream: Stream(url: "https://media.invalid/video", behaviorHints: hints), title: "Test", start: 0))
        XCTAssertNil(CastMedia(stream: Stream(infoHash: "local torrent"), title: "Test", start: 0))
        XCTAssertEqual(try media().start, 12.5)
    }

    // Real loopback HTTP requests to a stateful mock Stremio service/receiver.
    // No Bonjour discovery, multicast traffic, external media fetch or real TV.
    func testLoopbackDiscoveryAndReceiverCommandsWithProfileOwnership() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = #"""
import json,sys
from pathlib import Path
from http.server import HTTPServer,BaseHTTPRequestHandler
folder=Path(sys.argv[1])
state={"source":None,"state":5,"time":0,"length":120000,"paused":False}
class Receiver(BaseHTTPRequestHandler):
    def log_message(self,*_): pass
    def reply(self,value,code=200):
        body=json.dumps(value).encode()
        self.send_response(code)
        self.send_header("Content-Type","application/json")
        self.send_header("Content-Length",str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        if self.path!="/casting/": return self.reply({},404)
        if (folder/"offline").exists(): return self.reply({},503)
        if (folder/"empty").exists(): return self.reply([])
        self.reply([{"id":"Kitchen TV","type":"chromecast","name":"Kitchen"},
                    {"id":"vlc","type":"external","name":"VLC"},
                    {"id":"../settings","type":"chromecast","name":"Bad device"}])
    def do_POST(self):
        if self.path!="/casting/Kitchen%20TV/player": return self.reply({},404)
        command=json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        with (folder/"events").open("a") as log: print(json.dumps(command),file=log)
        if (folder/"other").exists(): state.update(source="https://media.invalid/another.mp4",state=3)
        if "source" in command:
            state.update(source=command["source"],state=3 if command["source"] else 5,paused=False,time=command.get("time",0))
        elif "paused" in command: state.update(paused=command["paused"],state=4 if command["paused"] else 3)
        elif "time" in command: state.update(time=command["time"])
        elif state["state"]==3: state["time"]+=500
        self.reply(state)
httpd=HTTPServer(("127.0.0.1",0),Receiver)
(folder/"port").write_text(str(httpd.server_port))
httpd.serve_forever()
"""#
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", "-u", "-c", script, folder.path]
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        let portURL = folder.appendingPathComponent("port")
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: portURL.path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let port = try XCTUnwrap(UInt16(try String(contentsOf: portURL, encoding: .utf8)))
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        let http = URLSession(configuration: config)
        defer { http.invalidateAndCancel() }
        var profile = UUID()
        var account = "first-account"
        let cast = CastController(bridge: StremioCastBridge(loopbackPort: port, session: http), profile: { profile },
                                  account: { account })
        defer { cast.detach() }
        var handoffs = 0
        cast.prepare(try media()) { handoffs += 1 }
        let offline = folder.appendingPathComponent("offline")
        try Data().write(to: offline)
        await cast.refreshDevices()
        XCTAssertTrue(cast.receivers.isEmpty)
        XCTAssertNotNil(cast.message)
        try FileManager.default.removeItem(at: offline)
        let empty = folder.appendingPathComponent("empty")
        try Data().write(to: empty)
        await cast.refreshDevices()
        XCTAssertTrue(cast.receivers.isEmpty)
        XCTAssertTrue(cast.message?.contains("No Chromecasts") == true)
        try FileManager.default.removeItem(at: empty)
        await cast.refreshDevices()
        XCTAssertEqual(cast.receivers.map(\.name), ["Kitchen"])
        XCTAssertNil(cast.message)
        let receiver = try XCTUnwrap(cast.receivers.first)
        await cast.start(receiver)
        XCTAssertEqual(cast.active, receiver)
        XCTAssertTrue(cast.waitingForPlayback)
        XCTAssertEqual(handoffs, 0)
        await cast.refreshStatus()
        XCTAssertFalse(cast.waitingForPlayback)
        XCTAssertEqual(handoffs, 1)
        await cast.control(.pause)
        XCTAssertEqual(cast.remote.state, 4)
        await cast.control(.seek(30))
        XCTAssertEqual(cast.remote.state, 4)
        XCTAssertNotNil(cast.message)
        await cast.control(.play)
        XCTAssertTrue(cast.remote.playing)
        await cast.control(.seek(30))
        XCTAssertEqual(cast.remote.seconds, 30.5, accuracy: 0.01)
        await cast.control(.stop)
        XCTAssertNil(cast.active)
        func commands() throws -> [[String: Any]] {
            try String(contentsOf: folder.appendingPathComponent("events"), encoding: .utf8)
                .split(separator: "\n").map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        }
        var events = try commands()
        XCTAssertEqual(events.first?["time"] as? Int, 12500)
        XCTAssertEqual(events.filter { $0["time"] as? Int == 30000 }.count, 1)
        XCTAssertTrue(events.last?["source"] is NSNull)
        await cast.start(receiver)
        let other = folder.appendingPathComponent("other")
        try Data().write(to: other)
        await cast.control(.stop)
        XCTAssertNil(cast.active)
        XCTAssertFalse(try commands().last?["source"] is NSNull)
        events = try commands()
        profile = UUID()
        await cast.control(.pause)
        XCTAssertNil(cast.pending)
        XCTAssertEqual(try commands().count, events.count)
        cast.prepare(try media())
        account = "second-account"
        cast.profileChanged()
        XCTAssertNil(cast.pending)
        XCTAssertNil(cast.active)
    }
}
