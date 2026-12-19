import Foundation

/// Metadata and one explicitly confirmed setting only. All three requests
/// stay on the documented API origin, independently of the returned domains.
struct TorBoxRegionClient: Sendable {
    typealias Current = @MainActor @Sendable () -> Bool
    typealias Fetch = @Sendable (URLRequest, @escaping Current) async throws -> (Data, HTTPURLResponse)
    fileprivate static let responseLimit = 512 * 1024
    var fetch: Fetch = { try await TorBoxRegionTransport.send($0, current: $1) }

    static var allowsLiveAccess: Bool {
        !SnapshotHarness.isActive && !IsolatedRun.isActive && StoreLocation.overrideDirectory == nil &&
            NSClassFromString("XCTestCase") == nil &&
            !ProcessInfo.processInfo.arguments.dropFirst().contains {
                $0.hasPrefix("--fastio-") || $0.hasPrefix("--bench")
            }
    }

    private struct Envelope<Value: Decodable>: Decodable {
        let success: Bool
        let data: Value?
    }

    private struct Entry: Decodable {
        let region: String
        let name: String
        let domain: String?
    }

    private struct User: Decodable {
        let id: UInt64
        let settings: Selection
    }

    private struct Selection: Decodable {
        let cdn_selection: String?

        private enum CodingKeys: String, CodingKey { case cdn_selection }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard container.contains(.cdn_selection) else { throw TorBoxRegionError.invalidResponse }
            cdn_selection = try container.decodeIfPresent(String.self, forKey: .cdn_selection)
            if let cdn_selection, !TorBoxRegion.validCode(cdn_selection) {
                throw TorBoxRegionError.invalidResponse
            }
        }
    }

    private struct Edit: Encodable { let cdn_selection: String }
    private struct Receipt: Decodable { let success: Bool }

    func load(scope: TorBoxRegionScope, key: String, current: @escaping Current) async throws -> TorBoxRegionListing {
        guard scope.accepts(key) else { throw TorBoxRegionError.changed }
        let choices = try await regions(current: current)
        let account = try await user(key: key, current: current)
        return TorBoxRegionListing(scope: scope, account: account, regions: choices)
    }

    func apply(_ proposal: TorBoxRegionProposal, key: String,
               current: @escaping Current) async throws -> TorBoxRegionListing {
        let previous = proposal.listing
        let target = proposal.target
        // Confirmation can remain on screen indefinitely. Recheck the
        // eligible choice, the account and the previous selection first.
        let fresh = try await load(scope: previous.scope, key: key, current: current)
        guard fresh.account == previous.account, fresh.regions.contains(target),
              !fresh.account.hasSelection(target.id) else { throw TorBoxRegionError.changed }

        let body = try JSONEncoder().encode(Edit(cdn_selection: target.id))
        let request = Self.request(path: "user/settings/editsettings", key: key, body: body)
        let bytes: Data
        do {
            bytes = try await response(request, current: current)
        } catch let error as TorBoxRegionError {
            switch error {
            case .changed, .denied, .rejected, .limited: throw error
            default: throw TorBoxRegionError.unconfirmed
            }
        }
        guard let receipt = try? JSONDecoder().decode(Receipt.self, from: bytes) else {
            throw TorBoxRegionError.unconfirmed
        }
        guard receipt.success else { throw TorBoxRegionError.rejected }
        try Task.checkCancellation()
        guard await current() else { throw TorBoxRegionError.changed }
        let confirmed: TorBoxRegionAccount
        do {
            confirmed = try await user(key: key, current: current)
        } catch {
            throw TorBoxRegionError.unconfirmed
        }
        guard confirmed.verifies(target.id, for: previous.account) else { throw TorBoxRegionError.unconfirmed }
        return TorBoxRegionListing(scope: previous.scope, account: confirmed, regions: fresh.regions)
    }

    private func regions(current: @escaping Current) async throws -> [TorBoxRegion] {
        // This returns JSON metadata only. Do not request any file listed in it.
        let data = try await response(Self.request(path: "speedtest"), current: current)
        guard let response = try? JSONDecoder().decode(Envelope<[Entry]>.self, from: data),
              response.success, let entries = response.data, entries.count <= 128 else {
            throw TorBoxRegionError.invalidResponse
        }
        var choices = [String: TorBoxRegion]()
        for entry in entries {
            guard let choice = TorBoxRegion(code: entry.region, name: entry.name, domain: entry.domain) else {
                throw TorBoxRegionError.invalidResponse
            }
            let normalized = choice.id.lowercased()
            if let existing = choices[normalized], existing != choice { throw TorBoxRegionError.invalidResponse }
            choices[normalized] = choice
        }
        return choices.values.sorted { $0.id < $1.id }
    }

    private func user(key: String, current: @escaping Current) async throws -> TorBoxRegionAccount {
        let data = try await response(Self.request(path: "user/me", key: key), current: current)
        guard let response = try? JSONDecoder().decode(Envelope<User>.self, from: data),
              response.success, let user = response.data else { throw TorBoxRegionError.invalidResponse }
        return TorBoxRegionAccount(id: user.id, selection: user.settings.cdn_selection)
    }

    private static func request(path: String, key: String? = nil, body: Data? = nil) -> URLRequest {
        var url = TorBoxClient.defaultBaseURL.appendingPathComponent(path)
        if path == "user/me" { url.append(queryItems: [URLQueryItem(name: "settings", value: "true")]) }
        var request = HTTP.request(url: url, method: body == nil ? "GET" : "PUT", timeout: 15)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let key { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return request
    }

    private func response(_ request: URLRequest, current: @escaping Current) async throws -> Data {
        try Task.checkCancellation()
        guard await current() else { throw TorBoxRegionError.changed }
        do {
            let (data, http) = try await fetch(request, current)
            try Task.checkCancellation()
            guard await current() else { throw TorBoxRegionError.changed }
            guard http.url == request.url else { throw TorBoxRegionError.invalidResponse }
            switch http.statusCode {
            case 200: break
            case 401, 403: throw TorBoxRegionError.denied
            case 429: throw TorBoxRegionError.limited
            case 400..<500: throw TorBoxRegionError.rejected
            default: throw TorBoxRegionError.unavailable
            }
            guard !data.isEmpty, data.count <= Self.responseLimit else { throw TorBoxRegionError.invalidResponse }
            return data
        } catch let error as TorBoxRegionError { throw error }
        catch is CancellationError { throw CancellationError() }
        catch let error as URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed: throw TorBoxRegionError.offline
            default: throw TorBoxRegionError.unavailable
            }
        } catch { throw TorBoxRegionError.unavailable }
    }
}

