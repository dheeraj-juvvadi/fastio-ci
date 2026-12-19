import CReleaseUpdater
import Foundation

/// Only a publisher's Developer ID build can invoke the installer. Day-to-day
/// ad-hoc builds continue using manual distribution or the metadata-only feed.
struct SignedReleaseInstaller {
    let team: String

    static let current: SignedReleaseInstaller? = configuration(Bundle.main.infoDictionary ?? [:],
                                                                validIdentity: FastioHasPublisherSignature)

    static func configuration(_ info: [String: Any], validIdentity: (String) -> Bool) -> Self? {
        guard info["CFBundleIdentifier"] as? String == "com.fastio.app",
              let team = info["FastioPublisherTeamID"] as? String,
              team.utf8.count == 10, team.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }),
              let raw = info["SUFeedURL"] as? String, FastioReleaseFeed.trustedURL(raw) != nil,
              let publicKey = info["SUPublicEDKey"] as? String, Data(base64Encoded: publicKey)?.count == 32,
              info["SUVerifyUpdateBeforeExtraction"] as? Bool == true,
              info["SURequireSignedFeed"] as? Bool == true,
              info["SUSignedFeedFailureExpirationInterval"] as? Int == 0,
              validIdentity(team) else { return nil }
        return SignedReleaseInstaller(team: team)
    }

    @MainActor
    func check(_ audience: UpdateAudience) async -> String? {
        let team = self.team
        let valid = await Task.detached(priority: .userInitiated) { FastioVerifyPublisherBundle(team) }.value
        guard !Task.isCancelled else { return nil }
        guard valid else { return "Fastio’s publisher signature could not be verified. Installation is unavailable." }
        return FastioCheckSignedUpdates(audience.sparkleChannels)
    }
}

extension UpdateAudience {
    /// Sparkle always includes its untagged stable channel.
    var sparkleChannels: [String] {
        switch self { case .stable: []; case .beta: ["beta"]; case .all: ["beta", "nightly"] }
    }
}
