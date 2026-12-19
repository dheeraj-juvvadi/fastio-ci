import AppKit
import SwiftUI

// Snapshot-only helpers. Nothing here runs unless `--fastio-snapshots` is
// passed (SnapshotHarness), and nothing here changes production behaviour.

// MARK: - Live TV failure states

/// Live TV failure states through the real store load path, with no network,
/// credentials or Keychain. Every request is answered in-process:
/// - `.lineup`: the playlist request fails, so the store shows its lineup error.
/// - `.guide`: the fixture lineup is served as an M3U playlist, then the
///   XMLTV guide request fails, so the store shows its guide error.
/// The source document lives in a temporary file that is never written again
/// (snapshot windows drop all input), and the clock is the fixture's 21:12.
enum SnapshotLiveTVFailure {
    enum Kind { case lineup, guide }

    nonisolated static let host = "livetv.preview.invalid"

    @MainActor static func root(_ kind: Kind) throws -> AnyView {
        let profile = LiveTVPreviewFixture.profile
        let source = IPTVSource(id: LiveTVPreviewFixture.source.id, name: LiveTVPreviewFixture.source.name,
                                kind: .playlist)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastio-livetv-failure-\(UUID().uuidString).json")
        try JSONEncoder().encode(IPTVSourceList(sources: [source], selected: source.id))
            .write(to: file, options: .atomic)
        let connection = IPTVConnection(
            address: "https://\(host)/\(kind == .lineup ? "unreachable" : "lineup").m3u",
            guide: kind == .guide ? "https://\(host)/guide.xml" : "")
        let secret = String(decoding: try JSONEncoder().encode(connection), as: UTF8.self)
        SnapshotLiveTVProtocol.playlist = playlist()
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [SnapshotLiveTVProtocol.self]
        transport.urlCache = nil
        transport.httpCookieStorage = nil
        transport.urlCredentialStorage = nil
        let store = IPTVStore(profile: profile, file: file,
                              client: IPTVProvider(session: URLSession(configuration: transport)),
                              currentProfile: { profile }, read: { _ in secret },
                              write: { _, _ in throw IPTVError.storage }, erase: { _ in })
        return AnyView(SnapshotLiveTVFailureRoot(store: store))
    }

    /// The fixture lineup as an M3U playlist: same names, groups and guide IDs.
    @MainActor static func playlist() -> String {
        var lines = ["#EXTM3U"]
        for channel in LiveTVPreviewFixture.channels {
            lines.append("#EXTINF:-1 tvg-id=\"\(channel.guideID)\" group-title=\"\(channel.group)\",\(channel.name)")
            lines.append(channel.url.absoluteString)
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

private struct SnapshotLiveTVFailureRoot: View {
    let store: IPTVStore

    var body: some View {
        // The page's own load task is skipped while snapshotting; start it here.
        ProfileLiveTV(profile: store.profile, active: true, store: store, playback: LiveChannelPlayer(),
                      filters: LiveTVFilters(), clock: LiveTVGuideClock(fixed: LiveTVPreviewFixture.now))
            .task { await store.load(force: true) }
    }
}

/// Serves only `/lineup.m3u` on the fixture host; every other request fails
/// as an unreachable host. Never forwards anything off the machine.
private final class SnapshotLiveTVProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var playlist = ""

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, url.host == SnapshotLiveTVFailure.host, url.path == "/lineup.m3u",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Content-Type": "audio/x-mpegurl"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.playlist.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

// MARK: - Capture coverage

extension SnapshotHarness {
    /// `cacheDisplay` silently leaves out layers it cannot draw. Every capture
    /// root paints Theme.canvas, so fully transparent pixels mean part of the
    /// frame was not captured. Such a capture is reported as incomplete.
    enum Coverage {
        /// Above this fraction of transparent pixels a capture is incomplete.
        static let tolerance = 0.005

        static func percent(_ fraction: Double) -> String { String(format: "%.1f%%", fraction * 100) }

        static func transparentFraction(_ bitmap: NSBitmapImageRep) -> Double {
            guard let data = bitmap.bitmapData, bitmap.samplesPerPixel == 4, bitmap.bitsPerSample == 8,
                  !bitmap.isPlanar else { return 1 }
            return transparentFraction(bytes: UnsafePointer(data), width: bitmap.pixelsWide, height: bitmap.pixelsHigh,
                                       bytesPerRow: bitmap.bytesPerRow,
                                       alphaOffset: bitmap.bitmapFormat.contains(.alphaFirst) ? 0 : 3)
        }

        /// Samples every `stride`-th pixel of 4-byte pixels; alpha below 8 counts as transparent.
        static func transparentFraction(bytes: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int,
                                        alphaOffset: Int, stride: Int = 2) -> Double {
            var sampled = 0, clear = 0
            for y in Swift.stride(from: 0, to: height, by: stride) {
                let row = bytes + y * bytesPerRow
                for x in Swift.stride(from: 0, to: width, by: stride) {
                    sampled += 1
                    if row[x * 4 + alphaOffset] < 8 { clear += 1 }
                }
            }
            return sampled == 0 ? 1 : Double(clear) / Double(sampled)
        }

        /// Counts of AppKit view classes under the capture root.
        @MainActor static func viewClasses(_ root: NSView) -> String {
            var counts: [String: Int] = [:]
            var queue = [root]
            while let view = queue.popLast() {
                counts[String(describing: type(of: view)), default: 0] += 1
                queue += view.subviews
            }
            return counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
                .prefix(30).map { "\($0.key)×\($0.value)" }.joined(separator: ", ")
        }

        /// Opt-in (FASTIO_SNAPSHOT_LAYERS=1): layer classes and the layer tree,
        /// to find which layer type the capture could not draw.
        @MainActor static func layerReport(_ root: NSView) -> String {
            var counts: [String: Int] = [:]
            var lines: [String] = []
            func visit(_ layer: CALayer, depth: Int) {
                let kind = String(describing: type(of: layer))
                counts[kind, default: 0] += 1
                if lines.count < 6_000 {
                    let frame = layer.frame.integral
                    lines.append(String(repeating: " ", count: min(depth, 40)) + kind
                        + " \(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))"
                        + " opacity=\(layer.opacity) hidden=\(layer.isHidden)"
                        + " filters=\(layer.filters?.count ?? 0) bgFilters=\(layer.backgroundFilters?.count ?? 0)"
                        + " mask=\(layer.mask != nil) contents=\(layer.contents != nil)")
                }
                layer.sublayers?.forEach { visit($0, depth: depth + 1) }
            }
            if let layer = root.layer { visit(layer, depth: 0) }
            let summary = counts.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
            return (["# layer classes"] + summary + ["", "# views", viewClasses(root), "", "# tree"] + lines)
                .joined(separator: "\n") + "\n"
        }
    }
}
