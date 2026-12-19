import Foundation

/// Only the active provider's opaque account identity is retained by the UI.
struct TorBoxRegionScope: Equatable, Sendable {
    let profile: UUID
    private let identity: String
    private let owner: String

    init?(profile: UUID?, owner: String?, settings: DebridSettings) {
        guard let profile, let owner, !owner.isEmpty, settings.enabled, settings.providerID == "torbox" else { return nil }
        let key = settings.apiKey(for: "torbox")
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        self.profile = profile
        self.owner = DebridResolveKey.account(owner)
        identity = DebridResolveKey.account(key)
    }

    func accepts(_ key: String) -> Bool {
        !key.isEmpty && key.utf8.allSatisfy({ (33...126).contains($0) }) && DebridResolveKey.account(key) == identity
    }
}

enum TorBoxRegionError: Error, Equatable, Sendable {
    case offline, unavailable, limited, denied, invalidResponse, changed, rejected, unconfirmed
}

/// A region value always comes from the provider's public metadata. URLs for
/// speed tests are never decoded, persisted, or used as request destinations.
struct TorBoxRegion: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let server: PlaybackSpeedServer?

    static func validCode(_ code: String) -> Bool {
        (1...32).contains(code.utf8.count) && code.utf8.allSatisfy { byte in
            (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
                || byte == 45 || byte == 95
        }
    }

    init?(code: String, name: String, domain: String?) {
        let label = name.trimmingCharacters(in: .whitespaces)
        guard Self.validCode(code), (1...96).contains(label.utf8.count),
              !label.contains("://"), !label.contains("@"), !label.contains("/"),
              !label.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
              }) else { return nil }
        id = code
        self.name = label
        server = Self.exactServer(domain)
    }

    /// The history deliberately loses opaque hostnames. Only a complete
    /// round-trip through its closed vocabulary is safe to associate.
    private static func exactServer(_ domain: String?) -> PlaybackSpeedServer? {
        guard let domain, domain.utf8.count <= 270,
              let parts = URLComponents(string: domain),
              parts.scheme == "https", let host = parts.host?.lowercased(),
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.query == nil, parts.fragment == nil, parts.path.isEmpty || parts.path == "/",
              domain.lowercased() == "https://" + host + parts.path else { return nil }
        let server = PlaybackSpeedServer(host: host)
        guard server.torBox, let region = server.region, let number = server.nexus,
              "nexus-\(number).\(region.rawValue)\(CDNRegion.suffix)" == host else { return nil }
        return server
    }
}

struct TorBoxRegionAccount: Equatable, Sendable {
    private let id: UInt64
    let selection: String?

    init(id: UInt64, selection: String?) {
        self.id = id
        self.selection = selection
    }

    func hasSelection(_ id: String) -> Bool {
        selection?.lowercased() == id.lowercased()
    }

    func verifies(_ requested: String, for previous: Self) -> Bool {
        id == previous.id && selection == requested
    }
}

struct TorBoxRegionListing: Equatable, Sendable {
    let scope: TorBoxRegionScope
    let account: TorBoxRegionAccount
    let regions: [TorBoxRegion]

    var currentLabel: String {
        if let selected = regions.first(where: { account.hasSelection($0.id) }) { return selected.name }
        return account.selection ?? "No choice reported"
    }
}

struct TorBoxRegionProposal: Equatable, Identifiable, Sendable {
    let id = UUID()
    let listing: TorBoxRegionListing
    let target: TorBoxRegion

    init?(listing: TorBoxRegionListing, code: String) {
        guard !listing.account.hasSelection(code), let target = listing.regions.first(where: { $0.id == code })
        else { return nil }
        self.listing = listing
        self.target = target
    }
}
