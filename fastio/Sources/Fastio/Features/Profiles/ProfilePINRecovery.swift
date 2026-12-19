import Foundation

struct ProfilePINRecovery {
    struct Target: Equatable {
        let profile: UUID
        let index: Int
        let account: String
        let backend: URL
    }
    enum Failure: LocalizedError {
        case unavailable, denied, unconfirmed
        var errorDescription: String? {
            switch self {
            case .unavailable: "Sign in to the account that owns this profile."
            case .denied: "The server couldn’t authorize this PIN reset. Check the account password."
            case .unconfirmed: "Couldn’t confirm the PIN change. Refresh the account profiles before trying again."
            }
        }
    }
    static func owns(_ profile: Profile, account: String?, anonymous: Bool) -> Bool {
        guard !anonymous, let account, !account.isEmpty, let index = profile.profileIndex, index > 0 else { return false }
        return profile.remoteOwnerID == account && profile.remoteOwnerBackend != nil
    }

    static func matchesRestored(_ profile: Profile, index: Int, owner: String, backend: String, serverID: String?) -> Bool {
        guard profile.profileIndex == index else { return false }
        if profile.remoteOwnerID != nil || profile.remoteOwnerBackend != nil {
            return profile.remoteOwnerID == owner && profile.remoteOwnerBackend == backend
        }
        return serverID.flatMap(UUID.init(uuidString:)) == profile.id
    }

    struct Lock: Decodable {
        let profile_index: Int
        let pin_enabled: Bool
    }
    var send: PrivateWriteRequest.Send = PrivateWriteRequest.send

    func clear(target: Target, password: String, token: String, publishableKey: String,
               stillCurrent: @MainActor () async -> Bool) async throws {
        guard target.index > 0, !password.isEmpty, !token.isEmpty, !publishableKey.isEmpty,
              PrivateWriteRequest.base(target.backend.absoluteString) != nil else { throw Failure.unavailable }
        func request(_ rpc: String, body: Data) -> URLRequest {
            var req = URLRequest(url: target.backend.appendingPathComponent("rest/v1/rpc").appendingPathComponent(rpc))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            req.setValue(publishableKey, forHTTPHeaderField: "apikey")
            req.httpBody = body
            return req
        }
        func locked() async throws -> Bool {
            let (data, status) = try await send(request("sync_pull_profile_locks", body: Data("{}".utf8)))
            guard (200..<300).contains(status), let rows = try? JSONDecoder().decode([Lock].self, from: data) else { throw Failure.unconfirmed }
            let matches = rows.filter { $0.profile_index == target.index }
            guard matches.count == 1, let match = matches.first else { throw Failure.unconfirmed }
            return match.pin_enabled
        }
        guard await stillCurrent(), !Task.isCancelled else { throw Failure.unavailable }
        guard try await locked() else { throw Failure.unconfirmed }
        let payload = try JSONSerialization.data(withJSONObject: ["p_profile_id": target.index, "p_account_password": password])
        guard await stillCurrent(), !Task.isCancelled else { throw Failure.unavailable }
        let (result, status) = try await send(request("clear_profile_pin_with_account_password", body: payload))
        guard (200..<300).contains(status) else { throw Failure.denied }
        if let object = try? JSONSerialization.jsonObject(with: result, options: .fragmentsAllowed) {
            if let ok = object as? Bool, !ok { throw Failure.denied }
            if let row = object as? [String: Any], row["success"] as? Bool == false || row["unlocked"] as? Bool == false { throw Failure.denied }
        }
        guard await stillCurrent(), !Task.isCancelled else { throw Failure.unavailable }
        guard try await !locked() else { throw Failure.unconfirmed }
        guard await stillCurrent(), !Task.isCancelled else { throw Failure.unavailable }
    }
}

@MainActor extension ProfileChoice {
    static func canRecover(_ profile: Profile) -> Bool {
        let auth = AuthStore.shared.state
        return profile.pinHash == nil && profile.pinEnabled && ProfilePINRecovery.owns(profile, account: auth.userId, anonymous: auth.isAnonymous)
    }

    static func recover(_ target: Profile, password: String) async throws {
        let settings = Settings.shared
        guard canRecover(target), let index = target.profileIndex, let account = target.remoteOwnerID else {
            throw ProfilePINRecovery.Failure.unavailable
        }
        let config = await SupabaseClient.shared.configuration()
        guard let backend = PrivateWriteRequest.base(config.normalizedBackendURL),
              backend.absoluteString == target.remoteOwnerBackend, canRecover(target),
              let token = await AuthStore.shared.currentAccessToken() else { throw ProfilePINRecovery.Failure.unavailable }
        func current() -> Bool {
            guard let live = settings.profiles.first(where: { $0.id == target.id }) else { return false }
            return canRecover(live) && live.profileIndex == index && live.remoteOwnerID == account && live.remoteOwnerBackend == backend.absoluteString
        }
        func stillCurrent() async -> Bool {
            guard current(), await SupabaseClient.shared.configuration().normalizedBackendURL == backend.absoluteString else { return false }
            return current()
        }
        try await ProfilePINRecovery().clear(target: .init(profile: target.id, index: index, account: account, backend: backend),
            password: password, token: token, publishableKey: config.publishableKey, stillCurrent: stillCurrent)
        guard await stillCurrent(), var live = settings.profiles.first(where: { $0.id == target.id }) else { throw ProfilePINRecovery.Failure.unavailable }
        live.pinEnabled = false
        live.pinLockedUntil = nil
        settings.updateProfile(live)
    }
}
