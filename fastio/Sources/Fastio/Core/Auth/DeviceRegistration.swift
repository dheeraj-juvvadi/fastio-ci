import Foundation

// MARK: - Device registration
//
// Port of upstream core/auth/DeviceSessionRegistration.kt. After a real
// account signs in we tell the backend which installation this is. The call is
// throttled to once per 15 minutes per user, matching the source, and the
// throttle survives relaunches.

public actor DeviceRegistration {
    public static let shared = DeviceRegistration()

    private struct Stored: Codable {
        var userID: String
        var registeredAt: Date
    }

    private var lastUserID: String?
    private var lastRegisteredAt: Date?

    private static let throttle: TimeInterval = 15 * 60

    private static var stateFile: URL {
        StoreLocation.directory.appendingPathComponent("device-registration.json")
    }

    private static var installationFile: URL {
        StoreLocation.directory.appendingPathComponent("installation-id")
    }

    public func registerIfAuthenticated(force: Bool = false) async {
        let state = await AuthStore.shared.state
        guard case .authenticated(let userID, _, let isAnonymous) = state,
              !isAnonymous, !userID.isEmpty else { return }

        if !force {
            loadIfNeeded()
            if lastUserID == userID,
               let lastRegisteredAt,
               Date().timeIntervalSince(lastRegisteredAt) < Self.throttle {
                return
            }
        }

        guard let token = await AuthStore.shared.currentAccessToken() else { return }
        let installationID = Self.installationID()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1"
        let params: [String: Any] = [
            "p_installation_id": installationID,
            "p_client_name": "Nuvio Mobile",
            "p_client_version": version,
            "p_platform": "macos",
            "p_device_name": Self.deviceName(),
        ]
        do {
            _ = try await SupabaseClient.shared.rpc(
                "register_current_device",
                params: params,
                accessToken: token
            )
            lastUserID = userID
            lastRegisteredAt = Date()
            persist()
        } catch {
            // Registration is best-effort; sync must still work without it.
            print("[fastio] device registration failed: \(LogRedaction.redact(error.localizedDescription))")
        }
    }

    public func reset() {
        lastUserID = nil
        lastRegisteredAt = nil
        PersistenceWriter.shared.enqueue {
            // Sign-out is not a data-loss event: keep the old state as a .bak.
            StoreLocation.moveAside(Self.stateFile)
        }
    }

    // MARK: Persistence

    private func loadIfNeeded() {
        guard lastRegisteredAt == nil else { return }
        guard let data = try? Data(contentsOf: Self.stateFile),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return }
        lastUserID = stored.userID
        lastRegisteredAt = stored.registeredAt
    }

    private func persist() {
        guard let userID = lastUserID, let registeredAt = lastRegisteredAt else { return }
        let stored = Stored(userID: userID, registeredAt: registeredAt)
        PersistenceWriter.shared.enqueue {
            do {
                try FileManager.default.createDirectory(
                    at: StoreLocation.directory,
                    withIntermediateDirectories: true
                )
                let data = try JSONEncoder().encode(stored)
                try data.write(to: Self.stateFile, options: .atomic)
            } catch {
                print("[fastio] device registration save failed: \(LogRedaction.redact(error.localizedDescription))")
            }
        }
    }

    private static func installationID() -> String {
        if let existing = try? String(contentsOf: installationFile, encoding: .utf8) {
            let trimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        let id = UUID().uuidString.lowercased()
        PersistenceWriter.shared.enqueue {
            do {
                try FileManager.default.createDirectory(
                    at: StoreLocation.directory,
                    withIntermediateDirectories: true
                )
                try id.write(to: installationFile, atomically: true, encoding: .utf8)
            } catch {
                print("[fastio] installation id save failed: \(LogRedaction.redact(error.localizedDescription))")
            }
        }
        return id
    }

    private static func deviceName() -> String {
        let name = ProcessInfo.processInfo.hostName
        return name.isEmpty ? "Mac" : name
    }
}
