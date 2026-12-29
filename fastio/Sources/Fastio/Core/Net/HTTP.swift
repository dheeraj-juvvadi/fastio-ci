import Foundation
import os

// MARK: - Process-wide HTTP transport
//
// Every addon, debrid and tracker request goes through one URLSession so TLS
// and connection pools are shared. The URLCache honours ETag/Last-Modified
// when an origin sends them; the app-level ResponseCache sits above it.

public enum HTTP {
    public static let shared: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(
            memoryCapacity: 16 * 1024 * 1024,
            diskCapacity: 50 * 1024 * 1024,
            diskPath: "fastio-http"
        )
        config.requestCachePolicy = .useProtocolCachePolicy
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        // URLSession negotiates HTTP/2 and HTTP/3 and reuses their streams.
        // Allow parallel fallback connections for HTTP/1.1 addon hosts.
        config.httpMaximumConnectionsPerHost = 8
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    /// Tests install a URLProtocol-backed session; production leaves it nil.
    private static let overrideLock = OSAllocatedUnfairLock(initialState: Optional<URLSession>.none)
    static var sessionOverride: URLSession? {
        get { overrideLock.withLock { $0 } }
        set { overrideLock.withLock { $0 = newValue } }
    }

    public static let userAgent = "fastio/0.1 (macOS)"

    public static func request(
        url: URL,
        method: String = "GET",
        timeout: TimeInterval = 20
    ) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        prepareForMultiplexing(&request)
        return request
    }

    static func prepareForMultiplexing(_ request: inout URLRequest) {
        // Give the public metadata/CDN origins an early QUIC attempt. Leave
        // arbitrary addon origins to URLSession's normal protocol discovery.
        guard let url = request.url, url.scheme == "https",
              url.host == "api.themoviedb.org" || url.host == "image.tmdb.org" else { return }
        request.assumesHTTP3Capable = true
    }

    /// URLRequest equality alone doesn't distinguish all credentials, range
    /// headers or cache policies. This key lives only until the request ends.
    struct GETKey: Hashable, Sendable {
        let session: ObjectIdentifier
        let url: URL
        let kind: RateLimiter.Kind
        let headers: [String: String]
        let policy: URLRequest.CachePolicy
        let timeout: TimeInterval
        let cookies: Bool
        let mainDocument: URL?
        let service: URLRequest.NetworkServiceType
        let cellular: Bool
        let expensive: Bool
        let constrained: Bool

        init?(_ request: URLRequest, kind: RateLimiter.Kind, session: URLSession) {
            guard let url = request.url, request.httpMethod == "GET",
                  request.httpBody == nil, request.httpBodyStream == nil,
                  kind != .torboxRequestDL, kind != .torboxCreateTorrentCached,
                  kind != .torboxCreateTorrentUncached else { return nil }
            self.session = ObjectIdentifier(session)
            self.url = url
            self.kind = kind
            headers = request.allHTTPHeaderFields ?? [:]
            policy = request.cachePolicy
            timeout = request.timeoutInterval
            cookies = request.httpShouldHandleCookies
            mainDocument = request.mainDocumentURL
            service = request.networkServiceType
            cellular = request.allowsCellularAccess
            expensive = request.allowsExpensiveNetworkAccess
            constrained = request.allowsConstrainedNetworkAccess
        }
    }

    /// Acquires a host token, sends the request and records throttling so the
    /// next caller to that host waits. The raw status is returned; callers
    /// decide whether a 429 is retryable (it never is for TorBox minting).
    public static func data(
        for request: URLRequest,
        kind: RateLimiter.Kind = .general
    ) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        guard let host = request.url?.host else { throw URLError(.badURL) }
        let session = sessionOverride ?? shared
        guard let key = GETKey(request, kind: kind, session: session) else {
            return try await send(request, host: host, kind: kind, session: session)
        }
        // Join before acquiring a token. Only the physical request consumes
        // a slot or updates the host's Retry-After window.
        return try await SingleFlight.shared.value(for: key) {
            try await send(request, host: host, kind: kind, session: session)
        }
    }

    private static func send(_ request: URLRequest, host: String, kind: RateLimiter.Kind,
                             session: URLSession) async throws -> (Data, HTTPURLResponse) {
        try await RateLimiter.shared.acquire(host: host, kind: kind)
        try Task.checkCancellation()
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        if http.statusCode == 429 || http.statusCode >= 500 {
            await RateLimiter.shared.recordFailure(
                host: host,
                status: http.statusCode,
                // Only the limiter knows the host's recent strike history.
                retryAfter: RetryAfterParser.advertised(by: http),
                kind: kind
            )
        } else {
            await RateLimiter.shared.recordSuccess(host: host)
        }
        return (data, http)
    }
}

