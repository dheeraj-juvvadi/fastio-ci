import CryptoKit
import Foundation

/// Captured with the selected stream. Keep only digests in this process:
/// advertised release labels and the CDN host alone do not identify a failure.
struct PlaybackSourceAttempt: Equatable, Sendable {
    struct Scope: Hashable, Sendable {
        let profile: UUID?
        let account: String?
        let resolverAccount: String

        @MainActor static var current: Self {
            Self(profile: Settings.shared.activeProfileID, account: AuthStore.shared.state.userId,
                 resolverAccount: DebridResolveKey.account(Settings.shared.debrid.torboxAPIKey))
        }
    }
    let scope: Scope
    let source: String?
    let headers: String

    init(_ stream: Stream, scope: Scope) {
        self.scope = scope
        var pairs: [(name: String, value: String)] = []
        for (name, value) in stream.behaviorHints?.proxyHeaders?.request ?? [:] {
            pairs.append((name.lowercased(), value))
        }
        pairs.sort { lhs, rhs in
            if lhs.name == rhs.name { return lhs.value < rhs.value }
            return lhs.name < rhs.name
        }
        var fields: [String] = []
        for pair in pairs { fields.append(pair.name); fields.append(pair.value) }
        headers = Self.digest(fields)
        if let url = stream.url, let link = Self.link(url, headers: headers) {
            source = link
        } else if let hash = stream.infoHash?.lowercased(), !hash.isEmpty,
                  let member = stream.debridFileIdx.map({ "index:" + String($0) })
                    ?? stream.behaviorHints?.filename.map({ "file:" + $0 }) {
            source = Self.digest(["torrent", hash, member])
        } else {
            source = nil
        }
    }

    private static let sessionSalt = UUID().uuidString
    static func measurementTag(url: String, scope: Scope) -> String {
        digest([sessionSalt, scope.profile?.uuidString ?? "", scope.account ?? "", scope.resolverAccount, url])
    }

    func resolved(_ url: String) -> String? { Self.link(url, headers: headers) }

    private static func link(_ input: String, headers: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: value), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil else { return nil }
        return digest(["http", value, headers])
    }

    private static func digest(_ parts: [String]) -> String {
        var hash = SHA256()
        for part in parts {
            var size = UInt64(part.utf8.count).bigEndian
            withUnsafeBytes(of: &size) { hash.update(bufferPointer: $0) }
            hash.update(data: Data(part.utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

@MainActor final class RejectedPlaybackSources {
    static let shared = RejectedPlaybackSources()

    private struct Entry: Hashable {
        let scope: PlaybackSourceAttempt.Scope
        let digest: String
    }
    private var expiry: [Entry: TimeInterval] = [:]
    private let now: () -> TimeInterval
    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) { self.now = now }

    func reject(_ attempt: PlaybackSourceAttempt?, resolvedURL: String,
                scope: PlaybackSourceAttempt.Scope, includeSelection: Bool = true, cacheKey: String? = nil) {
        guard let attempt, attempt.scope == scope else { return }
        let time = now()
        expiry = expiry.filter { $0.value > time }
        for digest in [includeSelection ? attempt.source : nil, attempt.resolved(resolvedURL), cacheKey.map { "cache:" + $0 }].compactMap({ $0 }) {
            expiry[Entry(scope: scope, digest: digest)] = time + 300
        }
        while expiry.count > 128, let oldest = expiry.min(by: { $0.value < $1.value }) {
            expiry.removeValue(forKey: oldest.key)
        }
    }

    /// A replacement URL can map to the same stable release key. Only a real
    /// open after a confirmed rejection may opt out of stale negative size metadata.
    func needsReprobe(cacheKey: String, scope: PlaybackSourceAttempt.Scope) -> Bool {
        (expiry[Entry(scope: scope, digest: "cache:" + cacheKey)] ?? 0) > now()
    }

    func confirmed(_ attempt: PlaybackSourceAttempt) {
        if let digest = attempt.source { expiry.removeValue(forKey: Entry(scope: attempt.scope, digest: digest)) }
    }

    func excludes(_ stream: Stream, scope: PlaybackSourceAttempt.Scope) -> Bool {
        guard !expiry.isEmpty, let digest = PlaybackSourceAttempt(stream, scope: scope).source else { return false }
        let key = Entry(scope: scope, digest: digest)
        guard let until = expiry[key] else { return false }
        if until > now() { return true }
        expiry.removeValue(forKey: key)
        return false
    }

    func eligible(_ streams: [ScoredStream], scope: PlaybackSourceAttempt.Scope) -> [ScoredStream] {
        expiry.isEmpty ? streams : streams.filter { !excludes($0.stream, scope: scope) }
    }
}
