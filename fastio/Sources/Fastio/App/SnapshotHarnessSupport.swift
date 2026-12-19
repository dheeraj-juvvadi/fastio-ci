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

        /// An entirely opaque Settings canvas can still be empty if the
        /// workspace collapses into its header. Ignore the rail and chrome.
        static func containsSettingsBody(_ bitmap: NSBitmapImageRep) -> Bool {
            guard let data = bitmap.bitmapData, bitmap.samplesPerPixel == 4, bitmap.bitsPerSample == 8,
                  !bitmap.isPlanar else { return false }
            return containsSettingsBody(bytes: UnsafePointer(data), width: bitmap.pixelsWide,
                height: bitmap.pixelsHigh, bytesPerRow: bitmap.bytesPerRow,
                alphaOffset: bitmap.bitmapFormat.contains(.alphaFirst) ? 0 : 3)
        }

        static func containsSettingsBody(bytes: UnsafePointer<UInt8>, width: Int, height: Int,
                                         bytesPerRow: Int, alphaOffset: Int) -> Bool {
            guard width > 0, height > 0, bytesPerRow >= width * 4, alphaOffset == 0 || alphaOffset == 3 else {
                return false
            }
            var contrastRows = 0
            let first = alphaOffset == 0 ? 1 : 0
            for y in Swift.stride(from: height / 5, to: height * 4 / 5, by: 4) {
                let row = bytes + y * bytesPerRow
                for x in Swift.stride(from: width / 8, to: width * 7 / 8, by: 4) {
                    let p = row + x * 4
                    if p[alphaOffset] > 220 && max(p[first], p[first + 1], p[first + 2]) > 95 {
                        contrastRows += 1
                        if contrastRows >= 6 { return true }
                        break
                    }
                }
            }
            return false
        }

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

// MARK: - Cloud board and connection diagnostics, populated entirely in memory.

@MainActor
private enum SnapshotCloudData {
    static let now = Date(timeIntervalSince1970: 1_796_983_560)
    static func job(_ id: Int, _ title: String, _ status: String, _ size: Int64,
                    age: TimeInterval, ready: Bool = false) -> LibraryCloudItem {
        let file = LibraryCloudFile(providerID: "0", name: title + ".mkv", size: size, mime: nil)
        let activity = CloudActivity(active: !ready, present: ready, finished: ready,
                                     bytes: size, created: now.addingTimeInterval(-age),
                                     cached: ready ? now.addingTimeInterval(-age + 120) : nil, tags: [])
        return LibraryCloudItem(kind: .torrent, providerID: String(id), name: title, status: status, ready: ready,
                                files: ready ? [file] : [], hash: "fixture-\(id)", activity: activity)
    }
}

@MainActor
enum SnapshotCloud {
    static func root(_ name: String) -> AnyView {
        precondition(SnapshotHarness.isActive)
        let settings = DebridSettings(torboxAPIKey: "fixture", cloudLibraryEnabled: true)
        let scope = CloudLibraryScope(profile: SnapshotHarness.profile.id, settings: settings)
        let empty = name == "cloud-empty"
        var active = SnapshotCloudData.job(1, "Project.Hail.Mary.2026.2160p", "downloading", 31_400_000_000, age: 840)
        active.activity.fraction = 0.47
        active.activity.speed = 38_200_000
        active.activity.eta = 436
        let checking = SnapshotCloudData.job(2, "Sammohanam.2018.1080p", "metaDL", 6_100_000_000, age: 60)
        var stalled = SnapshotCloudData.job(3, "Sarangapani.Jathakam.2025", "stalled (no seeds)", 18_900_000_000, age: 11_100)
        stalled.activity.seeds = 0
        var queued = SnapshotCloudData.job(4, "Chhichhore.2019", "queued", 6_200_000_000, age: 2400)
        queued.activity.active = false
        queued.activity.inQueue = true
        let film = SnapshotCloudData.job(5, "35.Chinna.Katha.Kaadu.2024.1080p", "completed", 9_800_000_000, age: 6900, ready: true)
        let extras = CloudExtras(account: .available(CloudAccount(plan: 1)), queued: empty ? [] : [queued])
        let board = CloudBoard(items: empty ? [] : [active, checking, stalled, film], extras: extras,
                               profile: CloudProfileIndex(CloudProfileMedia()), now: SnapshotCloudData.now)
        let model = CloudWorkspace(scope: scope, settings: settings, live: false, initial: board)
        if !empty { model.pick(name == "cloud-active" ? active.id : film.id) }
        switch name {
        case "cloud-pixeldrain":
            if let file = film.files.first, let target = CloudPixeldrainTarget(scope: scope, item: film, file: file) {
                model.pixeldrain = target
                return AnyView(CloudPixeldrainSheet(model: model, target: target))
            }
        case "cloud-doctor": model.panel(.doctor)
        case "cloud-send": model.panel(.send)
        case "cloud-tidy": model.panel(.tidy)
        default: break
        }
        return AnyView(CloudBrowser(model: model, isSheet: false, close: {}))
    }
}