public enum RetryAfterParser {
    /// The delay the server asked for, or nil when it named none.
    public static func advertised(by response: HTTPURLResponse) -> TimeInterval? {
        let value = seconds(from: response, fallback: -1)
        return value < 0 ? nil : value
    }

    /// Callers needing a number get zero for an unspecified server error.
    /// In particular the region client must not turn a 5xx into a 429.
    public static func seconds(from response: HTTPURLResponse) -> TimeInterval {
        guard response.statusCode == 429 else { return advertised(by: response) ?? 0 }
        let torbox = response.url?.host?.lowercased() == TorBoxClient.defaultBaseURL.host
        return seconds(from: response, fallback: torbox ? RateLimiter.torboxRateLimit : 30)
    }

    /// `Retry-After` is either delta-seconds or an HTTP date.
    public static func seconds(
        from response: HTTPURLResponse,
        fallback: TimeInterval
    ) -> TimeInterval {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return fallback
        }
        if let value = TimeInterval(raw), value.isFinite {
            return max(1, min(value, 3600))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: raw) {
            return max(1, min(date.timeIntervalSinceNow, 3600))
        }
        return fallback
    }
}

/// Share work, including a decoded value, without retaining completed
/// responses. Only registration and delivery run on this actor.
public actor SingleFlight {
    public static let shared = SingleFlight()

    // Type erasure stays on the actor. A URL may legitimately have two
    // different wire models, each with its own strongly typed continuations.
    private struct ID: Hashable {
        let key: AnyHashable
        let output: ObjectIdentifier
    }

    private final class Flight<Value: Sendable> {
        let id: UInt64
        let task: Task<Void, Never>
        var waiters: [UInt64: CheckedContinuation<Value, Error>]

        init(id: UInt64, task: Task<Void, Never>, first: CheckedContinuation<Value, Error>) {
            self.id = id
            self.task = task
            waiters = [id: first]
        }
    }

    private var flights: [ID: AnyObject] = [:]
    private var serial: UInt64 = 0

    public func run(
        key: String,
        operation: @Sendable @escaping () async throws -> Data
    ) async throws -> Data {
        try await value(for: key, operation: operation)
    }

    func value<Key: Hashable & Sendable, Value: Sendable>(
        for key: Key, operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        serial &+= 1
        let waiter = serial
        let result: Value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, Error>) in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                let index = ID(key: key, output: ObjectIdentifier(Value.self))
                if let flight = flights[index] as? Flight<Value> {
                    flight.waiters[waiter] = continuation
                    return
                }
                let task = Task.detached(priority: Task.currentPriority) {
                    let result: Result<Value, Error>
                    do {
                        try Task.checkCancellation()
                        result = .success(try await operation())
                    } catch { result = .failure(error) }
                    await self.finish(key, id: waiter, result: result)
                }
                flights[index] = Flight(id: waiter, task: task, first: continuation)
            }
        } onCancel: {
            Task { await self.cancel(key, as: Value.self, waiter: waiter) }
        }
        try Task.checkCancellation()
        return result
    }

    func waiterCount(for key: String) -> Int { waiterCount(for: key, as: Data.self) }

    func waiterCount<Key: Hashable & Sendable, Value: Sendable>(for key: Key, as type: Value.Type) -> Int {
        let index = ID(key: key, output: ObjectIdentifier(type))
        return (flights[index] as? Flight<Value>)?.waiters.count ?? 0
    }

    private func cancel<Key: Hashable & Sendable, Value: Sendable>(
        _ key: Key, as type: Value.Type, waiter: UInt64
    ) {
        let index = ID(key: key, output: ObjectIdentifier(type))
        guard let flight = flights[index] as? Flight<Value>,
              let continuation = flight.waiters.removeValue(forKey: waiter) else { return }
        if flight.waiters.isEmpty {
            flights[index] = nil
            flight.task.cancel()
        }
        continuation.resume(throwing: CancellationError())
    }

    private func finish<Key: Hashable & Sendable, Value: Sendable>(
        _ key: Key, id: UInt64, result: Result<Value, Error>
    ) {
        // The last waiter may have left and a replacement started meanwhile.
        let index = ID(key: key, output: ObjectIdentifier(Value.self))
        guard let flight = flights[index] as? Flight<Value>, flight.id == id else { return }
        flights[index] = nil
        for continuation in flight.waiters.values { continuation.resume(with: result) }
    }
}
