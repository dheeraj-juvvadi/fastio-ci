import CoreGraphics
import CryptoKit
import Foundation
import os
import Security
import SwiftUI

// MARK: - Pictorium poster service
//
// HTTP-only integration (the service is AGPL): the TMDB key travels in the
// `x-api-key` header, never in the URL, and is read from the Keychain. Any
// error, timeout over 8 s, missing TMDB id or 503 falls back to the TMDB poster
// with no error UI. A 503 pauses requests for its Retry-After (default 60 s).

enum PictoriumEndpoint {
    static let revision = "35c3221955"

    static func make(
        instance: String,
        type: String,
        tmdbID: Int,
        title: String,
        language: String = "en",
        region: String = "US"
    ) -> URL? {
        let base = instance.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard var components = URLComponents(string: "\(base)/api/poster/\(type)/\(tmdbID)") else {
            return nil
        }
        components.queryItems = [
            URLQueryItem(name: "rv", value: revision),
            URLQueryItem(name: "lang", value: String(language.prefix(2)).lowercased()),
            URLQueryItem(name: "region", value: region),
            URLQueryItem(name: "title", value: title),
            URLQueryItem(name: "ranking", value: "0")
        ]
        return components.url
    }

    static func cacheKey(url: URL) -> String { url.absoluteString }
}

struct PictoriumMiss: Error {
    let text: String
    init(_ text: String) { self.text = text }
}

enum TMDBKeyStore {
    private static let service = "org.nuvio.fastio.tmdb-api-key"
    private static let account = "default"

    /// The Enrichment settings key, mirrored into the Keychain; the Keychain
    /// copy is used when settings hold none.
    static func key() -> String {
        // The key sheet saves to Enrichment settings; a newer key there
        // replaces the Keychain copy so a changed key takes effect.
        let current = EnrichmentStore.shared.settings.trimmedTMDBKey
        let stored = read() ?? ""
        if !current.isEmpty, current != stored { write(current); return current }
        return stored
    }

    private static func read() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func write(_ key: String) {
        let data = Data(key.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let updated = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updated == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(item as CFDictionary, nil)
        }
    }
}