@MainActor
enum SnapshotConnection {
    static func root(_ name: String) -> AnyView {
        precondition(SnapshotHarness.isActive)
        let calendar = Calendar.current
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 22, minute: 14))!
        var snapshot = PlaybackSpeedSnapshot()
        if name != "settings-connection-empty" {
            let routes = ["nexus-170.apac.tb-cdn.pw", "nexus-68.apac.tb-cdn.pw",
                          "nexus-42.eu.tb-cdn.pw", "nexus-93.eu.tb-cdn.pw"]
            // Days before the fixture clock, hour, server index, Mbps, stalls.
            let rows: [(Int, Int, Int, Double, Int)] = [
                (6, 11, 0, 172, 0), (6, 20, 1, 168, 0),
                (5, 15, 0, 181, 0), (5, 18, 0, 176, 0), (5, 20, 1, 170, 0),
                (4, 16, 1, 161, 0), (4, 19, 0, 188, 0), (3, 17, 1, 164, 0),
                (3, 21, 1, 171, 0), (2, 12, 2, 61, 3), (2, 16, 3, 74, 2),
                (2, 20, 1, 166, 0), (1, 14, 0, 178, 0), (1, 16, 0, 182, 0),
                (1, 21, 0, 169, 0), (0, 10, 1, 152, 0), (0, 16, 0, 177, 0), (0, 20, 2, 96, 2)
            ]
            for (index, row) in rows.enumerated() {
                let server = PlaybackSpeedServer(host: routes[row.2])
                let day = calendar.date(byAdding: .day, value: -row.0, to: now)!
                let date = calendar.date(bySettingHour: row.1, minute: (index * 7) % 60, second: 0, of: day)!
                var play = PlaybackSpeedPlay(id: UUID(), startedAt: date, startupSeconds: 1.5 + 0.1 * Double(index % 9))
                play.medianMbps = row.3
                play.samples = 45 + index
                play.stalls = row.4
                play.servers = [PlaybackSpeedRate(server: server, mbps: row.3)]
                play.lastServer = server
                play.bitrateMbps = 12.6
                play.minimumAhead = row.4 > 0 ? 0.3 : 77
                play.targetAhead = 90
                play.peakConnections = 4
                play.throttleRemaining = row.4 > 0 ? 4.2 : 0
                play.budgetRemaining = 0
                snapshot.plays.insert(play, at: 0)
            }
            snapshot.savedCount = snapshot.plays.count
            if name == "settings-connection-measuring" {
                let current = PlaybackSpeedPlay(id: UUID(), startedAt: now.addingTimeInterval(-3), startupSeconds: 1.8)
                snapshot.plays.insert(current, at: 0)
                snapshot.liveID = current.id
                snapshot.isPlaying = true
            }
        }
        let fixture = ConnectionLedgerFixture(snapshot: snapshot, now: now, offline: name == "settings-connection-offline")
        return AnyView(SettingsScreen(initialChapter: .connection).environment(\.connectionLedgerFixture, fixture))
    }
}
