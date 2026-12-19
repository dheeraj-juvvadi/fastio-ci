import Foundation
import Security

enum MediaServerProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case plex = "Plex", jellyfin = "Jellyfin", emby = "Emby", silo = "Silo"
    var id: String { rawValue }
    var librarySource: LibrarySource {
        switch self { case .plex: return .plex; case .jellyfin: return .jellyfin; case .emby: return .emby; case .silo: return .silo }
    }
}

struct MediaServerLibrary: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    let type: String
    var selected = true
}

struct MediaServerConnection: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    let provider: MediaServerProvider
    let address: String
    let userID: String
    var name: String
    var libraries: [MediaServerLibrary] = []
    var enabled = true
    var lastSync: Date?
}

struct MediaServerReference: Codable, Sendable {
    let mediaKey: String
    let itemID: String
    var listKey: String? = nil
}

struct MediaServerCache: Codable, Sendable {
    var snapshot = RemoteLibrarySnapshot()
    var references: [MediaServerReference] = []

    func playableReference(for item: LibraryItem, selected: Set<String>) -> MediaServerReference? {
        guard !item.listKeys.isDisjoint(with: selected) else { return nil }
        return references.first { reference in
            guard reference.mediaKey == item.displayKey else { return false }
            if let list = reference.listKey { return selected.contains(list) }
            // Older caches did not retain which copy came from which library.
            return item.listKeys.isSubset(of: selected)
        }
    }
}

enum SourceServiceError: LocalizedError {
    case invalidAddress, authentication, http(Int), invalidResponse, storage, unsupported(String)
    var errorDescription: String? {
        switch self {
        case .invalidAddress: return "Enter a valid HTTP or HTTPS server address without credentials."
        case .authentication: return "Authentication failed. Check your credentials and reconnect."
        case .http(let code): return "The server returned HTTP \(code). Try again after checking the connection."
        case .invalidResponse: return "The server returned an unsupported or incomplete response."
        case .storage: return "Could not save the connection securely on this Mac."
        case .unsupported(let message): return message
        }
    }
}

/// Credentials never enter persisted connection documents or diagnostic output.
enum SourceCredentialVault {
    private static let service = "fastio.sources"
    static func save(_ value: String, id: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: id]
        let data = Data(value.utf8)
        let updated = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updated == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw SourceServiceError.storage }
        } else if updated != errSecSuccess { throw SourceServiceError.storage }
    }
    static func read(_ id: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: id,
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    static func remove(_ id: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                      kSecAttrService as String: service, kSecAttrAccount as String: id] as CFDictionary)
    }
}