actor PictoriumPosterService {
    static let shared = PictoriumPosterService()
    /// One line per miss, never the key or a URL:
    /// `log show --predicate 'subsystem == "fastio" && category == "pictorium"'`.
    private static let logger = Logger(subsystem: "fastio", category: "pictorium")
    private func miss(_ item: MediaItem, _ reason: String) {
        Self.logger.notice("pictorium miss \(item.id, privacy: .public): \(reason, privacy: .public)")
    }

    private let session: URLSession
    private let directory: URL
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var pausedUntil: Date?

    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 8
        session = URLSession(configuration: config)
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        directory = caches.appendingPathComponent("fastio/pictorium", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Bytes plus the cache key (rv + instance are already in the URL), or nil
    /// when the caller should keep the TMDB poster.
    func data(for item: MediaItem, instance: String, language: String) async -> (Data, String)? {
        let isSeries = item.type == .series || item.type == .tv
        let tmdbID: Int
        switch await resolveTMDBID(item, isSeries: isSeries) {
        case .success(let id): tmdbID = id
        case .failure(let reason):
            miss(item, reason.text)
            return nil
        }
        let type = isSeries ? "series" : "movie"
        guard let url = PictoriumEndpoint.make(
            instance: instance, type: type, tmdbID: tmdbID, title: item.name, language: language
        ) else { return nil }
        let key = PictoriumEndpoint.cacheKey(url: url)
        let file = directory.appendingPathComponent(hash(key) + ".webp")
        if let cached = try? Data(contentsOf: file), !cached.isEmpty {
            return (cached, key)
        }

        let apiKey = TMDBKeyStore.key()
        guard !apiKey.isEmpty else { miss(item, "no key"); return nil }
        if let pausedUntil, Date() < pausedUntil { miss(item, "paused"); return nil }

        await acquire()
        defer { release() }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        let fetched: (Data, URLResponse)
        do {
            fetched = try await session.data(for: request)
        } catch {
            miss(item, "request \((error as NSError).domain) \((error as NSError).code)")
            return nil
        }
        guard let http = fetched.1 as? HTTPURLResponse, !fetched.0.isEmpty else {
            miss(item, "empty response")
            return nil
        }
        let data = fetched.0
        if http.statusCode == 503 {
            pausedUntil = Date().addingTimeInterval(Self.retryAfter(http) ?? 60)
            return nil
        }
        guard http.statusCode == 200 else { miss(item, "status \(http.statusCode)"); return nil }
        try? data.write(to: file, options: .atomic)
        Self.logger.notice("pictorium ok \(item.id, privacy: .public) \(data.count) bytes")
        return (data, key)
    }

    static func retryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        if let seconds = TimeInterval(raw) { return max(seconds, 0) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: raw) else { return nil }
        return max(date.timeIntervalSinceNow, 0)
    }

    private func acquire() async {
        if active < 4 {
            active += 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
        active += 1
    }

    private func release() {
        active -= 1
        if let next = waiters.first {
            waiters.removeFirst()
            next.resume()
        }
    }

    /// IMDb to TMDB ids, including misses, so a title is looked up once.
    private var tmdbIDs: [String: Int?] = [:]

    /// The id, or why there is none. Only definite answers are remembered;
    /// a timeout or a cancelled cell must not hide a poster for the session.
    private func resolveTMDBID(_ item: MediaItem, isSeries: Bool) async -> Result<Int, PictoriumMiss> {
        if let tmdbID = item.tmdbID { return .success(tmdbID) }
        let imdbID = item.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard imdbID.hasPrefix("tt"), imdbID.dropFirst(2).allSatisfy(\.isNumber) else {
            return .failure(PictoriumMiss("id not imdb (\(imdbID.prefix(6)))"))
        }
        let memoKey = "\(isSeries ? "tv" : "movie")|\(imdbID)"
        if let known = tmdbIDs[memoKey] {
            if let id = known { return .success(id) }
            return .failure(PictoriumMiss("tmdb has no match"))
        }
        let apiKey = TMDBKeyStore.key()
        guard !apiKey.isEmpty else { return .failure(PictoriumMiss("no tmdb key")) }
        switch await TmdbClient.tmdbLookup(imdbID: imdbID, isSeries: isSeries, apiKey: apiKey) {
        case .found(let id):
            tmdbIDs[memoKey] = .some(id)
            return .success(id)
        case .noMatch:
            tmdbIDs[memoKey] = .some(nil)
            return .failure(PictoriumMiss("tmdb has no match"))
        case .failed(let why):
            return .failure(PictoriumMiss("tmdb find failed: \(why)"))
        }
    }

    private func hash(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Poster view

/// TMDB poster underneath; Pictorium art fades in when it arrives. Every
/// failure path leaves the TMDB art visible, with no error shown.
struct PictoriumPosterArt: View {
    let item: MediaItem
    let fallbackURL: URL?
    let targetSize: CGSize
    var instance: String
    var language: String = "en"

    @State private var image: CGImageBox?
    @State private var resolved: String?
    @Environment(\.artworkPhase) private var artwork
    @Environment(\.playsCatalogAnimation) private var permitsAnimation
    @Environment(\.displayScale) private var displayScale
    /// Saving a TMDB key re-runs the fetch for posters already on screen.
    @ObservedObject private var enrichment = EnrichmentStore.shared

    var body: some View {
        let key = "\(item.id)|\(instance)|\(language)|\(enrichment.settings.trimmedTMDBKey.isEmpty)"
        ZStack {
            CachedImage(
                url: fallbackURL,
                contentMode: .fill,
                targetSize: targetSize,
                placeholder: { HomeShimmer(corner: Radius.artwork) },
                failure: {
                    ZStack {
                        Theme.raised
                        Text(item.name)
                            .jbs(13, .regular)
                            .foregroundStyle(Theme.ink3)
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                            .padding(8)
                    }
                }
            )
            .environment(\.playsCatalogAnimation, image == nil && permitsAnimation)
            if let image, resolved == key {
                CatalogArtworkFrames(box: image) { frame in
                    Image(decorative: frame, scale: displayScale).resizable().aspectRatio(contentMode: .fill)
                }.transition(.opacity)
            }
        }
        .task(id: artwork == .covered ? nil : key) {
            guard artwork != .covered, !Task.isCancelled, resolved != key else { return }
            if image != nil { image = nil }
            if resolved != nil { resolved = nil }
            let identity = key
            guard let (data, key) = await PictoriumPosterService.shared.data(
                for: item, instance: instance, language: language
            ), !Task.isCancelled else { return }
            guard let box = await ImagePipeline.shared.imageBox(
                from: data, cacheKey: key, targetSize: targetSize, scale: displayScale
            ) else {
                Logger(subsystem: "fastio", category: "pictorium")
                    .notice("pictorium decode failed \(item.id, privacy: .public)")
                return
            }
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                resolved = identity
                image = box
            }
        }
    }
}