/// User settings contain private data. Use an ephemeral connection with no
/// cache, cookies, credentials or redirects, sharing Fastio's TorBox budget.
private final class TorBoxRegionTransport: NSObject, URLSessionTaskDelegate, Sendable {
    private static let delegate = TorBoxRegionTransport()
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpMaximumConnectionsPerHost = 1
        config.timeoutIntervalForResource = 20
        config.waitsForConnectivity = false
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func send(_ request: URLRequest, current: @escaping TorBoxRegionClient.Current) async throws -> (Data, HTTPURLResponse) {
        guard TorBoxRegionClient.allowsLiveAccess else { throw TorBoxRegionError.changed }
        guard let host = request.url?.host, host == "api.torbox.app", request.url?.scheme == "https" else {
            throw TorBoxRegionError.invalidResponse
        }
        let limiter = RateLimiter.shared
        guard !(await limiter.isBlocked(host: host)) else { throw TorBoxRegionError.limited }
        do { try await limiter.acquire(host: host, kind: .torbox) }
        catch is RateLimiter.WaitError { throw TorBoxRegionError.limited }
        try Task.checkCancellation()
        guard await current() else { throw TorBoxRegionError.changed }
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw TorBoxRegionError.invalidResponse }
        if http.statusCode == 429 || http.statusCode >= 500 {
            await limiter.recordFailure(host: host, status: http.statusCode,
                                        retryAfter: RetryAfterParser.seconds(from: http), kind: .torbox)
        } else {
            await limiter.recordSuccess(host: host)
        }
        guard http.statusCode == 200 else { return (Data(), http) }
        let limit = TorBoxRegionClient.responseLimit
        guard http.expectedContentLength <= Int64(limit) else { throw TorBoxRegionError.invalidResponse }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw TorBoxRegionError.invalidResponse }
            data.append(byte)
        }
        return (data, http)
    }
}
