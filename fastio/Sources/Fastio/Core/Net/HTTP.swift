import Foundation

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
        config.timeoutIntervalForResource = 120
        config.httpMaximumConnectionsPerHost = 6
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    /// Tests install a URLProtocol-backed session; production leaves it nil.
    nonisolated(unsafe) static var sessionOverride: URLSession?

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
        return request
    }

    /// Acquires a host token, sends the request and records throttling so the
    /// next caller to that host waits. The raw status is returned; callers
    /// decide whether a 429 is retryable (it never is for TorBox minting).
    public static func data(
        for request: URLRequest,
        kind: RateLimiter.Kind = .general
    ) async throws -> (Data, HTTPURLResponse) {
        guard let host = request.url?.host else { throw URLError(.badURL) }
        try await RateLimiter.shared.acquire(host: host, kind: kind)
        let session = sessionOverride ?? shared
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        if http.statusCode == 429 || http.statusCode >= 500 {
            await RateLimiter.shared.recordFailure(
                host: host,
                status: http.statusCode,
                retryAfter: RetryAfterParser.seconds(from: http),
                kind: kind
            )
        } else {
            await RateLimiter.shared.recordSuccess(host: host)
        }
        return (data, http)
    }
}

public enum RetryAfterParser {
    /// `Retry-After` is either delta-seconds or an HTTP date. TorBox often
    /// omits it on 429, so fall back to the documented 300 s window.
    public static func seconds(
        from response: HTTPURLResponse,
        fallback: TimeInterval = 300
    ) -> TimeInterval {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return fallback
        }
        if let value = TimeInterval(raw) {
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

/// One in-flight GET per URL. Concurrent identical requests await the same
/// task instead of hitting the network twice.
public actor SingleFlight {
    public static let shared = SingleFlight()

    private struct Flight {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Data, Error>]
    }
    private var flights: [String: Flight] = [:]

    public func run(
        key: String,
        operation: @Sendable @escaping () async throws -> Data
    ) async throws -> Data {
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                if flights[key] != nil {
                    flights[key]?.waiters[waiter] = continuation
                    return
                }
                let id = UUID()
                let task = Task {
                    do { finish(key, id: id, result: .success(try await operation())) }
                    catch { finish(key, id: id, result: .failure(error)) }
                }
                flights[key] = Flight(id: id, task: task, waiters: [waiter: continuation])
            }
        } onCancel: {
            Task { await self.cancel(key, waiter: waiter) }
        }
    }

    func waiterCount(for key: String) -> Int { flights[key]?.waiters.count ?? 0 }

    private func cancel(_ key: String, waiter: UUID) {
        guard let continuation = flights[key]?.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(throwing: CancellationError())
        if flights[key]?.waiters.isEmpty == true {
            flights.removeValue(forKey: key)?.task.cancel()
        }
    }

    private func finish(_ key: String, id: UUID, result: Result<Data, Error>) {
        // A cancelled request can finish after a fresh search for the same URL.
        guard flights[key]?.id == id, let flight = flights.removeValue(forKey: key) else { return }
        for continuation in flight.waiters.values { continuation.resume(with: result) }
    }
}
