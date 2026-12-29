import Foundation

// MARK: - Warm player (A4)
//
// Connect while the picker, resume lookup or torrent resolver is working.
// This only readies the control socket. The session owns the choice between
// embedded and standalone mpv and is the only one allowed to open a title.

@MainActor
final class WarmPlayer {
    static let shared = WarmPlayer()

    private let connect: @Sendable () async -> Void
    private var preparation: Task<Void, Never>?

    init(connect: @escaping @Sendable () async -> Void = {
        guard !SnapshotHarness.isActive else { return }
        await NvpDaemonClient.shared.prepareForPlayback()
    }) {
        self.connect = connect
    }

    deinit { preparation?.cancel() }

    /// Called at launch (after posters) and whenever a details screen opens.
    /// Keep this socket-only. nvp starts with NVP_DEFER_MPV, and the session
    /// overlaps its one renderer with source preparation when Play is pressed.
    func prepare() {
        guard preparation == nil else { return }
        preparation = Task(priority: .userInitiated) { [weak self, connect] in
            guard self != nil, !Task.isCancelled else { return }
            await connect()
            // A shutdown followed by prepare may already own a new task.
            if !Task.isCancelled { self?.preparation = nil }
        }
    }

    /// A deep link, resume or Next can bypass the details screen entirely.
    func touch() { prepare() }

    /// The daemon is app-session scoped; do not stop it with playback.
    func shutdown() {
        preparation?.cancel()
        preparation = nil
    }
}

/// One locator for the nvp binary, shared by the engine and the daemon client.
enum PlayerBinaryLocator {
    static let defaultBinary = "/tmp/nvp/target/release/nvp"

    /// FASTIO_NVP_EXECUTABLE is an explicit developer override, including when
    /// pointing at the legacy pinned location. An invalid override fails closed.
    static func resolve() -> String {
        resolve(environment: ProcessInfo.processInfo.environment,
                support: StoreLocation.directory,
                bundled: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/nvp"))
    }

    static func resolve(environment: [String: String], support: URL, bundled: URL) -> String {
        if let explicit = environment["FASTIO_NVP_EXECUTABLE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty { return explicit }
        let pinned = support.appendingPathComponent("nvp").standardizedFileURL.path
        if let raw = try? String(contentsOf: support.appendingPathComponent("player_path"), encoding: .utf8) {
            let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            // Old installers wrote this pin automatically; it is not an
            // intentional custom build and must not shadow the shipped helper.
            if !path.isEmpty, URL(fileURLWithPath: path).standardizedFileURL.path != pinned { return path }
        }
        if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled.path }
        if FileManager.default.isExecutableFile(atPath: pinned) { return pinned }
        return defaultBinary
    }

    static func resolveExecutable() -> String? {
        let path = resolve()
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }
}
