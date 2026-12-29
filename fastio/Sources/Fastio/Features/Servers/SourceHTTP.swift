import Foundation

final class SourceRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let original = task.originalRequest?.url
        let next = request.url
        let sameOrigin = original?.scheme == next?.scheme && original?.host == next?.host && original?.port == next?.port
        completionHandler(sameOrigin ? request : nil)
    }
}

enum SourceHTTP {
    nonisolated(unsafe) static var sessionOverride: URLSession?
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 45
        config.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: config, delegate: SourceRedirectPolicy(), delegateQueue: nil)
    }()

    static func address(_ input: String) throws -> URL {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.contains("://") { value = "http://" + value }
        guard var parts = URLComponents(string: value), let host = parts.host, !host.isEmpty,
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else {
            throw SourceServiceError.invalidAddress
        }
        for suffix in ["/web/index.html", "/web"] where parts.path.hasSuffix(suffix) { parts.path.removeLast(suffix.count) }
        parts.path = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !parts.path.isEmpty { parts.path = "/" + parts.path }
        guard let url = parts.url else { throw SourceServiceError.invalidAddress }
        return url
    }

    static func endpoint(_ base: String, path: String, query: [String: String] = [:]) throws -> URL {
        guard var parts = URLComponents(string: base) else { throw SourceServiceError.invalidAddress }
        parts.path = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        parts.path = "/" + [parts.path, path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))]
            .filter { !$0.isEmpty }.joined(separator: "/")
        parts.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = parts.url else { throw SourceServiceError.invalidAddress }
        return url
    }

    static func data(_ request: URLRequest, maximumBytes: Int = 8 * 1024 * 1024) async throws -> Data {
        guard let host = request.url?.host else { throw SourceServiceError.invalidAddress }
        try await RateLimiter.shared.acquire(host: host, kind: .general)
        do {
            let (bytes, response) = try await (sessionOverride ?? session).bytes(for: request, delegate: SourceRedirectPolicy())
            guard let response = response as? HTTPURLResponse else { throw SourceServiceError.invalidResponse }
            if response.statusCode == 429 || response.statusCode >= 500 {
                await RateLimiter.shared.recordFailure(host: host, status: response.statusCode,
                    retryAfter: RetryAfterParser.advertised(by: response), kind: .general)
            }
            if response.statusCode == 401 || response.statusCode == 403 { throw SourceServiceError.authentication }
            guard (200..<300).contains(response.statusCode) else { throw SourceServiceError.http(response.statusCode) }
            guard response.expectedContentLength <= maximumBytes else { throw SourceServiceError.invalidResponse }
            var data = Data()
            for try await byte in bytes {
                guard data.count < maximumBytes else { throw SourceServiceError.invalidResponse }
                data.append(byte)
            }
            try Task.checkCancellation()
            return data
        } catch let error as SourceServiceError { throw error }
        catch is CancellationError { throw CancellationError() }
        catch { throw SourceServiceError.unsupported("Could not reach the server. Check its address and connection.") }
    }

    static func json(_ request: URLRequest) async throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: await data(request)) as? [String: Any] else {
            throw SourceServiceError.invalidResponse
        }
        return object
    }
}
