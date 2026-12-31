import CMPV
import Foundation
import Testing
@testable import Fastio

struct EmbeddedMPVStartupTests {
    private let proxy = "http://127.0.0.1:43817/stream"
    private let remux = EmbeddedPlaybackMemory(sizeBytes: 107_000_000_000, durationSeconds: 10_606.944)

    @Test func onlyOwnedProxyKeepsPauseUnderViewerControl() throws {
        let load = EmbeddedMPV.playbackLoad(url: proxy, start: 0, proxyMemory: remux,
                                            supplyBps: 1_000_000)
        #expect(load.proxy)
        #expect(load.command.count == 5)
        let options = try #require(load.command.last)
        #expect(options.contains(#"stream-lavf-o="reconnect=0,reconnect_streamed=0,max_redirects=0""#))
        #expect(options.contains("keep-open-pause=no"))
        #expect(options.contains("demuxer-max-bytes=32MiB"))
        #expect(!options.contains("cache-pause-initial"))
        #expect(!options.contains("start="))
        #expect(!options.contains("demuxer="))
        #expect(!options.contains("index="))
        #expect(!options.contains("probe-"))

        for url in [proxy, proxy + "?signed=1", "http://localhost:43817/stream",
                    "https://media.invalid/movie.mkv", "file:///movie.mp4"] {
            let direct = EmbeddedMPV.playbackLoad(url: url, start: 1.25, proxyMemory: url == proxy ? nil : remux,
                                                  supplyBps: nil)
            #expect(!direct.proxy)
            #expect(direct.command == ["loadfile", url, "replace", "-1", "start=1.250"])
        }
    }

    // A 187-byte Matroska segment. SeekHead points past a PCM cluster
    // to the chapter named "One". Only the media bytes are substituted,
    // leaving the real nested loadfile option parser and demuxer in use.
    private let fixture = "hex://"
        + "1a45dfa3a34286810142f7810142f2810442f381084282886d6174726f736b614287810442858102"
        + "18538067408d114d9b748e4dbb8b53ab841043a77053ac8175"
        + "1549a9669c2ad7b1830f4240448984447a00004d80845465737457418454657374"
        + "1654ae6baaaea8d7810173c58101838102868d415f50434d2f494e542f4c4954e18db58445fa00009f810162648110"
        + "1f43b6758de78100a3888100008000000000"
        + "1043a7709345b990b68e73c48101918100808585834f6e65"

    @Test func libmpvReadsTailChapterAndRestoresOptionsOnReplacement() throws {
        let handle = try #require(mpv_create())
        defer { mpv_terminate_destroy(handle) }
        for (name, value) in [("config", "no"), ("load-scripts", "no"), ("terminal", "no"),
                              ("vo", "null"), ("ao", "null"), ("pause", "yes"), ("keep-open", "yes")] {
            try #require(mpv_set_option_string(handle, name, value) >= 0)
        }
        try #require(mpv_initialize(handle) >= 0)
        func read(_ name: String) -> String? {
            guard let pointer = mpv_get_property_string(handle, name) else { return nil }
            defer { mpv_free(pointer) }
            return String(cString: pointer)
        }
        let lavf = read("options/stream-lavf-o")
        let keepPause = read("options/keep-open-pause")
        var owned = EmbeddedMPV.playbackLoad(url: proxy, start: 0, proxyMemory: remux,
                                             supplyBps: nil).command
        owned[1] = fixture
        try load(owned, on: handle)
        #expect(read("chapter-list/0/title") == "One")
        #expect(read("options/keep-open-pause") == "no")
        #expect(read("options/stream-lavf-o") == "reconnect=0,reconnect_streamed=0,max_redirects=0")
        try load(["loadfile", fixture, "replace"], on: handle)
        #expect(read("options/stream-lavf-o") == lavf)
        #expect(read("options/keep-open-pause") == keepPause)
    }

    private enum Failure: Error { case noFileLoaded }

    private func load(_ arguments: [String], on handle: OpaquePointer) throws {
        try #require(EmbeddedMPV.runCommand(handle, arguments) >= 0)
        let deadline = ContinuousClock.now + .seconds(3)
        var started = false
        while ContinuousClock.now < deadline {
            guard let event = mpv_wait_event(handle, 0.05)?.pointee else { break }
            switch event.event_id {
            case MPV_EVENT_START_FILE: started = true
            case MPV_EVENT_FILE_LOADED where started: return
            case MPV_EVENT_END_FILE where started, MPV_EVENT_SHUTDOWN: throw Failure.noFileLoaded
            default: break
            }
        }
        throw Failure.noFileLoaded
    }
}
