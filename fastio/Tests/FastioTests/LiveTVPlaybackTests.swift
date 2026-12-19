import XCTest
import AVFoundation
@testable import Fastio

@MainActor final class LiveTVPlaybackTests: XCTestCase {
    /// A synthetic video-only HLS broadcast served on loopback. No output
    /// window, user credentials, paid provider or real channel is involved.
    func testTwoTunesAdvanceRealHLSVideoAndStopReleasesThePlayer() async throws {
        let paths = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
        guard let ffmpeg = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw XCTSkip("ffmpeg is required to generate the HLS broadcast fixture.")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let playlist = directory.appendingPathComponent("channel.m3u8")
        let encoder = Process()
        encoder.executableURL = URL(fileURLWithPath: ffmpeg)
        encoder.arguments = ["-v","error","-f","lavfi","-i","testsrc2=s=160x90:r=24","-t","12","-an",
                             "-c:v","libx264","-preset","ultrafast","-g","24","-sc_threshold","0","-f","hls",
                             "-hls_time","1","-hls_list_size","0","-hls_segment_filename",
                             directory.appendingPathComponent("channel-%02d.ts").path, playlist.path]
        try encoder.run()
        encoder.waitUntilExit()
        XCTAssertEqual(encoder.terminationStatus, 0)
        let m3u8 = try String(contentsOf: playlist, encoding: .utf8)
        try m3u8.replacingOccurrences(of: "#EXT-X-ENDLIST", with: "").write(to: playlist, atomically: true, encoding: .utf8)
        let script = #"""
import sys,os
from pathlib import Path
from http.server import ThreadingHTTPServer,SimpleHTTPRequestHandler
os.chdir(sys.argv[1])
class HLS(SimpleHTTPRequestHandler):
    extensions_map={".m3u8":"application/vnd.apple.mpegurl",".ts":"video/mp2t"}
    def log_message(self,*args):pass
server=ThreadingHTTPServer(("127.0.0.1",0),HLS)
Path("port").write_text(str(server.server_port))
server.serve_forever()
"""#
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-I","-c",script,directory.path]
        try server.run()
        defer { if server.isRunning { server.terminate(); server.waitUntilExit() } }
        let portFile = directory.appendingPathComponent("port")
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: portFile.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let port = try String(contentsOf: portFile, encoding: .utf8)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/channel.m3u8"))
        let model = LiveChannelPlayer()
        defer { model.stop() }
        for name in ["First", "Second"] {
            let channel = IPTVChannel(id: name, name: name, group: "Fixture", guideID: name, url: url)
            let previous = model.player
            model.tune(channel)
            XCTAssertNil(previous?.currentItem)
            let player = try XCTUnwrap(model.player)
            player.isMuted = true
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
            ])
            let item = try XCTUnwrap(player.currentItem)
            item.add(output)
            var first: Double?, advanced = false
            for _ in 0..<220 {
                try await Task.sleep(for: .milliseconds(50))
                if model.failed { break }
                let t = player.currentTime()
                guard t.seconds.isFinite, output.hasNewPixelBuffer(forItemTime: t),
                      let pixels = output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil),
                      CVPixelBufferGetWidth(pixels) == 160 else { continue }
                if let first, t.seconds - first >= 0.5 { advanced = true; break }
                if first == nil { first = t.seconds }
            }
            XCTAssertTrue(advanced, "\(name) did not deliver advancing live video frames")
            XCTAssertFalse(model.failed)
        }
        model.stop()
        XCTAssertNil(model.player)
        XCTAssertNil(model.channel)
    }
}
