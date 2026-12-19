import Foundation

// MARK: - Warm player (A4)
//
// The nvp daemon owns the warm mpv now. The app no longer spawns a second mpv:
// this class is only the launch/details hook that keeps the daemon resident.
// Playback itself still uses the per-session path until nvp exposes the open
// handoff; the daemon is capability-gated by NvpDaemonClient.

@MainActor
final class WarmPlayer {
    static let shared = WarmPlayer()

    private init() {}

    /// Called at launch (after posters) and whenever a details screen opens.
    func prepare() {
        Task { await NvpDaemonClient.shared.start() }
    }

    /// Playback started; the daemon owns its own idle lifecycle.
    func touch() {}

    /// The daemon is app-session scoped; do not stop it with playback.
    func shutdown() {}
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
