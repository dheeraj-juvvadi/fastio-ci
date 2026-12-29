import CryptoKit
import Foundation
import os

/// A history row identifies a viewing position. Only a selected torrent
/// member or an actual HTTP link can identify the bytes at that position.
struct ResolvedPlaybackFile: Equatable, Sendable {
    typealias Scope = PlaybackSourceAttempt.Scope

    /// The same inputs drive the hover flight, the cache lookup and the
    /// provider file picker. In particular, never infer length from row text.
    struct Selection: Equatable, Sendable {
        let hash: String
        let fileIdx: Int?
        let season: Int?
        let episode: Int?
        let sizeBytes: Int64?
        let filename: String?

        init?(hash: String, fileIdx: Int?, season: Int?, episode: Int?,
              sizeBytes: Int64? = nil, filename: String? = nil) {
            guard let hash = ResolvedPlaybackFile.normalizedHash(hash),
                  (season == nil) == (episode == nil),
                  (season ?? 0) >= 0, (episode ?? 0) >= 0 else { return nil }
            self.hash = hash
            self.fileIdx = fileIdx.flatMap { $0 >= 0 ? $0 : nil }
            self.season = season
            self.episode = episode
            self.sizeBytes = sizeBytes.flatMap { $0 > 0 ? $0 : nil }
            self.filename = filename
        }

        func resolveKey(account: String?) -> String {
            DebridResolveKey.make(hash: hash, fileIdx: fileIdx, season: season, episode: episode, account: account)
        }

        func pick(in files: [DebridFile]) async -> DebridFile? {
            await DebridFilePicker.resolve(files: files, fileIdx: fileIdx, season: season, episode: episode,
                                           sizeBytes: sizeBytes, filename: filename)
        }
    }

    /// Keep the native torrent key for the first verified owner so existing
    /// nvp/zero-wait entries can be adopted. Never reassign it to a sibling,
    /// a corrected addon index or a different account. At capacity, new
    /// files use their scoped digest without evicting any live binding.
    final class KeySpace: Sendable {
        private let bindings = OSAllocatedUnfairLock(initialState: [String: String]())

        fileprivate func bind(_ key: String, to proof: String) -> Bool {
            bindings.withLock { owners in
                if let owner = owners[key] { return owner == proof }
                guard owners.count < DebridLinkCache.maxEntries else { return false }
                owners[key] = proof
                return true
            }
        }
    }

    let scope: Scope
    let playbackKey: String
    let cacheKey: String
    let sizeBytes: Int64?
    private let proof: String

    private init(scope: Scope, playbackKey: String, cacheKey: String, sizeBytes: Int64?, proof: String) {
        self.scope = scope
        self.playbackKey = playbackKey
        self.cacheKey = cacheKey
        self.sizeBytes = sizeBytes
        self.proof = proof
    }

    /// A provider id can differ from the torrent's addon index. Only the
    /// resolver's file and the actual episode can disambiguate equal sizes.
    static func provider(_ selection: Selection, scope: Scope, playbackKey: String,
                         torrentID: String, fileID: Int?, providerSize: Int64?,
                         entryPlaybackKey: String?, keys: KeySpace = DebridLinkCache.shared.byteKeys) -> Self? {
        guard !torrentID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !scope.resolverAccount.isEmpty, !playbackKey.isEmpty,
              let fileID, fileID >= 0,
              entryPlaybackKey == nil || entryPlaybackKey == playbackKey else { return nil }
        if let season = selection.season, let episode = selection.episode {
            let suffix = ":\(season):\(episode)"
            guard playbackKey.hasSuffix(suffix), playbackKey.count > suffix.count,
                  entryPlaybackKey == playbackKey || fileID == selection.fileIdx
            else { return nil }
        }
        let size = providerSize.flatMap { $0 > 0 ? $0 : nil } ?? selection.sizeBytes
        let native = NvpDaemonClient.cacheKey(hash: selection.hash, fileIdx: selection.fileIdx, size: size)
        let proof = digest(scope: scope, playbackKey: playbackKey, fields: [
            "provider", native, torrentID, String(fileID),
            selection.season.map(String.init) ?? "-", selection.episode.map(String.init) ?? "-"
        ])
        let key: String
        if !SeasonPackKeys.isFileAgnostic(native), keys.bind(native, to: proof) {
            key = native
        } else {
            key = NvpDaemonClient.cacheKey(hash: proof, fileIdx: fileID, size: size)
        }
        return Self(scope: scope, playbackKey: playbackKey, cacheKey: key, sizeBytes: size, proof: proof)
    }

    /// Anonymous links require the actual transport, even when the addon
    /// supplies a hash and byte count. A title, display name or size alone
    /// must never become a synthetic media key.
    static func direct(scope: Scope, playbackKey: String, hash: String?, fileIdx: Int?,
                       sizeBytes: Int64?, linkDigest: String?) -> Self? {
        let index = fileIdx.flatMap { $0 >= 0 ? $0 : nil }
        let size = sizeBytes.flatMap { $0 > 0 ? $0 : nil }
        let hash = hash.flatMap(normalizedHash)
        if let linkDigest {
            guard linkDigest.utf8.count == 64, normalizedHash(linkDigest) == linkDigest else { return nil }
        } else if hash == nil || index == nil { return nil }
        let proof = digest(scope: scope, playbackKey: playbackKey, fields: [
            "direct", hash ?? "-", linkDigest ?? "-", index.map(String.init) ?? "-", size.map(String.init) ?? "-"
        ])
        let key = NvpDaemonClient.cacheKey(hash: proof, fileIdx: index, size: size)
        return Self(scope: scope, playbackKey: playbackKey, cacheKey: key, sizeBytes: size, proof: proof)
    }

    static func linkDigest(_ stream: Stream) -> String? {
        guard let link = QuickStart.linkURL(stream) else { return nil }
        return hexDigest(Data(link.utf8))
    }

    static func normalizedHash(_ raw: String) -> String? {
        let hash = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard (32...64).contains(hash.utf8.count),
              hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return hash
    }

    /// The daemon permits '-' for a missing hash. Speculation requires a
    /// real hash or a verified fallback digest and canonical numeric fields.
    static func isValidKey(_ key: String) -> Bool {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, normalizedHash(String(parts[0])) == String(parts[0]) else { return false }
        if parts[1] == "-", parts[2] == "-" { return parts[0].utf8.count == 64 }
        if parts[1] != "-" {
            guard let index = Int(parts[1]), index >= 0, String(index) == parts[1] else { return false }
        }
        if parts[2] != "-" {
            guard let size = Int64(parts[2]), size > 0, String(size) == parts[2] else { return false }
        }
        return true
    }

    private static func digest(scope: Scope, playbackKey: String, fields: [String]) -> String {
        let owner = [scope.profile?.uuidString ?? "", scope.account ?? "", scope.resolverAccount, playbackKey]
        var data = Data()
        for field in owner + fields {
            var length = UInt64(field.utf8.count).bigEndian
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(contentsOf: field.utf8)
        }
        return hexDigest(data)
    }

    private static let hex = Array("0123456789abcdef".utf8)

    private static func hexDigest(_ data: Data) -> String {
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in SHA256.hash(data: data) {
            bytes.append(hex[Int(byte >> 4)])
            bytes.append(hex[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
